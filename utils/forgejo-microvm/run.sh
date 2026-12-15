#!/usr/bin/env bash
# Proof of concept, run as root on the node: register one ephemeral runner with
# Forgejo, boot a runner microVM that runs one job and powers off.
# Network: tap fjvm0 (10.200.0.0/24), NATed to the internet; from the VM the
# cluster, the node and private ranges are unreachable except Forgejo :3000.
set -euo pipefail
export KUBECONFIG=${KUBECONFIG:-/etc/kubernetes/admin.conf}
here=$(cd "$(dirname "$0")" && pwd)
scope=${SCOPE:-nebulis-infrastructure}
name=fjvm-$(date +%H%M%S)
secret=$(head -c 20 /dev/urandom | od -An -tx1 | tr -d ' \n')
svc_ip=$(kubectl -n apps get svc forgejo -o jsonpath='{.spec.clusterIP}')
pod_ip=$(kubectl -n apps get pod -l app=forgejo -o jsonpath='{.items[0].status.podIP}')
t0=$(date +%s.%N)

mkdir -p /run/fjvm/job /var/lib/fjvm
rm -f /var/lib/fjvm/scratch.img /run/fjvm/job/*
printf %s "http://$svc_ip:3000" >/run/fjvm/job/instance
printf %s "$name" >/run/fjvm/job/name
(umask 077; printf %s "$secret" >/run/fjvm/job/secret)

printf %s "$secret" | kubectl -n apps exec -i deploy/forgejo -c forgejo -- su-exec git forgejo forgejo-cli actions register \
  --secret-stdin --scope "$scope" --name "$name" --labels vm-host:host,vm-docker:docker://alpine:3.22 --ephemeral

ip link del fjvm0 2>/dev/null || true
if true; then
  ip tuntap add dev fjvm0 mode tap multi_queue vnet_hdr
  ip addr add 10.200.0.1/24 dev fjvm0
  ip link set fjvm0 up
fi
nft delete table inet fjvm 2>/dev/null || true
nft -f - <<NFT
table inet fjvm {
  chain forward {
    type filter hook forward priority -10; policy accept;
    iifname "fjvm0" ip daddr $pod_ip tcp dport 3000 accept
    iifname "fjvm0" ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 116.202.53.235 } drop
  }
  chain input {
    type filter hook input priority -10; policy accept;
    iifname "fjvm0" ct state new drop
  }
  chain nat {
    type nat hook postrouting priority 100; policy accept;
    ip saddr 10.200.0.0/24 oifname "enp7s0" masquerade
  }
}
NFT

echo "runner $name registered in $scope (instance http://$svc_ip:3000); booting VM"
t1=$(date +%s.%N)
cd /var/lib/fjvm
rm -f ./*.sock
"$here/result/bin/virtiofsd-run" &
fs=$!
trap 'kill $fs 2>/dev/null || true' EXIT
for _ in $(seq 50); do ls ./*virtiofs*.sock >/dev/null 2>&1 && break; sleep 0.1; done
"$here/result/bin/microvm-run" || true
t2=$(date +%s.%N)
echo "register+network: $(awk "BEGIN{print $t1-$t0}") s; VM lifetime: $(awk "BEGIN{print $t2-$t1}") s"
[ -f /run/fjvm/job/vm-started ] && echo "kernel+init to runner start: $(awk "BEGIN{print $(cat /run/fjvm/job/vm-started)-$t1}") s"
rm -f /run/fjvm/job/secret
