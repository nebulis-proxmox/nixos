{
  config,
  pkgs,
  lib,
  inputs,
  ...
}:
let
  cfg = config.nebulis.kubernetes;
  neworkingCfg = config.nebulis.network;
  tailscaleCfg = config.nebulis.tailscale;

  thenOrNull = condition: value: if condition then value else null;

  indent =
    n: str:
    lib.strings.concatStringsSep ("\n" + (lib.concatStrings (lib.replicate n "\t"))) (
      lib.strings.splitString "\n" str
    );

  isOrbitae = cfg.mode == "orbitae";
  meshInterface = config.services.orbitae.agent.interface or "wg0";

  ipCommand =
    if cfg.mode == "tailscale" then
      "$(tailscale ip -4)"
    else if isOrbitae then
      "$(ip -4 -json addr show dev ${meshInterface} 2>/dev/null | jq -r '[.[].addr_info[]? | select(.family == \"inet\") | .local][0] // empty')"
    else
      # Ensure no IPv6 addresses are returned nor the loopback address
      "$(ip -json -br a | jq '[.[] | .addr_info[] | select(.prefixlen > 32 | not) | select(.local != \"127.0.0.1\") | .local][0]' -r)";

  tailscaleDnsCommand = thenOrNull (
    cfg.mode == "tailscale"
  ) "$(tailscale dns status | grep -A1 'suffix' | awk '{print $6}' | sed -e 's/)//g')";

  clusterHost =
    if isOrbitae then
      "127.0.0.1"
    else if cfg.mode == "tailscale" then
      "${cfg.tailscaleApiServerSvc}.${tailscaleDnsCommand}"
    else
      "${cfg.apiServerHost}";

  clusterAddr =
    "${clusterHost}:"
    + (
      if isOrbitae then
        toString cfg.apiProxyPort
      else if cfg.mode == "tailscale" then
        "443"
      else
        toString cfg.apiServerPort
    );

  etcdClusterHost =
    if cfg.mode == "tailscale" then
      "${cfg.tailscaleEtcdSvc}.${tailscaleDnsCommand}"
    else
      "${cfg.apiServerHost}";

  etcdClusterAddr =
    "${etcdClusterHost}:" + (if cfg.mode == "tailscale" then "443" else toString cfg.etcdPeerPort);

  pathPackages =
    if cfg.mode == "tailscale" then
      [
        tailscaleCfg.package
        pkgs.iptables
        pkgs.socat
      ]
    else if isOrbitae then
      [
        pkgs.jq
        pkgs.conntrack-tools
        pkgs.socat
        pkgs.ethtool
        pkgs.iptables
        pkgs.ebtables
        pkgs.cpio
        pkgs.findutils
      ]
    else
      [
        pkgs.jq
      ];

  afterUnits =
    if cfg.mode == "tailscale" then
      [ "tailscaled.service" ]
    else if isOrbitae then
      [
        "orbitae-agent.service"
        "k8s-api-proxy.service"
      ]
    else
      (if neworkingCfg.useBr0 then [ "network-addresses-br0.service" ] else [ ]);

  waitForNetwork = ''
    until [ ! -z "${ipCommand}" ] && [ "${ipCommand}" != "null" ]; do
      echo "Waiting for valid IP address..."
      sleep 1
    done
  '';

  marker = cfg.bootstrapMarker;

  # orbitae mode: a reinstalled host comes back under its old name. Its old
  # node object and, for a control plane, its old member of Kubernetes' etcd
  # (dead, with a stale peer URL) would block or weaken the join: remove them.
  # This host has no kubelet.conf yet, so anything of its name is stale.
  removeStale = ''
    kc="kubectl --kubeconfig=/etc/kubernetes/temp.conf"
    name=$(cat /proc/sys/kernel/hostname)
    if $kc get node "$name" >/dev/null 2>&1; then
      echo "removing the stale node $name"
      $kc delete node "$name"
    fi
    ${lib.optionalString isControlPlane ''
      etcd_pod=$($kc -n kube-system get pods -l component=etcd \
        --field-selector status.phase=Running -o name | grep -v "/etcd-$name$" | head -n1 || true)
      if [ -n "$etcd_pod" ]; then
        etcdctl() {
          $kc -n kube-system exec "$etcd_pod" -- etcdctl \
            --endpoints https://127.0.0.1:2379 \
            --cacert /etc/kubernetes/pki/etcd/ca.crt \
            --cert /etc/kubernetes/pki/etcd/healthcheck-client.crt \
            --key /etc/kubernetes/pki/etcd/healthcheck-client.key "$@"
        }
        etcdctl member list | awk -F', ' -v n="$name" '$3 == n {print $1}' |
          while read -r id; do
            echo "removing the stale Kubernetes etcd member $id ($name)"
            etcdctl member remove "$id"
          done
      fi
    ''}
  '';

  # orbitae mode: control planes come and go; wait for one instead of failing.
  waitForApi = lib.optionalString isOrbitae ''
    until ${clusterTestCommand}; do
      echo "Waiting for the Kubernetes API at ${clusterAddr}..."
      sleep 10
    done
  '';

  retry = lib.optionalAttrs isOrbitae {
    Restart = "on-failure";
    RestartSec = 15;
  };

  waitForDns = lib.optionalString (cfg.mode == "tailscale") ''
    until [ ! -z "${tailscaleDnsCommand}" ] && [ "${tailscaleDnsCommand}" != "search" ]; do
      echo "Waiting for Tailscale DNS suffix..."
      sleep 1
    done
  '';

  readModuleFile = file: builtins.readFile "${inputs.self}/modules/hosts/kubernetes/${file}";

  mkCertFunction = readModuleFile "scripts/mkCert.sh";

  mkCert =
    {
      ca,
      cert,
      subject,
      expirationDays,
      altNames ? { },
    }:
    let
      subjectString = lib.strings.concatStrings (
        lib.attrsets.mapAttrsToList (k: v: "/${k}=${v}") subject
      );
      subjectArg = if subjectString == "" then "" else "-subj '${subjectString}'";

      altNamesLine = builtins.concatStringsSep ", " (
        lib.attrsets.mapAttrsToList (
          kind: values:
          builtins.concatStringsSep ", " (map (v: "${kind}:${v}") (lib.lists.filter (v: v != null) values))
        ) altNames
      );

      altNamesExt = if altNamesLine == "" then "" else "subjectAltName = ${altNamesLine}";
      altNamesExtArg = if altNamesExt == "" then "" else "-addext \"${altNamesExt}\"";
      altNamesExtFileArg = if altNamesExt == "" then "" else "-extfile <(echo \"${altNamesExt}\")";
    in
    "mkCert \"${ca}\" \"${cert}\" \"${toString expirationDays}\" \"${subjectString}\" \"${altNamesExt}\"";

  mkKubeconfigFunction =
    builtins.replaceStrings
      [ "$NIX_MK_CERT_WITH_GROUP" "$NIX_MK_CERT" ]
      [
        (mkCert {
          ca = "$ca";
          cert = "$kubeconfig";
          subject = {
            CN = "$username";
            O = "$group";
          };
          expirationDays = "$expirationDays";
        })
        (mkCert {
          ca = "$ca";
          cert = "$kubeconfig";
          subject = {
            CN = "$username";
          };
          expirationDays = "$expirationDays";
        })
      ]
      (readModuleFile "scripts/mkKubeconfig.sh");

  mkKubeconfig =
    {
      ca,
      kubeconfig,
      username,
      group ? "",
      expirationDays,
      isLocal ? false,
    }:
    let
      shadowedClusterAddr = if isLocal then "$ipAddr:${toString cfg.apiServerPort}" else "$clusterAddr";
    in
    "mkKubeconfig \"${ca}\" \"${kubeconfig}\" \"${shadowedClusterAddr}\" \"${toString expirationDays}\" \"${username}\" \"${group}\"";

  mkTempSuperAdminKubeconfig =
    (mkKubeconfig {
      ca = "/etc/kubernetes/pki/ca";
      kubeconfig = "/etc/kubernetes/temp.conf";
      username = "kubernetes-super-admin";
      group = "system:masters";
      expirationDays = 1;
      isLocal = false;
    })
    + "\ntrap 'rm -f /etc/kubernetes/temp.conf' EXIT";

  # orbitae mode: pods use flannel (VXLAN over the mesh), kube-proxy stays.
  networkingYaml = lib.concatStringsSep "\n" (
    lib.optional (cfg.podSubnet != null) "  podSubnet: ${cfg.podSubnet}"
    ++ lib.optional (cfg.serviceSubnet != null) "  serviceSubnet: ${cfg.serviceSubnet}"
  );

  extraInitDocuments = lib.optionalString isOrbitae ''
    ---
    apiVersion: kubelet.config.k8s.io/v1beta1
    kind: KubeletConfiguration
    cgroupDriver: systemd
    ${lib.optionalString config.services.resolved.enable "resolvConf: /run/systemd/resolve/resolv.conf"}
    ---
    apiVersion: kubeproxy.config.k8s.io/v1alpha1
    kind: KubeProxyConfiguration
    conntrack:
      maxPerCore: 0
  '';

  flannelManifest = pkgs.runCommand "kube-flannel.yml" { } ''
    sed -e 's|"Network": "10.244.0.0/16"|"Network": "${toString cfg.podSubnet}"|' \
        -e 's|^        - --kube-subnet-mgr$|        - --kube-subnet-mgr\n        - --iface=${meshInterface}|' \
        ${
          pkgs.fetchurl {
            url = "https://github.com/flannel-io/flannel/releases/download/${cfg.flannelVersion}/kube-flannel.yml";
            hash = cfg.flannelHash;
          }
        } > $out
    grep -q -- '--iface=${meshInterface}' $out
  '';

  # kube-proxy is skipped unless something replaces it (orbitae mode keeps it).
  skippedAddons = lib.optionalString (!isOrbitae) ",addon/kube-proxy";
  ignorePreflight = lib.optionalString isOrbitae " --ignore-preflight-errors=SystemVerification";

  clusterTestCommand = "curl --silent --fail --insecure \"https://${clusterAddr}/readyz\" --max-time 10 >/dev/null";

  adminKubectl = "kubectl --kubeconfig=/etc/kubernetes/admin.conf";
  adminTempKubectl = "kubectl --kubeconfig=/etc/kubernetes/temp.conf";

  isControlPlane = builtins.elem "control-plane" cfg.kind;
  isWorker = builtins.elem "worker" cfg.kind;
  isOnlyControlNode = isControlPlane && !isWorker;
  isOnlyWorkerNode = isWorker && !isControlPlane;
  isControlAndWorker = isControlPlane && isWorker;

  toBooleanString = b: if b then "true" else "false";

  restartTailscaleSvc = lib.optionalString (
    cfg.mode == "tailscale" && (builtins.elem "control-plane" cfg.kind)
  ) "systemctl restart tailscale-${cfg.tailscaleApiServerSvc}-svc.service || true";
in
{
  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      environment.systemPackages = [
        pkgs.unstable.kubernetes
        pkgs.openssl
      ];

      age.secrets = {
        "ca-kubernetes.key".file = inputs.self + "/secrets/ca-kubernetes.key.age";
      }
      // lib.optionalAttrs isControlPlane {
        "ca-etcd.key".file = inputs.self + "/secrets/ca-etcd.key.age";
        "ca-kubernetes-front-proxy.key".file = inputs.self + "/secrets/ca-kubernetes-front-proxy.key.age";
        "sa-kubernetes.key".file = inputs.self + "/secrets/sa-kubernetes.key.age";
      };

      environment.etc = {
        "kubernetes/pki/ca.key" = {
          source = config.age.secrets."ca-kubernetes.key".path;
          mode = "0600";
        };
        "kubernetes/pki/ca.crt" = {
          text = builtins.readFile "${inputs.self}/certs/ca-kubernetes.crt";
          mode = "0644";
        };
      }
      // lib.optionalAttrs isControlPlane {
        "kubernetes/pki/front-proxy-ca.key" = {
          source = config.age.secrets."ca-kubernetes-front-proxy.key".path;
          mode = "0600";
        };
        "kubernetes/pki/front-proxy-ca.crt" = {
          text = builtins.readFile "${inputs.self}/certs/ca-kubernetes-front-proxy.crt";
          mode = "0644";
        };
        "kubernetes/pki/etcd/ca.key" = {
          source = config.age.secrets."ca-etcd.key".path;
          mode = "0600";
        };
        "kubernetes/pki/etcd/ca.crt" = {
          text = builtins.readFile "${inputs.self}/certs/ca-etcd.crt";
          mode = "0644";
        };
        "kubernetes/pki/sa.key" = {
          source = config.age.secrets."sa-kubernetes.key".path;
          mode = "0600";
        };
        "kubernetes/pki/sa.pub" = {
          text = builtins.readFile "${inputs.self}/certs/sa-kubernetes.pub";
          mode = "0644";
        };
      };

      systemd.services = (
        lib.mkMerge [
          (lib.mkIf (isControlPlane && (!isOrbitae || cfg.bootstrap || marker != null)) ({
            init-kubernetes-cluster = {
              path = [
                pkgs.openssl
                pkgs.jq
                pkgs.curl
                pkgs.gawk
                pkgs.unstable.kubernetes
                pkgs.systemd
                pkgs.cri-tools
                pkgs.mount
                pkgs.util-linux
                pkgs.iproute2
              ]
              ++ pathPackages;
              description = "Initialize Kubernetes cluster";
              documentation = [ "https://kubernetes.io/docs" ];
              after = [ "crio.service" ] ++ afterUnits;
              wants = afterUnits;
              # Configured nodes start their kubelet; nothing to do here.
              unitConfig.ConditionPathExists = [
                "!/etc/kubernetes/kubelet.conf"
              ]
              ++ lib.optional (marker != null) marker;
              wantedBy = [ "multi-user.target" ];
              enableStrictShellChecks = true;

              script =
                let
                  initConfiguration = ''
                    apiVersion: kubeadm.k8s.io/v1beta4
                    kind: InitConfiguration
                    localAPIEndpoint:
                      advertiseAddress: "$ipAddr"
                      bindPort: ${toString cfg.apiServerPort}
                    nodeRegistration:
                      kubeletExtraArgs:
                        - name: node-ip
                          value: "$ipAddr"
                    ---
                    apiVersion: kubeadm.k8s.io/v1beta4
                    kind: ClusterConfiguration
                    kubernetesVersion: ${cfg.kubernetesVersion}
                    imageRepository: registry.k8s.io
                    certificatesDir: /etc/kubernetes/pki
                    controlPlaneEndpoint: "$clusterAddr"
                    networking:
                      dnsDomain: cluster.local
                    ${networkingYaml}
                    ${extraInitDocuments}
                  '';
                in
                ''
                  if systemctl is-active --quiet kubelet.service; then
                    echo "Kubernetes cluster is already initialized on this node, skipping initialization."
                    exit 0
                  fi

                  ${waitForNetwork}
                  ${waitForDns}

                  clusterAddr="${clusterAddr}"
                  ipAddr="${ipCommand}"

                  if ${clusterTestCommand}; then
                    echo "Kubernetes API server is already running, skipping initialization of cluster."
                    exit 0
                  else
                    echo "Initializing Kubernetes cluster..."

                  	cat > /tmp/init-config.yaml <<-EOF
                  		${indent 2 initConfiguration}
                  	EOF

                    # Pull required images
                    kubeadm config images pull --config /tmp/init-config.yaml

                    kubeadm init \
                      --config /tmp/init-config.yaml \
                      --node-name="${config.networking.hostName}" \
                      --skip-certificate-key-print \
                      --skip-token-print${ignorePreflight} \
                      --skip-phases="upload-config,upload-certs,mark-control-plane,bootstrap-token,kubelet-finalize,addon,show-join-command"

                    ${restartTailscaleSvc}

                    until ${clusterTestCommand}; do
                      echo "Waiting for Kubernetes API server to be ready..."
                      sleep 1
                    done

                    kubeadm init \
                      --config /tmp/init-config.yaml \
                      --node-name="${config.networking.hostName}" \
                      --skip-certificate-key-print \
                      --skip-token-print \
                      --skip-phases="preflight,certs,kubeconfig,etcd,control-plane,kubelet-start${skippedAddons}"

                    rm -f /tmp/init-config.yaml
                    ${lib.optionalString isOrbitae "${adminKubectl} apply -f ${flannelManifest}"}
                  fi
                '';

              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
              }
              // retry;
              startLimitIntervalSec = lib.mkIf isOrbitae 0;
            };
          }))
          ({
            join-kubernetes-cluster = {
              path = [
                pkgs.openssl
                pkgs.jq
                pkgs.curl
                pkgs.gawk
                pkgs.unstable.kubernetes
                pkgs.systemd
                pkgs.cri-tools
                pkgs.mount
                pkgs.util-linux
                pkgs.iproute2
              ]
              ++ pathPackages;
              description = "Join Kubernetes cluster";
              documentation = [ "https://kubernetes.io/docs" ];
              after = [
                "crio.service"
                "init-kubernetes-cluster.service"
              ]
              ++ afterUnits;
              wants = afterUnits;
              unitConfig.ConditionPathExists = [
                "!/etc/kubernetes/kubelet.conf"
              ]
              ++ lib.optional (marker != null) "!${marker}";
              wantedBy = [ "multi-user.target" ];
              enableStrictShellChecks = true;

              script =
                let
                  controlPlaneBody = if (isControlPlane) then ''
                    controlPlane:
                      localAPIEndpoint:
                        advertiseAddress: "$ipAddr"
                        bindPort: ${toString cfg.apiServerPort}
                  '' else "";

                  joinConfiguration = ''
                    apiVersion: kubeadm.k8s.io/v1beta4
                    kind: JoinConfiguration
                    nodeRegistration:
                      kubeletExtraArgs:
                        - name: node-ip
                          value: "$ipAddr"
                    ${controlPlaneBody}
                    discovery:
                      bootstrapToken:
                        token: "$token"
                        apiServerEndpoint: "$clusterAddr"
                        caCertHashes:
                          - "sha256:$caCertHash"
                  '';
                in
                ''
                  ${mkCertFunction}
                  ${mkKubeconfigFunction}

                  if systemctl is-active --quiet kubelet.service; then
                    echo "Kubernetes cluster is already running on this node, skipping joining."
                    exit 0
                  fi

                  ${waitForNetwork}
                  ${waitForDns}

                  clusterAddr="${clusterAddr}"
                  ipAddr="${ipCommand}"

                  ${waitForApi}

                  if ${clusterTestCommand}; then
                    ${mkTempSuperAdminKubeconfig}

                    ${lib.optionalString isOrbitae removeStale}
                    token=$(kubeadm token create --kubeconfig=/etc/kubernetes/temp.conf)
                    caCertHash=$(openssl x509 -pubkey -in /etc/kubernetes/pki/ca.crt | openssl ec -pubin -outform der | openssl dgst -sha256 -hex | sed 's/^.* //')

                  	cat > /tmp/join-config.yaml <<-EOF
                  		${indent 2 joinConfiguration}
                  	EOF

                    ${
                      if isOrbitae then
                        ''
                          # A half-done join would fail every retry's preflight:
                          # reset, but keep the CAs NixOS links into pki/.
                          if ! kubeadm join --config /tmp/join-config.yaml \
                            --ignore-preflight-errors=Service-kubelet \
                            --ignore-preflight-errors=FileAvailable--etc-kubernetes-pki-ca.crt${ignorePreflight}; then
                            keep=$(mktemp -d)
                            (cd /etc/kubernetes/pki && find . -type l -print0 | cpio -0pdm --quiet "$keep")
                            kubeadm reset --force
                            (cd "$keep" && find . -type l -print0 | cpio -0pdm --quiet /etc/kubernetes/pki)
                            rm -rf "$keep"
                            exit 1
                          fi
                        ''
                      else
                        ''
                          kubeadm join --config /tmp/join-config.yaml \
                            --ignore-preflight-errors=Service-kubelet \
                            --ignore-preflight-errors=FileAvailable--etc-kubernetes-pki-ca.crt
                        ''
                    }

                    ${toString restartTailscaleSvc}

                    rm -f /tmp/join-config.yaml
                  else
                    echo "Kubernetes API server is not reachable at ${clusterAddr}, cannot join cluster."
                    exit 1
                  fi
                '';

              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
              }
              // retry;
              startLimitIntervalSec = lib.mkIf isOrbitae 0;
            };

            relabel-kubernetes-node = {
              path = [
                pkgs.openssl
                pkgs.jq
                pkgs.curl
                pkgs.gawk
                pkgs.unstable.kubernetes
                pkgs.systemd
                pkgs.cri-tools
                pkgs.mount
                pkgs.util-linux
                pkgs.iproute2
              ]
              ++ pathPackages;
              description = "Relabel Kubernetes node";
              documentation = [ "https://kubernetes.io/docs" ];
              after = [
                "init-kubernetes-cluster.service"
                "join-kubernetes-cluster.service"
                "kubelet.service"
              ]
              ++ afterUnits;
              wantedBy = [ "multi-user.target" ];
              enableStrictShellChecks = true;

              script = ''
                ${mkCertFunction}
                ${mkKubeconfigFunction}

                # A switch restarts the kubelet, and with it the API server:
                # give both time, a failure here fails the whole switch.
                for _ in $(seq 36); do
                  if systemctl is-active --quiet kubelet.service; then break; fi
                  sleep 5
                done

                if ! systemctl is-active --quiet kubelet.service; then
                  echo "Kubernetes cluster is not initialized on this node, failing to relabel."
                  exit 1
                fi

                ${waitForNetwork}
                ${waitForDns}

                clusterAddr="${clusterAddr}"

                for _ in $(seq 36); do
                  if ${clusterTestCommand}; then break; fi
                  sleep 5
                done

                if ${clusterTestCommand}; then
                  ${mkTempSuperAdminKubeconfig}

                  if ${toBooleanString isOnlyControlNode}; then
                    ${adminTempKubectl} taint node --overwrite=true ${config.networking.hostName} CriticalAddonsOnly=true:NoSchedule
                    ${adminTempKubectl} taint node --overwrite=true ${config.networking.hostName} node-role.kubernetes.io/control-plane=control-plane:NoSchedule
                    ${adminTempKubectl} label node ${config.networking.hostName} node-role.kubernetes.io/worker- || true
                  else
                    ${adminTempKubectl} taint node ${config.networking.hostName} CriticalAddonsOnly=true:NoSchedule- || true
                    ${adminTempKubectl} taint node ${config.networking.hostName} node-role.kubernetes.io/control-plane=control-plane:NoSchedule- || true
                  fi

                  if ${toBooleanString isOnlyWorkerNode}; then
                    ${adminTempKubectl} label node ${config.networking.hostName} node-role.kubernetes.io/control-plane- || true
                  fi

                  if ${toBooleanString isControlAndWorker}; then
                    ${adminTempKubectl} taint node --overwrite=true ${config.networking.hostName} node-role.kubernetes.io/control-plane=control-plane:PreferNoSchedule
                  fi

                  if ${toBooleanString isControlPlane}; then
                    ${adminTempKubectl} label node --overwrite=true ${config.networking.hostName} node-role.kubernetes.io/control-plane=control-plane
                  fi

                  if ${toBooleanString isWorker}; then
                    ${adminTempKubectl} label node --overwrite=true ${config.networking.hostName} node-role.kubernetes.io/worker=worker
                  fi

                  ${adminTempKubectl} -n kube-system rollout restart deployment coredns || true
                else
                  echo "Kubernetes API server is not reachable at ${clusterAddr}, cannot relabel node."
                  exit 1
                fi
              '';

              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
              }
              // retry;
              startLimitIntervalSec = lib.mkIf isOrbitae 0;
            };

            kubelet = {
              description = "Kubelet";
              documentation = [ "https://kubernetes.io/docs/reference/command-line-tools-reference/kubelet/" ];
              requires = [ "crio.service" ];
              after = [ "crio.service" ] ++ afterUnits;
              wants = afterUnits;
              # Idle (ExecCondition) until kubeadm has configured this node.
              wantedBy = [ "multi-user.target" ];
              path = [
                pkgs.unstable.kubernetes
                pkgs.coreutils
                pkgs.mount
                pkgs.util-linux
                pkgs.bash
                pkgs.iproute2
                pkgs.iptables
              ];

              serviceConfig = {
                # The node registers with its mesh IP: wait for it.
                ExecStartPre = lib.mkIf isOrbitae "${pkgs.bash}/bin/bash -c 'until ${pkgs.iproute2}/bin/ip -4 -o addr show dev ${meshInterface} | ${pkgs.gnugrep}/bin/grep -q inet; do sleep 2; done'";
                ExecCondition = ''
                  ${pkgs.bash}/bin/bash -c "${pkgs.coreutils}/bin/test -f /etc/kubernetes/kubelet.conf || ${pkgs.coreutils}/bin/test -f /etc/kubernetes/bootstrap-kubelet.conf"
                '';
                EnvironmentFile = "-/var/lib/kubelet/kubeadm-flags.env";
                ExecStart = ''
                  ${pkgs.unstable.kubernetes}/bin/kubelet \
                    --config=/var/lib/kubelet/config.yaml \
                    --kubeconfig=/etc/kubernetes/kubelet.conf \
                    --bootstrap-kubeconfig=/etc/kubernetes/bootstrap-kubelet.conf \
                    --v=2 \
                    $KUBELET_KUBEADM_ARGS
                '';
                Restart = if isOrbitae then "always" else "on-failure";
                RestartSec = "5";
              };
            };
          })
        ]
      );
    })
    (lib.mkIf (cfg.enable && isOrbitae) (
      let
        proxyDir = "/var/lib/k8s-api-proxy";
        proxyConfig = pkgs.writeText "k8s-api-proxy.cfg" ''
          global
            log stdout format raw daemon notice
            maxconn 4096

          defaults
            log global
            mode tcp
            timeout connect 5s
            timeout client 1h
            timeout server 1h
            timeout check 5s

          frontend k8s-api
            bind 127.0.0.1:${toString cfg.apiProxyPort}
            default_backend control-planes
        '';
        # The control planes are the lighthouses: render a backend over every
        # one the mesh knows (their API servers listen on their mesh IPs).
        renderBackends = pkgs.writeShellApplication {
          name = "k8s-api-proxy-backends";
          runtimeInputs = [
            config.services.orbitae.package
            pkgs.coreutils
            pkgs.diffutils
            pkgs.systemd
          ];
          text = ''
            render() {
              printf '%s\n' "backend control-planes" \
                "  option httpchk GET /readyz" \
                "  http-check expect status 200" \
                "  default-server check check-ssl verify none inter 5s fall 2 rise 1"
              while read -r name ip _; do
                printf '  server %s %s:${toString cfg.apiServerPort}\n' "$name" "$ip"
              done
            }
            if [ "''${1:-}" = --empty ]; then
              [ -e ${proxyDir}/backends.cfg ] || render </dev/null >${proxyDir}/backends.cfg
              exit 0
            fi
            while :; do
              # An empty answer (a lighthouse that just restarted knows no one
              # yet) keeps the last list: rendered, it would be a broken line.
              if peers=$(orbitae peers --lighthouse ${lib.escapeShellArg cfg.orbitaeLighthouse} --role lighthouse) &&
                [ -n "$peers" ]; then
                render <<<"$peers" >${proxyDir}/backends.cfg.new
                if cmp -s ${proxyDir}/backends.cfg.new ${proxyDir}/backends.cfg; then
                  rm ${proxyDir}/backends.cfg.new
                else
                  mv ${proxyDir}/backends.cfg.new ${proxyDir}/backends.cfg
                  echo "control planes: $(cut -d' ' -f1 <<<"$peers" | paste -sd' ' -)"
                  systemctl reload k8s-api-proxy || true
                fi
              fi
              sleep 15
            done
          '';
        };
      in
      {
        assertions = [
          {
            assertion = cfg.orbitaeLighthouse != "";
            message = "nebulis.kubernetes.mode = orbitae needs orbitaeLighthouse";
          }
          {
            assertion = config.services.orbitae.agent.enable;
            message = "nebulis.kubernetes.mode = orbitae runs over the mesh: enable the orbitae agent";
          }
        ];

        boot.kernelModules = [
          "br_netfilter"
          "overlay"
          "vxlan"
        ];
        boot.kernel.sysctl = {
          "net.ipv4.ip_forward" = 1;
          "net.bridge.bridge-nf-call-iptables" = 1;
          "net.bridge.bridge-nf-call-ip6tables" = 1;
        };
        # Pod and VXLAN interfaces (the agent trusts wg0 already).
        networking.firewall.trustedInterfaces = [
          "cni0"
          "flannel.1"
        ];
        # flannel installs its CNI plugin here (crio searches it first).
        systemd.tmpfiles.rules = [ "d /opt/cni/bin 0755 root root -" ];

        systemd.services.k8s-api-proxy = {
          description = "Local Kubernetes API proxy over the control planes on the mesh";
          wantedBy = [ "multi-user.target" ];
          after = [ "network.target" ];
          serviceConfig = {
            Type = "notify";
            StateDirectory = "k8s-api-proxy";
            ExecStartPre = "${lib.getExe renderBackends} --empty";
            ExecStart = "${pkgs.haproxy}/bin/haproxy -Ws -f ${proxyConfig} -f ${proxyDir}/backends.cfg";
            ExecReload = "${pkgs.coreutils}/bin/kill -USR2 $MAINPID";
            Restart = "always";
            RestartSec = 5;
          };
        };
        systemd.services.k8s-api-proxy-backends = {
          description = "Keep the local Kubernetes API proxy's control planes current";
          wantedBy = [ "multi-user.target" ];
          after = [
            "k8s-api-proxy.service"
            "orbitae-agent.service"
          ];
          serviceConfig = {
            ExecStart = lib.getExe renderBackends;
            Restart = "always";
            RestartSec = 15;
          };
        };
      }
    ))
    # Day-2 operations.
    (lib.mkIf cfg.enable (
      let
        k8s = pkgs.unstable.kubernetes;

        # Moves this node's cluster components to the Kubernetes binaries the
        # system has (a nixpkgs bump). The kubeadm-upgrade service runs it
        # after a switch or a boot; by hand, `nebulis-k8s-upgrade` prints
        # what it would do and --yes does it.
        #
        # The first control plane to move runs `kubeadm upgrade apply`, the
        # others `kubeadm upgrade node`. Workers wait until the API server is
        # at their version, then `kubeadm upgrade node`. One minor version at
        # a time, never backwards (exit 3: not retried).
        upgrade = pkgs.writeShellApplication {
          name = "nebulis-k8s-upgrade";
          runtimeInputs = [
            k8s
            pkgs.coreutils
            pkgs.gnugrep
            pkgs.gnused
            pkgs.jq
            pkgs.systemd
            pkgs.cri-tools
          ];
          text = ''
            apply=0
            [ "''${1:-}" = --yes ] && apply=1
            run() { if [ $apply = 1 ]; then "$@"; else echo "  would run: $*"; fi; }
            [ -e /etc/kubernetes/kubelet.conf ] || { echo "not part of a cluster yet"; exit 0; }
            want=$(kubeadm version -o short)
            state=/var/lib/kubelet

            older() { [ "$1" != "$2" ] && [ "$(printf '%s\n' "$1" "$2" | sort -V | head -n1)" = "$1" ]; }
            minor() { local v=''${1#v1.}; echo "''${v%%.*}"; }
            check_step() { # from
              if [ "$(minor "$want")" -lt "$(minor "$1")" ]; then
                echo "refusing to go back from $1 to $want" >&2; exit 3
              fi
              if [ "$(minor "$want")" -gt $(($(minor "$1") + 1)) ]; then
                echo "refusing to skip a minor version: $1 to $want" >&2; exit 3
              fi
            }
            api_version() { kubectl --kubeconfig "$1" get --raw /version 2>/dev/null | jq -r .gitVersion; }
            ${
              if isControlPlane then
                ''
                  node=$(cat /proc/sys/kernel/hostname)
                  conf=/etc/kubernetes/admin.conf
                  kc() { kubectl --kubeconfig $conf "$@"; }
                  have=$(sed -n 's/.*image: .*kube-apiserver:\(v[0-9.]*\).*/\1/p' \
                    /etc/kubernetes/manifests/kube-apiserver.yaml)
                  until cm=$(kc -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' 2>/dev/null); do
                    echo "waiting for the API server"; sleep 10
                  done
                  cluster=$(sed -n 's/^kubernetesVersion: v\{0,1\}/v/p' <<<"$cm")
                  echo "kubeadm $want; this control plane runs $have, the cluster is configured for $cluster"
                  if [ "$have" = "$want" ] && [ "$cluster" = "$want" ] && [ ! -e $state/nebulis-upgrading ]; then
                    echo "up to date"; exit 0
                  fi
                  check_step "$cluster"
                  others=$(kc -n kube-system get pods -l component=kube-apiserver -o json |
                    jq -r --arg me "$node" --arg v ":$want" \
                      '[.items[] | select(.spec.nodeName != $me) | .spec.containers[0].image | select(endswith($v))] | length')
                  if [ "$others" -gt 0 ] && [ ! -e $state/nebulis-upgrading ]; then
                    run kubeadm upgrade node
                  else
                    # Kept until it succeeds: a retry must apply again, even
                    # if the static pods already moved.
                    run touch $state/nebulis-upgrading
                    run kubeadm upgrade apply "$want" --yes
                  fi
                  run rm -f $state/nebulis-upgrading
                  run systemctl restart kubelet
                ''
              else
                ''
                  conf=/etc/kubernetes/kubelet.conf
                  if [ "$(cat $state/nebulis-upgraded 2>/dev/null)" = "$want" ]; then
                    echo "up to date ($want)"; exit 0
                  fi
                  while :; do
                    cluster=$(api_version $conf || true)
                    if [ -n "$cluster" ] && ! older "$cluster" "$want"; then break; fi
                    echo "waiting for the control plane to reach $want (now: ''${cluster:-no answer})"
                    [ $apply = 1 ] || break
                    sleep 15
                  done
                  before=$(sha256sum $state/config.yaml)
                  run kubeadm upgrade node
                  [ "$(sha256sum $state/config.yaml)" = "$before" ] || run systemctl restart kubelet
                  [ $apply = 0 ] || echo "$want" >$state/nebulis-upgraded
                ''
            }
          '';
        };
      in
      {
        environment.systemPackages = [ upgrade ];

        # Its definition names the kubeadm it runs, so a switch that changes
        # the Kubernetes version restarts it. Type=simple: the switch doesn't
        # wait (a worker may be waiting for the control plane).
        systemd.services.kubeadm-upgrade = lib.mkIf cfg.autoUpgrade {
          description = "Move this node to the system's Kubernetes version";
          wantedBy = [ "multi-user.target" ];
          after = [
            "crio.service"
            "kubelet.service"
            "network-online.target"
          ];
          wants = [ "network-online.target" ];
          startLimitIntervalSec = 0;
          serviceConfig = {
            Type = "simple";
            RemainAfterExit = true;
            ExecStart = "${lib.getExe upgrade} --yes";
            Restart = "on-failure";
            RestartSec = 30;
            RestartPreventExitStatus = 3;
          };
        };
      }
    ))

    # Control planes renew their kubeadm certificates (valid for a year) and
    # restart the static pods that load them: weekly, when one expires within
    # 60 days. `nebulis-k8s-certs-renew --force` does it now. The randomized
    # delay keeps control planes from restarting together.
    (lib.mkIf (cfg.enable && isControlPlane) (
      let
        renew = pkgs.writeShellApplication {
          name = "nebulis-k8s-certs-renew";
          runtimeInputs = [
            pkgs.unstable.kubernetes
            pkgs.openssl
            pkgs.cri-tools
            pkgs.coreutils
          ];
          text = ''
            force=0
            [ "''${1:-}" = --force ] && force=1
            [ -e /etc/kubernetes/manifests/kube-apiserver.yaml ] || { echo "not initialised yet"; exit 0; }
            soon=0
            for c in apiserver apiserver-kubelet-client apiserver-etcd-client front-proxy-client \
              etcd/server etcd/peer etcd/healthcheck-client; do
              if ! openssl x509 -noout -checkend ${toString (60 * 86400)} -in "/etc/kubernetes/pki/$c.crt" >/dev/null; then
                echo "$c expires within 60 days"
                soon=1
              fi
            done
            if [ $soon = 0 ] && [ $force = 0 ]; then
              echo "nothing expires within 60 days"
              exit 0
            fi
            kubeadm certs renew all
            # The kubelet recreates a static pod from its manifest once the pod is gone.
            for c in etcd kube-apiserver kube-controller-manager kube-scheduler; do
              for pod in $(crictl pods --name "$c-" -q); do
                crictl stopp "$pod" && crictl rmp "$pod"
              done
            done
            kubeadm certs check-expiration
          '';
        };
      in
      {
        environment.systemPackages = [ renew ];
        systemd.services.kubeadm-certs-renew = {
          description = "Renew the kubeadm certificates when they near expiry";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = lib.getExe renew;
          };
        };
        systemd.timers.kubeadm-certs-renew = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = "weekly";
            RandomizedDelaySec = "2d";
            Persistent = true;
          };
        };
      }
    ))

    (lib.mkIf (cfg.mode == "tailscale" && (builtins.elem "control-plane" cfg.kind)) {
      nebulis.tailscale = {
        tags = [
          "kubernetes-control-plane"
        ];

        services = {
          "${cfg.tailscaleApiServerSvc}" = {
            mode = "tcp";
            port = 443;
            target = "127.0.0.1:${toString cfg.apiServerPort}";
            systemdConfig = {
              requisite = [ "kubelet.service" ];
              after = [
                "kubelet.service"
              ];
            };
          };
        };
      };
    })
    {
      assertions = lib.mkIf cfg.enable [
        {
          assertion = cfg.enable -> (cfg.mode == "tailscale" -> tailscaleCfg.enable);
          message = "Error: Kubernetes control plane mode 'tailscale' requires Tailscale to be enabled.";
        }
        {
          assertion = cfg.enable -> (builtins.length cfg.kind) > 0;
          message = "Error: Kubernetes kind must have at least one of 'control-plane' or 'worker'.";
        }
      ];
    }
  ];
}
