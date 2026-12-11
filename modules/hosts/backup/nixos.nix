# Optional restic backups of the control plane (inventory.backup), on every
# lighthouse: a snapshot of Kubernetes' etcd, one of orbitae-etcd (the mesh
# allocations), and the lighthouse's mesh identity, without which a rebuilt
# host would be given another mesh IP than the one both etcds know it by.
# Everything else is rebuilt from this repository (CA keys: agenix).
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.inventory.backup;
  host = config.networking.hostName;
  enabled =
    cfg != null
    && config.nebulis.orbitae.enable
    && config.inventory.hosts.${host}.orbitae.role == "lighthouse";

  staging = "/var/backup/nebulis";
  textfile = config.nebulis.monitoring.textfileDirectory;
  k8sPki = "/etc/kubernetes/pki/etcd";
  orbitaeEtcdPorts = {
    client = 2479;
    peer = 2480;
  };

  # etcdctl reads these too, and refuses a flag that shadows one (a login
  # shell on a lighthouse sets them).
  # kubeadm picks Kubernetes' etcd version, which moves with Kubernetes:
  # its snapshots need tools from the same nixpkgs. orbitae-etcd is pkgs.etcd.
  k8sEtcdctl = lib.getExe' pkgs.unstable.etcd "etcdctl";
  k8sEtcdutl = lib.getExe' pkgs.unstable.etcd "etcdutl";

  cleanEnv = "unset ETCDCTL_ENDPOINTS ETCDCTL_CACERT ETCDCTL_CERT ETCDCTL_KEY";

  prepare = pkgs.writeShellApplication {
    name = "nebulis-backup-prepare";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.etcd
    ];
    text = ''
      ${cleanEnv}
      rm -rf ${staging}
      install -d -m 0700 ${staging} ${staging}/orbitae
      etcdctl --endpoints=http://127.0.0.1:${toString orbitaeEtcdPorts.client} \
        snapshot save ${staging}/orbitae-etcd.db
      ${k8sEtcdctl} --endpoints=https://127.0.0.1:2379 --cacert=${k8sPki}/ca.crt \
        --cert=${k8sPki}/healthcheck-client.crt --key=${k8sPki}/healthcheck-client.key \
        snapshot save ${staging}/kubernetes-etcd.db
      cp -a /var/lib/orbitae/. ${staging}/orbitae/
    '';
  };

  # Only after a successful run (ExecStartPost of a oneshot).
  record = pkgs.writeShellScript "nebulis-backup-record" ''
    printf 'nebulis_backup_last_success_timestamp_seconds %s\n' "$(${pkgs.coreutils}/bin/date +%s)" \
      >${textfile}/nebulis_backup.prom.new
    ${pkgs.coreutils}/bin/mv ${textfile}/nebulis_backup.prom.new ${textfile}/nebulis_backup.prom
  '';

  restore = pkgs.writeShellApplication {
    name = "nebulis-restore";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.cri-tools
      pkgs.etcd
      pkgs.gnused
      pkgs.openssl
      pkgs.systemd
    ];
    text = ''
      usage() { echo "usage: nebulis-restore [--yes] [--snapshot <id>] [--from <host>]" >&2; exit 2; }
      apply=0 snapshot=latest from=${host}
      while [ $# -gt 0 ]; do
        case $1 in
          --yes) apply=1 ;;
          --snapshot) snapshot=''${2:?}; shift ;;
          --from) from=''${2:?}; shift ;;
          *) usage ;;
        esac
        shift
      done
      ${cleanEnv}
      [ -e /var/lib/orbitae-secrets/bootstrap ] || {
        echo "restore on the seed lighthouse: it starts both etcd clusters again" >&2; exit 1; }
      manifest=/etc/kubernetes/manifests/etcd.yaml
      [ -e "$manifest" ] || { echo "no $manifest: install the host first" >&2; exit 1; }

      work=$(mktemp -d /var/tmp/nebulis-restore.XXXXXX)
      trap 'rm -rf "$work"' EXIT
      # `restic-nebulis` (this host's repository and password) is on PATH.
      /run/current-system/sw/bin/restic-nebulis restore "$snapshot" \
        --host "$from" --path ${staging} --target "$work"
      data=$work${staging}
      for f in orbitae-etcd.db kubernetes-etcd.db orbitae/node.pem orbitae/identity.der; do
        [ -s "$data/$f" ] || { echo "the snapshot has no $f" >&2; exit 1; }
      done
      echo "orbitae-etcd:"
      etcdutl snapshot status "$data/orbitae-etcd.db" -w table
      echo "kubernetes-etcd:"
      ${k8sEtcdutl} snapshot status "$data/kubernetes-etcd.db" -w table
      if [ $apply = 0 ]; then
        echo "nothing changed. With --yes: replace both etcds and the mesh identity, then reboot."
        exit 0
      fi

      url=$(sed -n 's/.*--initial-advertise-peer-urls=//p' "$manifest")
      [ -n "$url" ] || { echo "no peer URL in $manifest" >&2; exit 1; }
      old=before-restore-$(date +%Y%m%d%H%M%S)

      echo "stopping the control plane"
      systemctl stop restic-backups-nebulis.timer kubelet orbitae-lighthouse orbitae-agent orbitae-etcd
      for c in kube-apiserver kube-controller-manager kube-scheduler etcd; do
        for pod in $(crictl pods --name "$c-${host}" -q); do
          crictl stopp "$pod" >/dev/null
          crictl rmp "$pod" >/dev/null
        done
      done

      mv /var/lib/etcd "/var/lib/etcd.$old"
      # --bump-revision: watchers must not mistake the past for the present.
      ${k8sEtcdutl} snapshot restore "$data/kubernetes-etcd.db" --data-dir /var/lib/etcd \
        --name ${host} --initial-cluster "${host}=$url" --initial-advertise-peer-urls "$url" \
        --bump-revision 1000000000 --mark-compacted

      # A one-member cluster, as at bootstrap: orbitae-etcd-advertise moves
      # it to the mesh IP after the reboot.
      peer=https://127.0.0.1:${toString orbitaeEtcdPorts.peer}
      mv /var/lib/orbitae-etcd/data "/var/lib/orbitae-etcd/data.$old"
      etcdutl snapshot restore "$data/orbitae-etcd.db" --data-dir /var/lib/orbitae-etcd/data \
        --name ${host} --initial-cluster "${host}=$peer" --initial-advertise-peer-urls "$peer" \
        --initial-cluster-token orbitae-etcd
      printf '%s\n' "ETCD_INITIAL_CLUSTER=\"${host}=$peer\"" \
        "ETCD_INITIAL_ADVERTISE_PEER_URLS=\"$peer\"" 'ETCD_INITIAL_CLUSTER_STATE="new"' \
        >/var/lib/orbitae-etcd/cluster.env

      cp -a /var/lib/orbitae "/var/lib/orbitae.$old"
      rm -f /var/lib/orbitae/peers.json
      cp -a "$data/orbitae/." /var/lib/orbitae/
      if ! openssl x509 -in /var/lib/orbitae/node.pem -noout -checkend 0 >/dev/null; then
        # Same identity, so enrolment gives the same mesh IP back.
        echo "the saved certificate has expired: enrolling again at boot"
        rm -f /var/lib/orbitae/node.pem /var/lib/orbitae-secrets/join-token
      fi

      echo "restored. Old data: *.$old. Rebooting."
      systemctl reboot
    '';
  };
in
{
  config = lib.mkIf enabled {
    age.secrets = {
      "restic-password".file = inputs.self + "/secrets/restic-password.age";
    }
    // lib.optionalAttrs cfg.environment {
      "restic-env".file = inputs.self + "/secrets/restic-env.age";
    };

    services.restic.backups.nebulis = {
      repository = cfg.repository;
      passwordFile = config.age.secrets."restic-password".path;
      environmentFile = lib.mkIf cfg.environment config.age.secrets."restic-env".path;
      initialize = true;
      paths = [ staging ];
      backupPrepareCommand = lib.getExe prepare;
      backupCleanupCommand = "${pkgs.coreutils}/bin/rm -rf ${staging}";
      # Lighthouses share the repository: wait for each other's locks.
      extraBackupArgs = [ "--retry-lock 10m" ];
      pruneOpts = cfg.keep ++ [ "--retry-lock 10m" ];
      timerConfig = {
        OnCalendar = cfg.schedule;
        RandomizedDelaySec = "5min";
        Persistent = true;
      };
    };
    systemd.services.restic-backups-nebulis.serviceConfig.ExecStartPost = [ "${record}" ];

    environment.systemPackages = [ restore ];
  };
}
