# The orbitae mesh, as the inventory describes it.
#
# Every host: enrolment, the agent (wg0), Kubernetes over the mesh.
# Lighthouses also run:
#   - the lighthouse API, with a TLS certificate issued here (its SANs are the
#     host's addresses, the mesh IP included, so lighthouses gossip with each
#     other at their mesh IPs: `gossipDiscover`), and the admin token that
#     lets the installer mint join tokens through the endpoint;
#   - with inventory.orbitae.tunnel, a connector of the Cloudflare tunnel
#     behind the endpoint (all lighthouses serve it; the API port is then
#     only open on the mesh);
#   - orbitae-etcd, the store the lighthouses allocate from. It is not
#     Kubernetes' etcd (kubeadm runs that one, on 2379/2380): own ports
#     (2479 local client, 2481 mTLS client, 2480 mTLS peers), own CA, own data.
#
# The only address is the endpoint (inventory.orbitae.endpoint): every node
# enrols, announces and discovers through it.
#
# Lighthouses are configured alike; what they do on first boot depends on
# the installer. When no fleet answers behind the endpoint, it installs the
# seed with a `bootstrap` marker (/var/lib/orbitae-secrets/bootstrap): that
# lighthouse starts a one-member orbitae-etcd, mints its own join token, runs
# `kubeadm init` and serves the endpoint at once. Every other lighthouse,
# the seed reinstalled into a running fleet included, gets a join token
# instead: it enrols, comes up on the mesh, finds an etcd member through
# `orbitae peers --role lighthouse`, joins as a learner, then a voter (a
# stale member of its name is removed), joins Kubernetes as a control plane,
# and only then serves the endpoint. Without the marker nothing bootstraps,
# so a reinstall can't start a second fleet.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.nebulis.orbitae;
  inv = config.inventory.orbitae;
  host = config.networking.hostName;
  role = config.inventory.hosts.${host}.orbitae.role;
  isLighthouse = role == "lighthouse";
  endpoint = inv.endpoint;
  tunnel = inv.tunnel;
  # Behind the tunnel, Cloudflare's publicly trusted certificate; else the
  # lighthouse's own, from our CA.
  endpointCa = if tunnel == null then tlsCa else null;
  endpointHost =
    let
      m = builtins.match "https://([^/:]+)(:[0-9]+)?/?" endpoint;
    in
    if m == null then throw "inventory.orbitae.endpoint: not https://host[:port]: ${endpoint}" else
      builtins.head m;

  certs = inputs.self + "/certs";
  meshCa = "${certs}/ca-orbitae-mesh.crt";
  tlsCa = "${certs}/ca-orbitae-tls.crt";
  etcdCa = "${certs}/ca-orbitae-etcd.crt";

  tlsDir = "/var/lib/orbitae-tls";
  etcdDir = "/var/lib/orbitae-etcd";
  etcdEnv = "${etcdDir}/cluster.env";
  tokenFile = "/var/lib/orbitae-secrets/join-token";
  bootstrapMarker = "/var/lib/orbitae-secrets/bootstrap";

  etcdPorts = {
    client = 2479; # plain HTTP, loopback only: the lighthouse API and `token add`
    peer = 2480; # mTLS, other lighthouses over the mesh
    tlsClient = 2481; # mTLS, other lighthouses' membership changes
  };

  # Shell helpers shared by the scripts below.
  lib' = ''
    mesh_ip() {
      ip -4 -j addr show dev ${config.services.orbitae.agent.interface} 2>/dev/null |
        jq -r '[.[].addr_info[]? | select(.family == "inet") | .local][0] // empty' || true
    }
    wait_mesh_ip() {
      local ip
      until ip=$(mesh_ip) && [ -n "$ip" ]; do
        echo "waiting for the mesh IP (orbitae agent)" >&2
        sleep 5
      done
      echo "$ip"
    }
    # IP SANs of a certificate, one per line, sorted.
    cert_ips() {
      [ -e "$1" ] || return 0
      openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null |
        tr ',' '\n' | sed -n 's/.*IP Address:\([0-9.]*\).*/\1/p' | sort -u
    }
  '';

  runtimeInputs = [
    config.services.orbitae.package
    pkgs.coreutils
    pkgs.gawk
    pkgs.gnugrep
    pkgs.gnused
    pkgs.iproute2
    pkgs.jq
    pkgs.openssl
    pkgs.etcd
    pkgs.systemd
  ];

  # Issues (or reissues) the lighthouse TLS and orbitae-etcd certificates
  # when the host's addresses change (the mesh IP arrives after enrolment) or
  # they near expiry, then restarts what uses them.
  certsScript = pkgs.writeShellApplication {
    name = "orbitae-certs";
    inherit runtimeInputs;
    text = ''
      ${lib'}
      want_ips() {
        {
          echo 127.0.0.1
          if [ "$1" = all ]; then
            ip -4 -j addr show scope global |
              jq -r '.[] | select(.ifname | test("^(cni|flannel|veth|kube)") | not)
                     | .addr_info[] | select(.family == "inet") | .local'
          else
            mesh_ip
          fi
        } | sed '/^$/d' | sort -u
      }
      fresh() { # cert wanted-ips
        [ -e "$1" ] && openssl x509 -in "$1" -noout -checkend 2592000 >/dev/null &&
          [ "$(cert_ips "$1")" = "$2" ]
      }
      issue() { # ca-cert ca-key dir ips
        local tmp san
        tmp=$(mktemp -d)
        san=$(awk '{ printf "%sIP:%s", (NR > 1 ? "," : ""), $0 }' <<<"$4")
        openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$tmp/key.pem" 2>/dev/null
        printf '%s\n' "basicConstraints=critical,CA:FALSE" \
          "keyUsage=critical,digitalSignature,keyEncipherment" \
          "extendedKeyUsage=serverAuth,clientAuth" "subjectAltName=$san" >"$tmp/ext"
        openssl req -new -key "$tmp/key.pem" -subj "/CN=${host}" -out "$tmp/csr.pem"
        openssl x509 -req -in "$tmp/csr.pem" -CA "$1" -CAkey "$2" \
          -set_serial "0x$(openssl rand -hex 16)" -days 90 -extfile "$tmp/ext" -out "$tmp/cert.pem" 2>/dev/null
        install -d -m 0755 "$3"
        install -m 0600 "$tmp/key.pem" "$3/key.pem.new"
        install -m 0644 "$tmp/cert.pem" "$3/cert.pem.new"
        mv "$3/key.pem.new" "$3/key.pem"
        mv "$3/cert.pem.new" "$3/cert.pem"
        rm -rf "$tmp"
        echo "issued $3/cert.pem for $(paste -sd' ' - <<<"$4")"
      }
      # --no-block: those units start after this one.
      restart_if_active() {
        if systemctl is-active -q "$1"; then systemctl restart --no-block "$1"; fi
      }

      ips=$(want_ips all)
      if ! fresh ${tlsDir}/cert.pem "$ips"; then
        issue ${tlsCa} ${config.age.secrets."ca-orbitae-tls.key".path} ${tlsDir} "$ips"
        restart_if_active orbitae-lighthouse
      fi
      ips=$(want_ips mesh)
      if ! fresh ${etcdDir}/pki/cert.pem "$ips"; then
        issue ${etcdCa} ${config.age.secrets."ca-orbitae-etcd.key".path} ${etcdDir}/pki "$ips"
        restart_if_active orbitae-etcd
      fi
    '';
  };

  etcdctlEnv = {
    ETCDCTL_CACERT = etcdCa;
    ETCDCTL_CERT = "${etcdDir}/pki/cert.pem";
    ETCDCTL_KEY = "${etcdDir}/pki/key.pem";
    ETCDCTL_DIAL_TIMEOUT = "5s";
    ETCDCTL_COMMAND_TIMEOUT = "15s";
  };

  # `orbitae-remove-node <name>`, on a lighthouse that stays: retires a node.
  # Kubernetes (drain, delete the node and, for a control plane, its etcd
  # member), orbitae-etcd (a lighthouse's member) and the mesh allocation
  # (the node can no longer renew or announce; its certificate lapses with
  # `--cert-days`). Prints the plan unless --yes.
  removeNode = pkgs.writeShellApplication {
    name = "orbitae-remove-node";
    runtimeInputs = runtimeInputs ++ [
      pkgs.etcd
      pkgs.kubectl
    ];
    text = ''
      usage() { echo "usage: orbitae-remove-node [--yes] [--ip <mesh ip>] <node name>" >&2; exit 2; }
      apply=0 ip="" name=""
      while [ $# -gt 0 ]; do
        case $1 in
          --yes) apply=1 ;;
          --ip) ip=''${2:?}; shift ;;
          -*) usage ;;
          *) [ -z "$name" ] || usage; name=$1 ;;
        esac
        shift
      done
      [ -n "$name" ] || usage
      [ "$name" != "${host}" ] || { echo "this is $name: run it on another lighthouse" >&2; exit 1; }

      export ETCDCTL_ENDPOINTS=http://127.0.0.1:${toString etcdPorts.client}
      kc() { kubectl --kubeconfig /etc/kubernetes/admin.conf "$@"; }
      run() { if [ $apply = 1 ]; then "$@"; else echo "  would run: $*"; fi; }
      [ $apply = 1 ] || echo "plan for $name (nothing changes without --yes):"

      # The mesh registry knows names; the allocation store only IPs.
      roles=""
      if line=$(orbitae peers --lighthouse ${endpoint} | awk -v n="$name" '$1 == n'); [ -n "$line" ]; then
        ip=$(echo "$line" | awk '{print $2}')
        roles=$(echo "$line" | awk '{print $3}')
      fi
      if [ -z "$ip" ]; then
        echo "$name is not in the mesh registry (offline for a while?): pass its mesh IP with --ip" >&2
        exit 1
      fi
      echo "node $name, mesh IP $ip, roles ''${roles:-unknown}"

      echo "1. Kubernetes node"
      if kc get node "$name" >/dev/null 2>&1; then
        run kc drain "$name" --ignore-daemonsets --delete-emptydir-data --force --timeout=120s || echo "  drain incomplete, deleting anyway"
        run kc delete node "$name"
      else
        echo "  no such node"
      fi

      echo "2. Kubernetes etcd member"
      pod=$(kc -n kube-system get pods -l component=etcd --field-selector status.phase=Running -o name |
        grep -v "/etcd-$name$" | head -n1 || true)
      if [ -n "$pod" ]; then
        ketcd() {
          kc -n kube-system exec "$pod" -- etcdctl --endpoints https://127.0.0.1:2379 \
            --cacert /etc/kubernetes/pki/etcd/ca.crt \
            --cert /etc/kubernetes/pki/etcd/healthcheck-client.crt \
            --key /etc/kubernetes/pki/etcd/healthcheck-client.key "$@"
        }
        id=$(ketcd member list | awk -F', ' -v n="$name" '$3 == n {print $1}')
        if [ -n "$id" ]; then run ketcd member remove "$id"; else echo "  not a member"; fi
      else
        echo "  no other etcd pod to ask"
      fi

      echo "3. orbitae-etcd member"
      id=$(etcdctl member list | awk -F', ' -v n="$name" '$3 == n {print $1}')
      if [ -n "$id" ]; then run etcdctl member remove "$id"; else echo "  not a member"; fi

      echo "4. mesh allocation $ip"
      ident=$(etcdctl get "/orbitae/alloc/by-ip/$ip" --print-value-only)
      if [ -n "$ident" ]; then
        run etcdctl del "/orbitae/alloc/by-ip/$ip"
        run etcdctl del "/orbitae/alloc/by-id/$ident"
      else
        echo "  no allocation (already revoked)"
      fi

      if [ $apply = 1 ]; then
        echo "done: power the machine off, and remove it from inventory.nix"
      else
        echo "run again with --yes to apply"
      fi
    '';
  };

  etcdScript = pkgs.writeShellApplication {
    name = "orbitae-etcd";
    inherit runtimeInputs;
    text = ''
      ${lib'}
      if [ ! -e ${etcdEnv} ]; then
        if [ -e ${bootstrapMarker} ]; then
          # A new one-member cluster. The peer URL moves to the mesh IP once
          # there is one (orbitae-etcd-advertise).
          install -d -m 0700 ${etcdDir}
          printf '%s\n' \
            'ETCD_INITIAL_CLUSTER="${host}=https://127.0.0.1:${toString etcdPorts.peer}"' \
            'ETCD_INITIAL_ADVERTISE_PEER_URLS="https://127.0.0.1:${toString etcdPorts.peer}"' \
            'ETCD_INITIAL_CLUSTER_STATE="new"' >${etcdEnv}.new
          mv ${etcdEnv}.new ${etcdEnv}
        else
          echo "waiting for orbitae-etcd-join to add this member"
          until [ -e ${etcdEnv} ]; do sleep 5; done
        fi
      fi
      set -a
      # shellcheck disable=SC1091
      . ${etcdEnv}
      set +a
      adv=$(mesh_ip)
      exec etcd \
        --name ${host} \
        --data-dir ${etcdDir}/data \
        --initial-cluster-token orbitae-etcd \
        --listen-client-urls http://127.0.0.1:${toString etcdPorts.client},https://0.0.0.0:${toString etcdPorts.tlsClient} \
        --advertise-client-urls "https://''${adv:-127.0.0.1}:${toString etcdPorts.tlsClient}" \
        --listen-peer-urls https://0.0.0.0:${toString etcdPorts.peer} \
        --cert-file ${etcdDir}/pki/cert.pem --key-file ${etcdDir}/pki/key.pem \
        --trusted-ca-file ${etcdCa} --client-cert-auth \
        --peer-cert-file ${etcdDir}/pki/cert.pem --peer-key-file ${etcdDir}/pki/key.pem \
        --peer-trusted-ca-file ${etcdCa} --peer-client-cert-auth
    '';
  };

  # Joining: become a member through any healthy one, as a learner,
  # then promote once it has caught up. Idempotent, and it repairs leftovers:
  # a member of the same name (a reinstalled host) or a never-started add.
  etcdJoinScript = pkgs.writeShellApplication {
    name = "orbitae-etcd-join";
    inherit runtimeInputs;
    text = ''
      ${lib'}
      if [ -e ${bootstrapMarker} ]; then
        echo "this lighthouse bootstrapped orbitae-etcd: nothing to join"
        exit 0
      fi
      ip=$(wait_mesh_ip)
      me="https://$ip:${toString etcdPorts.peer}"
      until [ -e ${etcdDir}/pki/cert.pem ]; do echo "waiting for the etcd certificate"; sleep 5; done

      healthy_member() {
        # Already a member (a restart, a redeploy): ask our own etcd. The
        # endpoint may be down then, its connectors waiting on this very
        # check; it must not be needed by lighthouses that are in.
        local_ep=http://127.0.0.1:${toString etcdPorts.client}
        if [ -e ${etcdEnv} ] && etcdctl --endpoints $local_ep endpoint health >/dev/null 2>&1; then
          echo $local_ep
          return
        fi
        orbitae peers --lighthouse ${endpoint} --role lighthouse |
          while read -r name peer _; do
            [ "$name" = ${host} ] && continue
            ep="https://$peer:${toString etcdPorts.tlsClient}"
            if etcdctl --endpoints "$ep" endpoint health >/dev/null 2>&1; then
              echo "$ep"
              break
            fi
          done
      }

      while :; do
        ep=$(healthy_member || true)
        if [ -z "$ep" ]; then
          echo "no healthy orbitae-etcd member reachable yet"
          sleep 10
          continue
        fi
        if ! list=$(etcdctl --endpoints "$ep" member list); then sleep 10; continue; fi
        # "ID, status, name, peer URLs, client URLs, is learner"
        line=$(awk -F', ' -v n=${host} -v u="$me" '$3 == n || $4 == u' <<<"$list" | head -n1)

        if [ -e ${etcdEnv} ]; then
          if [ -z "$line" ]; then
            echo "this host was removed from orbitae-etcd: joining again"
            systemctl stop orbitae-etcd
            rm -rf ${etcdEnv} ${etcdDir}/data
            continue
          fi
          if [ "$(awk -F', ' '{print $6}' <<<"$line")" != true ]; then
            echo "orbitae-etcd member"
            exit 0
          fi
          etcdctl --endpoints "$ep" member promote "''${line%%,*}" || {
            echo "learner not in sync yet"
            sleep 10
          }
          continue
        fi

        if grep -q "https://127.0.0.1:${toString etcdPorts.peer}" <<<"$list"; then
          echo "the seed still advertises a loopback peer URL: waiting"
          sleep 10
          continue
        fi
        awk -F', ' -v n=${host} -v u="$me" '$3 == n || $4 == u {print $1}' <<<"$list" |
          while read -r old; do
            echo "removing stale member $old"
            etcdctl --endpoints "$ep" member remove "$old"
          done
        if ! out=$(etcdctl --endpoints "$ep" member add ${host} --peer-urls="$me" --learner); then
          sleep 10
          continue
        fi
        rm -rf ${etcdDir}/data
        grep '^ETCD_INITIAL_' <<<"$out" >${etcdEnv}.new
        mv ${etcdEnv}.new ${etcdEnv}
        systemctl start --no-block orbitae-etcd
      done
    '';
  };

  # The bootstrapping lighthouse: once the mesh is up, advertise the mesh IP
  # to future members (it bootstrapped on 127.0.0.1).
  etcdAdvertiseScript = pkgs.writeShellApplication {
    name = "orbitae-etcd-advertise";
    inherit runtimeInputs;
    text = ''
      ${lib'}
      if [ ! -e ${bootstrapMarker} ]; then
        echo "joined orbitae-etcd with its mesh IP: nothing to advertise"
        exit 0
      fi
      ip=$(wait_mesh_ip)
      me="https://$ip:${toString etcdPorts.peer}"
      local_ep=http://127.0.0.1:${toString etcdPorts.client}
      while :; do
        if list=$(etcdctl --endpoints $local_ep member list); then
          line=$(awk -F', ' -v n=${host} '$3 == n' <<<"$list")
          if [ "$(awk -F', ' '{print $4}' <<<"$line")" = "$me" ]; then
            echo "orbitae-etcd advertises $me"
            exit 0
          fi
          if grep -qx "$ip" < <(cert_ips ${etcdDir}/pki/cert.pem); then
            etcdctl --endpoints $local_ep member update "''${line%%,*}" --peer-urls="$me" && continue
          else
            echo "waiting for an etcd certificate naming $ip"
          fi
        fi
        sleep 10
      done
    '';
  };

  retryOneshot = {
    Type = "oneshot";
    RemainAfterExit = true;
    Restart = "on-failure";
    RestartSec = 10;
  };
in
{
  imports = [ inputs.orbitae.nixosModules.mesh ];

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        services.orbitae = {
          # The release binary, patched for NixOS: nothing compiles on the
          # host (a Rust build in the installer's RAM was slow and flaky).
          package = inputs.orbitae.packages.${pkgs.stdenv.hostPlatform.system}.orbitae-bin;
          enroll = {
            enable = true;
            roles = [ role ];
            lighthouse = endpoint;
            # The installer mints it through the endpoint
            # (scripts/install_host.sh); a bootstrapping lighthouse mints its
            # own in its etcd (below).
            tokenFile = tokenFile;
            # Saved for the agent and `orbitae peers` (none: public roots).
            lighthouseCa = endpointCa;
          };
          agent = {
            enable = true;
            lighthouses = [ endpoint ];
            relayAllow = lib.optional isLighthouse cfg.podSubnet;
          };
        };

        nebulis.monitoring.enable = lib.mkDefault true;

        nebulis.kubernetes = {
          enable = true;
          mode = "orbitae";
          kind = if isLighthouse then [ "control-plane" "worker" ] else [ "worker" ];
          bootstrapMarker = lib.mkIf isLighthouse bootstrapMarker;
          podSubnet = cfg.podSubnet;
          serviceSubnet = cfg.serviceSubnet;
          orbitaeLighthouse = endpoint;
        };

        # Behind a tunnel, a CA saved at an earlier enrolment (straight to a
        # lighthouse) would pin the wrong certificate: public roots instead.
        systemd.tmpfiles.rules = lib.optional (
          endpointCa == null
        ) "r /var/lib/orbitae/lighthouse-ca.pem";

        # Certificates and records are time-bound.
        services.timesyncd.enable = true;
      }

      (lib.mkIf isLighthouse {
        age.secrets = {
          "orbitae-admin-token".file = inputs.self + "/secrets/orbitae-admin-token.age";
          "ca-orbitae-mesh.key".file = inputs.self + "/secrets/ca-orbitae-mesh.key.age";
          "ca-orbitae-tls.key".file = inputs.self + "/secrets/ca-orbitae-tls.key.age";
          "ca-orbitae-etcd.key".file = inputs.self + "/secrets/ca-orbitae-etcd.key.age";
        };

        services.orbitae.lighthouse = {
          enable = true;
          listen = "0.0.0.0:${toString inv.apiPort}";
          caCert = meshCa;
          caKey = config.age.secrets."ca-orbitae-mesh.key".path;
          etcd = [ "http://127.0.0.1:${toString etcdPorts.client}" ];
          tlsCert = "${tlsDir}/cert.pem";
          tlsKey = "${tlsDir}/key.pem";
          # Pull through the endpoint, and from every lighthouse it knows
          # about (at their mesh IPs).
          gossip = lib.optional (tunnel == null) endpoint;
          gossipEndpoints = lib.optional (tunnel != null) endpoint;
          gossipDiscover = true;
          gossipCa = tlsCa;
          adminTokenFile = config.age.secrets."orbitae-admin-token".path;
          # cloudflared connects from loopback: trust its X-Forwarded-For.
          trustedProxies = lib.optionals (tunnel != null) [
            "127.0.0.1/32"
            "::1/128"
          ];
          # Behind the tunnel, only the mesh (wg0, trusted) reaches the port.
          openFirewall = tunnel == null;
        };

        services.cloudflared = lib.mkIf (tunnel != null) {
          enable = true;
          tunnels.${tunnel.id} = {
            credentialsFile = config.age.secrets."orbitae-tunnel.json".path;
            default = "http_status:404";
            ingress.${endpointHost} = {
              service = "https://127.0.0.1:${toString inv.apiPort}";
              originRequest = {
                caPool = tlsCa;
                originServerName = "127.0.0.1";
              };
            };
          };
        };
        age.secrets."orbitae-tunnel.json" = lib.mkIf (tunnel != null) {
          file = inputs.self + "/secrets/orbitae-tunnel.json.age";
        };
        # Cloudflare sends a request to the nearest connector, not a random
        # one: from a lighthouse, its own. A lighthouse that serves the
        # endpoint before it is on the mesh and in orbitae-etcd talks only to
        # itself (its agent sees no peers, its gossip pulls its own table).
        # So a joining lighthouse reaches the endpoint through those already
        # in, and serves it once it is one of them; from then on, lighthouses
        # keep each other's tables in sync over the mesh (gossipDiscover).
        systemd.services."cloudflared-tunnel-${if tunnel == null then "none" else tunnel.id}" =
          lib.mkIf (tunnel != null)
            {
              # No After=: a start job would queue behind orbitae-etcd-join's
              # job, which waits for enrolment, which goes through us.
              serviceConfig = {
                # "+": as root, the unit's own user can't see the marker (the
                # secrets directory is root-only).
                ExecStartPre = "+" + pkgs.writeShellScript "wait-orbitae-etcd-join" ''
                  # The bootstrapping lighthouse is the endpoint's first server
                  # (it enrols through it): never gated.
                  [ -e ${bootstrapMarker} ] && exit 0
                  until ${pkgs.systemd}/bin/systemctl is-active -q orbitae-etcd-join.service; do
                    echo "waiting to be an orbitae-etcd member before serving the endpoint"
                    sleep 5
                  done
                '';
                TimeoutStartSec = "infinity";
              };
            };

        environment.systemPackages = [
          pkgs.etcd
          removeNode
        ];
        environment.variables = etcdctlEnv // {
          ETCDCTL_ENDPOINTS = "http://127.0.0.1:${toString etcdPorts.client}";
        };

        systemd.services = {
          orbitae-certs = {
            description = "orbitae lighthouse TLS and etcd certificates";
            wantedBy = [ "multi-user.target" ];
            before = [
              "orbitae-lighthouse.service"
              "orbitae-etcd.service"
            ];
            serviceConfig = {
              Type = "oneshot";
              ExecStart = lib.getExe certsScript;
            };
          };

          orbitae-etcd = {
            description = "etcd for the orbitae lighthouses (not Kubernetes')";
            wantedBy = [ "multi-user.target" ];
            after = [
              "network-online.target"
              "orbitae-certs.service"
            ];
            wants = [
              "network-online.target"
              "orbitae-certs.service"
            ];
            serviceConfig = {
              ExecStart = lib.getExe etcdScript;
              Restart = "always";
              RestartSec = 5;
              LimitNOFILE = 40000;
            };
          };

          # A bootstrapping lighthouse mints its own join token in its
          # etcd (lighthouses are trusted with it anyway); retried until
          # its lighthouse and etcd answer.
          orbitae-enroll = {
            after = [ "orbitae-lighthouse.service" ];
            preStart = ''
              if [ -e ${bootstrapMarker} ] && [ ! -s ${tokenFile} ]; then
                install -d -m 0700 ${dirOf tokenFile}
                ${lib.getExe' config.services.orbitae.package "orbitae"} token add \
                  --etcd http://127.0.0.1:${toString etcdPorts.client} --roles ${role} >${tokenFile}.new
                chmod 0600 ${tokenFile}.new
                mv ${tokenFile}.new ${tokenFile}
              fi
            '';
          };

          orbitae-lighthouse = {
            after = [
              "orbitae-certs.service"
              "orbitae-etcd.service"
            ];
            wants = [
              "orbitae-certs.service"
              "orbitae-etcd.service"
            ];
            # The token is read at start: a rotated one (a new ciphertext)
            # restarts the lighthouse on the next switch.
            restartTriggers = [ (inputs.self + "/secrets/orbitae-admin-token.age") ];
          };

          orbitae-etcd-join = {
            description = "Join the orbitae etcd cluster";
            wantedBy = [ "multi-user.target" ];
            after = [ "orbitae-agent.service" ];
            environment = etcdctlEnv;
            serviceConfig = retryOneshot // {
              ExecStart = lib.getExe etcdJoinScript;
            };
            startLimitIntervalSec = 0;
          };

          orbitae-etcd-advertise = {
            description = "Advertise the seed's orbitae etcd peer URL on the mesh";
            wantedBy = [ "multi-user.target" ];
            after = [
              "orbitae-agent.service"
              "orbitae-etcd.service"
            ];
            environment = etcdctlEnv;
            serviceConfig = retryOneshot // {
              ExecStart = lib.getExe etcdAdvertiseScript;
            };
            startLimitIntervalSec = 0;
          };
        };

        # Addresses change (the mesh IP arrives after enrolment): check often.
        systemd.timers.orbitae-certs = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "1min";
            OnUnitActiveSec = "1min";
          };
        };
      })
    ]
  );
}
