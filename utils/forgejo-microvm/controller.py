#!/usr/bin/env python3
"""Start one runner microVM per queued Forgejo job, as root on the node.

Polls the organisation's waiting jobs; for each one whose `runs-on` matches a VM
profile, registers an ephemeral runner, boots a VM bound to that job attempt
(`one-job --handle`) and removes everything when it powers off. With nothing
queued, no VM, tap or firewall table exists.
"""

import json
import os
import shutil
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ORG = os.environ.get("ORG", "nebulis-infrastructure")
FORGEJO = os.environ["FORGEJO"]  # reachable from node and VMs, e.g. http://10.112.x.y:3000
TOKEN = Path(os.environ["TOKEN_FILE"]).read_text().strip()  # scope write:organization
VMS = Path(os.environ["VMS"])  # the flake's result: <profile>-<slot>/bin/...
STATE = Path(os.environ.get("STATE", "/var/lib/fjvm"))
POLL = float(os.environ.get("POLL", "3"))
JOB_TIMEOUT = float(os.environ.get("JOB_TIMEOUT", "3600"))
# The runner stops a job at JOB_TIMEOUT and reports it; the VM is killed this
# much later only if it did not power off by itself.
GRACE = 60
UPLINK = os.environ.get("UPLINK", "enp7s0")
NODE_IP = os.environ.get("NODE_IP", "116.202.53.235")

PROFILES = sorted({p.name.rsplit("-", 1)[0] for p in VMS.iterdir()})
SLOTS = sorted({int(p.name.rsplit("-", 1)[1]) for p in VMS.iterdir()})


def log(*args):
    print(*args, flush=True)


def api(method, path, body=None):
    req = urllib.request.Request(
        f"{FORGEJO}/api/v1{path}",
        method=method,
        data=None if body is None else json.dumps(body).encode(),
        headers={"Authorization": f"token {TOKEN}", "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=15) as r:
        raw = r.read()
    return json.loads(raw) if raw else None


def run(*args, check=True, **kw):
    return subprocess.run(args, check=check, text=True, capture_output=True, **kw).stdout


def firewall():
    """VMs reach the internet and Forgejo, nothing else of the node or cluster."""
    pod = run("kubectl", "-n", "apps", "get", "pod", "-l", "app=forgejo",
              "-o", "jsonpath={.items[0].status.podIP}").strip()
    run("nft", "-f", "-", input=f"""
table inet fjvm
delete table inet fjvm
table inet fjvm {{
  chain forward {{
    type filter hook forward priority -10; policy accept;
    iifname "fjvm*" ip daddr {pod} tcp dport 3000 accept
    iifname "fjvm*" ip daddr {{ 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, {NODE_IP} }} drop
  }}
  chain input {{
    type filter hook input priority -10; policy accept;
    iifname "fjvm*" ct state new drop
  }}
  chain nat {{
    type nat hook postrouting priority 100; policy accept;
    ip saddr 10.200.0.0/16 oifname "{UPLINK}" masquerade
  }}
}}
""")


class VM:
    def __init__(self, slot, profile, job):
        self.slot, self.profile, self.job = slot, profile, job
        self.tap, self.dir = f"fjvm{slot}", STATE / f"slot-{slot}"
        self.procs, self.runner = [], None
        self.started = time.time()

    def start(self):
        shutil.rmtree(self.dir, ignore_errors=True)
        (self.dir / "job").mkdir(parents=True, mode=0o700)
        runner = api("POST", f"/orgs/{ORG}/actions/runners",
                     {"name": f"{self.profile}-{self.job['id']}-{self.job['attempt']}", "ephemeral": True})
        self.runner = runner["id"]
        for name, value in (("instance", FORGEJO), ("uuid", runner["uuid"]),
                            ("token", runner["token"]), ("handle", self.job["handle"]),
                            ("timeout", str(int(JOB_TIMEOUT)))):
            path = self.dir / "job" / name
            path.touch(mode=0o600)
            path.write_text(value)
        firewall()
        run("ip", "link", "del", self.tap, check=False)
        run("ip", "tuntap", "add", "dev", self.tap, "mode", "tap", "multi_queue", "vnet_hdr")
        run("ip", "addr", "add", f"10.200.{self.slot}.1/24", "dev", self.tap)
        run("ip", "link", "set", self.tap, "up")
        vm = VMS / f"{self.profile}-{self.slot}" / "bin"
        self.spawn(vm / "virtiofsd-run", "virtiofsd.log")
        for _ in range(100):
            if any(self.dir.glob("*virtiofs*.sock")):
                break
            time.sleep(0.05)
        self.spawn(vm / "microvm-run", "console.log")

    def spawn(self, binary, logfile):
        with open(self.dir / logfile, "wb") as out:
            self.procs.append(subprocess.Popen(
                [str(binary)], cwd=self.dir, stdin=subprocess.DEVNULL, stdout=out,
                stderr=subprocess.STDOUT, start_new_session=True))

    def done(self):
        return len(self.procs) == 2 and self.procs[1].poll() is not None

    def stop(self):
        for proc in reversed(self.procs):
            for sig in (signal.SIGTERM, signal.SIGKILL):
                try:
                    os.killpg(proc.pid, sig)
                    proc.wait(timeout=5)
                    break
                except ProcessLookupError:
                    break
                except subprocess.TimeoutExpired:
                    continue
        run("ip", "link", "del", self.tap, check=False)
        if self.runner:
            try:  # Forgejo drops an ephemeral runner itself once it ran its job.
                api("DELETE", f"/orgs/{ORG}/actions/runners/{self.runner}")
            except urllib.error.HTTPError as e:
                if e.code != 404:
                    log("could not delete runner", self.runner, e)
        console = self.dir / "console.log"
        if console.exists():  # kept for debugging; the secrets are not
            shutil.copy(console, STATE / f"job-{self.job['id']}-{self.job['attempt']}.log")
        shutil.rmtree(self.dir, ignore_errors=True)


def main():
    running, tries = {}, {}  # slot -> VM, job handle -> boots
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    STATE.mkdir(parents=True, exist_ok=True, mode=0o700)
    log(f"watching {ORG} for {', '.join(PROFILES)}; {len(SLOTS)} slots")
    try:
        while True:
            for slot, vm in list(running.items()):
                age = time.time() - vm.started
                if vm.done() or age > JOB_TIMEOUT + GRACE:
                    log(f"slot {slot}: job {vm.job['id']} "
                        f"{'VM powered off' if vm.done() else 'TIMED OUT, killing VM'} after {age:.1f}s")
                    vm.stop()
                    del running[slot]
                    if not running:
                        run("nft", "delete", "table", "inet", "fjvm", check=False)
            try:
                jobs = api("GET", f"/orgs/{ORG}/actions/runners/jobs?labels={','.join(PROFILES)}") or []
            except OSError as e:
                log("poll failed:", e)
                jobs = []
            for job in sorted(jobs, key=lambda j: j["id"]):
                handle = job["handle"]
                busy = {vm.job["handle"] for vm in running.values()}
                free = [s for s in SLOTS if s not in running]
                profile = next((p for p in PROFILES if job["runs_on"] == [p]), None)
                if job["status"] != "waiting" or handle in busy or not free or not profile:
                    continue
                if tries.get(handle, 0) >= 3:
                    continue
                tries[handle] = tries.get(handle, 0) + 1
                vm = running[free[0]] = VM(free[0], profile, job)
                log(f"slot {vm.slot}: starting {profile} for job {job['id']} ({job['name']})")
                try:
                    vm.start()
                except Exception as e:  # keep serving the other jobs
                    log(f"slot {vm.slot}: start failed: {e}")
                    vm.stop()
                    del running[vm.slot]
            time.sleep(POLL)
    finally:
        for vm in running.values():
            vm.stop()
        run("nft", "delete", "table", "inet", "fjvm", check=False)


if __name__ == "__main__":
    main()
