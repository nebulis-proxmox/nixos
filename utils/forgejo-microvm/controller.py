#!/usr/bin/env python3
"""Start one runner microVM per queued Forgejo job, as root on the node.

Polls the organisation's waiting jobs; for each one whose `runs-on` matches a VM
profile, registers an ephemeral runner, boots a VM bound to that job attempt
(`one-job --handle`) and removes everything when it powers off. With nothing
queued, no VM, tap or firewall table exists.

Each VM runs in its own transient systemd units and its state is on disk, so
jobs survive a restart of this controller, which picks them up again.

Two services run on the node for the VMs, on 10.200.255.1: a pull-through mirror
of Docker Hub, and one actions cache server per organisation (own directory,
secret and port; a VM can only connect to its organisation's).

Profiles with container images get them preloaded: a warm-up VM pulls them onto
a "golden" docker disk, and every job VM starts from a reflink copy of it.
"""

import json
import os
import re
import secrets
import shutil
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ORGS = os.environ.get("ORGS", "nebulis-infrastructure").split(",")
FORGEJO = os.environ["FORGEJO"]  # reachable from node and VMs, e.g. http://10.112.x.y:3000
TOKEN = Path(os.environ["TOKEN_FILE"]).read_text().strip()  # scope write:organization
VMS = Path(os.environ["VMS"])  # the flake's result: <profile>-<slot>/bin/...
STATE = Path(os.environ.get("STATE", "/var/lib/fjvm"))
CACHE = Path(os.environ.get("CACHE", "/persist/save/apps/fj-runner-cache"))
SERVICES_IP = "10.200.255.1"
MIRROR_PORT = 5000
POLL = float(os.environ.get("POLL", "3"))
JOB_TIMEOUT = float(os.environ.get("JOB_TIMEOUT", "3600"))
# The runner stops a job at JOB_TIMEOUT and reports it; the VM is killed this
# much later only if it did not power off by itself.
GRACE = 60
UPLINK = os.environ.get("UPLINK", "enp7s0")
NODE_IP = os.environ.get("NODE_IP", "116.202.53.235")

PRELOAD = os.environ.get("PRELOAD", "1") == "1"
REFRESH = float(os.environ.get("REFRESH_DAYS", "7")) * 86400

PROFILES = json.loads((VMS / "profiles.json").read_text())
SLOTS = sorted({int(m[1]) for p in VMS.iterdir() if (m := re.search(r"-(\d+)$", p.name))})
LABELS = {label: name for name, p in PROFILES.items() for label in p["labels"]}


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
    allow = ""
    for state in STATE.glob("slot-*/vm.json"):
        slot = int(state.parent.name.split("-")[1])
        org = json.loads(state.read_text()).get("org")
        ports = [MIRROR_PORT] + ([cache_port(org)] if org else [])
        allow += (f'    iifname "fjvm{slot}" ip daddr {SERVICES_IP} tcp dport '
                  f'{{ {", ".join(map(str, ports))} }} accept\n')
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
{allow}    iifname "fjvm*" ct state new drop
  }}
  chain nat {{
    type nat hook postrouting priority 100; policy accept;
    ip saddr 10.200.0.0/16 oifname "{UPLINK}" masquerade
  }}
}}
""")


def golden(profile):
    return STATE / f"golden-{profile}.img"


def golden_state(profile):
    """(usable, fresh) for the profile's preloaded disk."""
    disk, meta = golden(profile), golden(profile).with_suffix(".json")
    if not (disk.exists() and meta.exists()):
        return False, False
    usable = json.loads(meta.read_text()) == PROFILES[profile]["images"]
    return usable, usable and time.time() - disk.stat().st_mtime < REFRESH


def cache_port(org):
    """Stable across restarts and changes of ORGS."""
    path = CACHE / f"{org}.port"
    if not path.exists():
        used = {int(p.read_text()) for p in CACHE.glob("*.port")}
        path.write_text(str(next(p for p in range(8100, 8200) if p not in used)))
    return int(path.read_text())


def active(unit):
    return run("systemctl", "is-active", unit, check=False).strip() in ("active", "activating", "deactivating")


def service(unit, *command, env=()):
    if not active(unit):
        run("systemd-run", "--quiet", "--collect", f"--unit={unit}", "--property=Restart=on-failure",
            *[f"--setenv={e}" for e in env], *map(str, command))


def services():
    """The image mirror and the per-organisation cache servers. Left running."""
    CACHE.mkdir(parents=True, exist_ok=True, mode=0o700)
    if run("ip", "link", "show", "fjsvc", check=False) == "":
        run("ip", "link", "add", "fjsvc", "type", "dummy")
        run("ip", "addr", "add", f"{SERVICES_IP}/32", "dev", "fjsvc")
        run("ip", "link", "set", "fjsvc", "up")
    (CACHE / "mirror.yml").write_text(json.dumps({  # JSON is valid YAML
        "version": 0.1,
        "storage": {"filesystem": {"rootdirectory": str(CACHE / "mirror")}},
        "http": {"addr": f"{SERVICES_IP}:{MIRROR_PORT}"},
        "proxy": {"remoteurl": "https://registry-1.docker.io"},
    }))
    service("fj-mirror.service", VMS / "registry" / "bin" / "registry", "serve", CACHE / "mirror.yml",
            env=["OTEL_TRACES_EXPORTER=none"])
    for org in ORGS:
        secret, config = CACHE / f"{org}.secret", CACHE / f"{org}.yml"
        if not secret.exists():
            secret.touch(mode=0o600)
            secret.write_text(secrets.token_hex(32))
        config.write_text(json.dumps({"cache": {
            "dir": str(CACHE / "actions" / org), "host": SERVICES_IP, "port": cache_port(org),
            "secret_url": f"file:{secret}"}}))
        service(f"fj-cache-{org}.service", VMS / "forgejo-runner" / "bin" / "forgejo-runner",
                "-c", config, "cache-server")
    # Only the VMs (and the node) may talk to these, whatever address they bind.
    ports = ", ".join(map(str, [MIRROR_PORT, *map(cache_port, ORGS)]))
    run("nft", "-f", "-", input=f"""
table inet fjsvc
delete table inet fjsvc
table inet fjsvc {{
  chain input {{
    type filter hook input priority -11; policy accept;
    iifname != {{ "lo", "fjvm*" }} tcp dport {{ {ports} }} drop
  }}
}}
""")


def allow_services():
    """An accept in nixos-fw: nft accepts cannot override its final refusal."""
    rule = ["nixos-fw", "-i", "fjvm+", "-d", SERVICES_IP, "-p", "tcp", "-j", "nixos-fw-accept"]
    if subprocess.run(["iptables", "-C", *rule], capture_output=True).returncode != 0:
        run("iptables", "-I", *rule)


class VM:
    """A VM in a slot: running one job, or (job None) warming up a golden disk."""

    def __init__(self, slot, profile, job, org=None, runner=None, started=None):
        self.slot, self.profile, self.job, self.runner = slot, profile, job, runner
        self.org = org
        self.started = started or time.time()
        self.tap, self.dir = f"fjvm{slot}", STATE / f"slot-{slot}"

    @property
    def what(self):
        return f"job {self.job['id']}" if self.job else f"warm-up of {self.profile}"

    def unit(self, kind):
        return f"fj-vm{self.slot}-{kind}.service"

    def start(self):
        shutil.rmtree(self.dir, ignore_errors=True)
        (self.dir / "job").mkdir(parents=True, mode=0o700)
        if self.job:
            runner = api("POST", f"/orgs/{self.org}/actions/runners",
                         {"name": f"{self.profile}-{self.job['id']}-{self.job['attempt']}", "ephemeral": True})
            self.runner = runner["id"]
            for name, value in (("instance", FORGEJO), ("uuid", runner["uuid"]),
                                ("token", runner["token"]), ("handle", self.job["handle"]),
                                ("timeout", str(int(JOB_TIMEOUT))),
                                ("cache-url", f"http://{SERVICES_IP}:{cache_port(self.org)}/"),
                                ("cache-secret", (CACHE / f"{self.org}.secret").read_text())):
                path = self.dir / "job" / name
                path.touch(mode=0o600)
                path.write_text(value)
            if PRELOAD and PROFILES[self.profile]["images"]:
                run("cp", "--reflink=auto", "--sparse=always", str(golden(self.profile)),
                    str(self.dir / "scratch.img"))
        else:
            (self.dir / "job" / "prepare").touch()
        # Outside job/, which is all the VM can see.
        (self.dir / "vm.json").write_text(json.dumps(
            {"profile": self.profile, "job": self.job, "org": self.org, "runner": self.runner, "started": self.started}))
        firewall()
        allow_services()
        run("ip", "link", "del", self.tap, check=False)
        run("ip", "tuntap", "add", "dev", self.tap, "mode", "tap", "multi_queue", "vnet_hdr")
        run("ip", "addr", "add", f"10.200.{self.slot}.1/24", "dev", self.tap)
        run("ip", "link", "set", self.tap, "up")
        vm = VMS / f"{self.profile}-{self.slot}" / "bin"
        self.spawn("fs", vm / "virtiofsd-run", "virtiofsd.log")
        for _ in range(100):
            if any(self.dir.glob("*virtiofs*.sock")):
                break
            time.sleep(0.05)
        self.spawn("vm", vm / "microvm-run", "console.log")

    def spawn(self, kind, binary, logfile):
        run("systemd-run", "--quiet", "--collect", f"--unit={self.unit(kind)}",
            f"--working-directory={self.dir}", f"--setenv=PATH={os.environ['PATH']}",
            f"--property=StandardOutput=truncate:{self.dir / logfile}", str(binary))

    def done(self):
        state = run("systemctl", "is-active", self.unit("vm"), check=False).strip()
        return state not in ("active", "activating", "deactivating")

    def stop(self):
        run("systemctl", "stop", self.unit("vm"), self.unit("fs"), check=False)
        run("ip", "link", "del", self.tap, check=False)
        if self.runner:
            try:  # Forgejo drops an ephemeral runner itself once it ran its job.
                api("DELETE", f"/orgs/{self.org}/actions/runners/{self.runner}")
            except urllib.error.HTTPError as e:
                if e.code != 404:
                    log("could not delete runner", self.runner, e)
        if not self.job and (self.dir / "job" / "prepared").exists():
            os.replace(self.dir / "scratch.img", golden(self.profile))
            os.utime(golden(self.profile))
            golden(self.profile).with_suffix(".json").write_text(json.dumps(PROFILES[self.profile]["images"]))
            log(f"{self.profile}: preloaded disk ready")
        console = self.dir / "console.log"
        if console.exists():  # kept for debugging; the secrets are not
            name = f"job-{self.job['id']}-{self.job['attempt']}" if self.job else f"warmup-{self.profile}"
            shutil.copy(console, STATE / f"{name}.log")
        shutil.rmtree(self.dir, ignore_errors=True)


def adopt():
    """VMs left running by a previous controller."""
    running = {}
    for directory in STATE.glob("slot-*"):
        slot = int(directory.name.split("-")[1])
        try:
            state = json.loads((directory / "vm.json").read_text())
        except (OSError, ValueError):
            shutil.rmtree(directory, ignore_errors=True)
            continue
        running[slot] = VM(slot, **state)
        log(f"slot {slot}: picked up {running[slot].what}")
    return running


def main():
    tries, warmed = {}, {}  # job handle -> boots; profile -> last warm-up
    # Stopping the controller leaves the VMs running: they finish their jobs.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    STATE.mkdir(parents=True, exist_ok=True, mode=0o700)
    log(f"watching {', '.join(ORGS)} for {', '.join(LABELS)}; {len(SLOTS)} slots")
    services()
    running = adopt()

    def launch(vm):
        running[vm.slot] = vm
        log(f"slot {vm.slot}: starting {vm.profile} for {vm.what}")
        try:
            vm.start()
        except Exception as e:  # keep serving the other jobs
            log(f"slot {vm.slot}: start failed: {e} {getattr(e, 'stderr', '')}")
            vm.stop()
            del running[vm.slot]

    while True:
        for slot, vm in list(running.items()):
            age = time.time() - vm.started
            if vm.done() or age > JOB_TIMEOUT + GRACE:
                log(f"slot {slot}: {vm.what} "
                    f"{'VM powered off' if vm.done() else 'TIMED OUT, killing VM'} after {age:.1f}s")
                vm.stop()
                del running[slot]
        if not running:
            run("nft", "delete", "table", "inet", "fjvm", check=False)

        for name, profile in PROFILES.items():
            free = [s for s in SLOTS if s not in running]
            warming = any(vm.job is None and vm.profile == name for vm in running.values())
            if (PRELOAD and profile["images"] and free and not warming
                    and not golden_state(name)[1] and time.time() - warmed.get(name, 0) > 600):
                warmed[name] = time.time()
                launch(VM(free[0], name, None))

        jobs = []
        for org in ORGS:
            try:
                found = api("GET", f"/orgs/{org}/actions/runners/jobs?labels={','.join(LABELS)}") or []
            except OSError as e:
                log(f"poll of {org} failed:", e)
                continue
            jobs += [dict(job, org=org) for job in found]
        for job in sorted(jobs, key=lambda j: j["id"]):
            handle = job["handle"]
            busy = {vm.job["handle"] for vm in running.values() if vm.job}
            free = [s for s in SLOTS if s not in running]
            profile = LABELS.get(job["runs_on"][0]) if len(job["runs_on"]) == 1 else None
            if job["status"] != "waiting" or handle in busy or not free or not profile:
                continue
            if PRELOAD and PROFILES[profile]["images"] and not golden_state(profile)[0]:
                continue  # waits for the warm-up
            if tries.get(handle, 0) >= 3:
                continue
            tries[handle] = tries.get(handle, 0) + 1
            launch(VM(free[0], profile, job, job["org"]))
        time.sleep(POLL)


if __name__ == "__main__":
    main()
