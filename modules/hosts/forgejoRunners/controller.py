"""Forgejo Actions runners in microVMs, run as root on the node.

Watches the instance's waiting jobs. Each job gets a VM of the profile its
`runs-on` names: an idle one if there is one, a new one otherwise. A VM boots
without knowing its job; assigning one registers an ephemeral runner in the
job's organisation (in the repository itself for a user's own) and hands the VM
its credentials, the job handle and the owner's cache. A VM runs one job and
powers off.

Each VM runs in its own transient units with its state on disk, so jobs survive
a restart of this controller. Profiles with container images get them preloaded
by a warm-up VM onto a "golden" docker disk, which job VMs copy by reflink.

On 10.200.255.1 the node serves a pull-through mirror of Docker Hub and one
actions cache server per owner (own directory, secret and port; a VM can only
connect to its owner's). Owners are listed every few seconds: a new organisation
gets its cache at once, a user with their first job, and a deleted one loses it.
Caches go by owner id (one sequence for users and organisations), so a new owner
never inherits the cache of an old one of the same name.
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

SETTINGS = json.loads(Path(os.environ["SETTINGS"]).read_text())
TOKEN_FILE = Path(os.environ["TOKEN_FILE"])
STATE = Path(os.environ.get("STATE_DIRECTORY", "/var/lib/forgejo-runners"))
DATA = Path(SETTINGS["dataDir"])
PROFILES = SETTINGS["profiles"]
LABELS = {label: name for name, p in PROFILES.items() for label in p["labels"]}
JOB_TIMEOUT = SETTINGS["jobTimeout"]

SERVICES_IP = "10.200.255.1"
MIRROR_PORT = 5000
POLL = 1.0  # seconds between looks at the queue
REFRESH = 15  # seconds between looks at organisations and at Forgejo's addresses
GRACE = 60  # the VM of a timed-out job is killed this long after the runner should
GOLDEN_AGE = 7 * 86400


def log(*args):
    print(*args, flush=True)


def run(*args, check=True, **kw):
    return subprocess.run(list(map(str, args)), check=check, text=True, capture_output=True, **kw).stdout


class Forgejo:
    url = pod = None  # found through the cluster

    def locate(self):
        def kubectl(*args):
            return run("kubectl", "-n", SETTINGS["namespace"], "get", *args, timeout=20).strip()

        ip = kubectl("service", SETTINGS["service"], "-o", "jsonpath={.spec.clusterIP}")
        self.pod = kubectl("pod", "-l", SETTINGS["podSelector"], "-o", "jsonpath={.items[0].status.podIP}")
        self.url = f"http://{ip}:3000"

    def api(self, method, path, body=None):
        req = urllib.request.Request(
            f"{self.url}/api/v1{path}",
            method=method,
            data=None if body is None else json.dumps(body).encode(),
            headers={"Authorization": f"token {TOKEN_FILE.read_text().strip()}",
                     "Content-Type": "application/json"},
        )
        with urllib.request.urlopen(req, timeout=15) as r:
            raw = r.read()
        return json.loads(raw) if raw else None

    def owners(self, kind):
        """id -> name, of all organisations ("orgs") or all users ("users")."""
        found, page = {}, 1
        while True:
            batch = self.api("GET", f"/admin/{kind}?limit=50&page={page}") or []
            found.update({owner["id"]: owner.get("login") or owner.get("username") or owner["name"]
                          for owner in batch})
            if not batch:
                return found
            page += 1


forgejo = Forgejo()


# --- services on the node ----------------------------------------------------

def cache_port(org_id):
    path = DATA / "ports" / str(org_id)
    if not path.exists():
        used = {int(p.read_text()) for p in path.parent.iterdir()}
        path.write_text(str(next(p for p in range(8100, 9000) if p not in used)))
    return int(path.read_text())


def cache_secret(org_id):
    path = DATA / "secrets" / str(org_id)
    if not path.exists():
        path.touch(mode=0o600)
        path.write_text(secrets.token_hex(32))
    return path


def active(unit):
    state = run("systemctl", "is-active", unit, check=False).strip()
    return state in ("active", "activating", "deactivating", "reloading")


def service(unit, *command, env=()):
    """Keep a transient unit running `command`; replace it if the command changed."""
    if active(unit):
        if f"path={command[0]} " in run("systemctl", "show", "-p", "ExecStart", unit):
            return
        run("systemctl", "stop", unit)
    run("systemd-run", "--quiet", "--collect", f"--unit={unit}", "--property=Restart=on-failure",
        *[f"--setenv={e}" for e in env], *command)
    log(f"started {unit}")


def services(orgs):
    for sub in ("ports", "secrets", "config", "actions", "mirror"):
        (DATA / sub).mkdir(parents=True, exist_ok=True, mode=0o700)
    if not run("ip", "link", "show", "fjsvc", check=False):
        run("ip", "link", "add", "fjsvc", "type", "dummy")
        run("ip", "addr", "add", f"{SERVICES_IP}/32", "dev", "fjsvc")
        run("ip", "link", "set", "fjsvc", "up")

    # Deleted owners: their server, cache and secret go.
    for port in (DATA / "ports").iterdir():
        if int(port.name) not in orgs:
            run("systemctl", "stop", f"fj-cache-{port.name}.service", check=False)
            shutil.rmtree(DATA / "actions" / port.name, ignore_errors=True)
            for path in (DATA / "secrets" / port.name, DATA / "config" / port.name, port):
                path.unlink(missing_ok=True)
            log(f"owner {port.name} is gone: cache removed")

    ports = [MIRROR_PORT, *(cache_port(org) for org in orgs)]
    # Only the VMs (and the node) may talk to these, whatever address they bind.
    run("nft", "-f", "-", input=f"""
table inet fjsvc
delete table inet fjsvc
table inet fjsvc {{
  chain input {{
    type filter hook input priority -11; policy accept;
    iifname != {{ "lo", "fjvm*" }} tcp dport {{ {", ".join(map(str, ports))} }} drop
  }}
}}
""")

    mirror = DATA / "config" / "mirror.json"  # JSON is valid YAML
    mirror.write_text(json.dumps({
        "version": 0.1,
        "storage": {"filesystem": {"rootdirectory": str(DATA / "mirror")}},
        "http": {"addr": f"{SERVICES_IP}:{MIRROR_PORT}"},
        "proxy": {"remoteurl": "https://registry-1.docker.io"},
    }))
    service("fj-mirror.service", SETTINGS["registry"], "serve", mirror, env=["OTEL_TRACES_EXPORTER=none"])
    for org_id, name in orgs.items():
        config = DATA / "config" / str(org_id)
        if not config.exists():
            log(f"new cache for {name} ({org_id}) on port {cache_port(org_id)}")
        config.write_text(json.dumps({"cache": {
            "dir": str(DATA / "actions" / str(org_id)), "host": SERVICES_IP, "port": cache_port(org_id),
            "secret_url": f"file:{cache_secret(org_id)}"}}))
        service(f"fj-cache-{org_id}.service", SETTINGS["forgejoRunner"], "-c", config, "cache-server")


def firewall(vms):
    """VMs reach the internet, Forgejo, the mirror and their owner's cache."""
    if not vms:
        run("nft", "delete", "table", "inet", "fjvm", check=False)
        return
    allow = ""
    for vm in vms.values():
        ports = [MIRROR_PORT] + ([cache_port(vm.org)] if vm.org else [])
        allow += (f'    iifname "fjvm{vm.slot}" ip daddr {SERVICES_IP} tcp dport '
                  f'{{ {", ".join(map(str, ports))} }} accept\n')
    uplink = run("ip", "-4", "route", "show", "default").split(" dev ")[1].split()[0]
    run("nft", "-f", "-", input=f"""
table inet fjvm
delete table inet fjvm
table inet fjvm {{
  chain forward {{
    type filter hook forward priority -10; policy accept;
    iifname "fjvm*" ip daddr {forgejo.pod} tcp dport 3000 accept
    iifname "fjvm*" ip daddr {{ 10.0.0.0/8, 100.64.0.0/10, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16 }} drop
    iifname "fjvm*" meta nfproto ipv6 drop
  }}
  chain input {{
    type filter hook input priority -10; policy accept;
{allow}    iifname "fjvm*" ct state new drop
  }}
  chain nat {{
    type nat hook postrouting priority 100; policy accept;
    ip saddr 10.200.0.0/16 oifname "{uplink}" masquerade
  }}
}}
""")


# --- VMs ---------------------------------------------------------------------

def golden(profile):
    return STATE / f"golden-{profile}.img"


def golden_usable(profile):
    disk, meta = golden(profile), golden(profile).with_suffix(".json")
    if not PROFILES[profile]["images"]:
        return True
    return disk.exists() and meta.exists() and json.loads(meta.read_text()) == PROFILES[profile]["images"]


class VM:
    """A VM in a slot: idle, running a job, or warming up a golden disk."""

    FIELDS = ("profile", "path", "warmup", "job", "org", "runner", "scope", "started", "assigned")

    def __init__(self, slot, profile, path, warmup=False, job=None, org=None, runner=None,
                 started=None, assigned=None, scope=None):
        self.slot, self.profile, self.path, self.warmup = slot, profile, path, warmup
        self.job, self.org, self.runner, self.assigned = job, org, runner, assigned
        self.scope = scope  # API path the runner is registered under
        self.started = started or time.time()
        self.tap, self.dir = f"fjvm{slot}", STATE / f"slot-{slot}"

    @property
    def idle(self):
        return not self.warmup and self.job is None

    @property
    def what(self):
        if self.warmup:
            return f"warm-up of {self.profile}"
        return f"job {self.job['id']}" if self.job else f"idle {self.profile}"

    def unit(self, kind):
        return f"fj-vm{self.slot}-{kind}.service"

    def save(self):
        (self.dir / "vm.json").write_text(json.dumps({f: getattr(self, f) for f in self.FIELDS}))

    def boot(self):
        shutil.rmtree(self.dir, ignore_errors=True)
        (self.dir / "job").mkdir(parents=True, mode=0o700)
        if self.warmup:
            (self.dir / "job" / "prepare").touch()
        elif PROFILES[self.profile]["images"]:
            # A clone on btrfs; --sparse=always would force a full copy.
            run("cp", "--reflink=auto", golden(self.profile), self.dir / "scratch.img")
        self.save()  # outside job/, which is all the VM sees
        run("ip", "link", "del", self.tap, check=False)
        run("ip", "tuntap", "add", "dev", self.tap, "mode", "tap", "multi_queue", "vnet_hdr")
        run("ip", "addr", "add", f"10.200.{self.slot}.1/24", "dev", self.tap)
        run("ip", "link", "set", self.tap, "up")
        self.spawn("fs", "virtiofsd-run", "virtiofsd.log")
        for _ in range(100):
            if any(self.dir.glob("*virtiofs*.sock")):
                break
            time.sleep(0.05)
        self.spawn("vm", "microvm-run", "console.log")

    def spawn(self, kind, binary, logfile):
        run("systemd-run", "--quiet", "--collect", f"--unit={self.unit(kind)}",
            f"--working-directory={self.dir}", f"--setenv=PATH={os.environ['PATH']}",
            f"--property=StandardOutput=truncate:{self.dir / logfile}", f"{self.path}/bin/{binary}")

    def assign(self, job, scope):
        runner = forgejo.api("POST", f"{scope}/actions/runners",
                             {"name": f"{self.profile}-{job['id']}-{job['attempt']}", "ephemeral": True})
        self.job, self.org, self.runner, self.assigned = job, job["owner_id"], runner["id"], time.time()
        self.scope = scope
        for name, value in (("instance", forgejo.url), ("uuid", runner["uuid"]), ("token", runner["token"]),
                            ("handle", job["handle"]), ("timeout", str(JOB_TIMEOUT)),
                            ("cache-url", f"http://{SERVICES_IP}:{cache_port(self.org)}/"),
                            ("cache-secret", cache_secret(self.org).read_text())):
            path = self.dir / "job" / name
            path.unlink(missing_ok=True)
            path.touch(mode=0o600)
            path.write_text(value)

    def go(self):
        (self.dir / "job" / "go").touch()
        self.save()  # only now is the VM no longer idle to a restarted controller

    def done(self):
        return not active(self.unit("vm"))

    def stop(self):
        run("systemctl", "stop", self.unit("vm"), self.unit("fs"), check=False)
        run("ip", "link", "del", self.tap, check=False)
        if self.runner and self.scope:
            try:  # Forgejo drops an ephemeral runner itself once it ran its job.
                forgejo.api("DELETE", f"{self.scope}/actions/runners/{self.runner}")
            except urllib.error.HTTPError as e:
                if e.code != 404:
                    log("could not delete runner", self.runner, e)
            except OSError as e:
                log("could not delete runner", self.runner, e)
        if self.warmup and (self.dir / "job" / "prepared").is_file():
            os.replace(self.dir / "scratch.img", golden(self.profile))
            os.utime(golden(self.profile))
            golden(self.profile).with_suffix(".json").write_text(json.dumps(PROFILES[self.profile]["images"]))
            log(f"{self.profile}: preloaded disk ready")
        console = self.dir / "console.log"
        if console.exists():  # kept for debugging, one per slot; the secrets are not
            shutil.copy(console, STATE / f"console-{self.slot}.log")
        shutil.rmtree(self.dir, ignore_errors=True)


class Controller:
    def __init__(self):
        self.vms = {}  # slot -> VM
        self.orgs, self.served = {}, {}  # id -> name; served: who has a cache
        self.wanted = set()  # users who have had a job
        self.tries, self.warmed, self.backoff = {}, {}, {}
        self.refreshed = 0
        self.adopt()

    def adopt(self):
        """VMs left running by a previous controller."""
        for directory in STATE.glob("slot-*"):
            slot = int(directory.name.split("-")[1])
            try:
                self.vms[slot] = VM(slot, **json.loads((directory / "vm.json").read_text()))
                log(f"slot {slot}: picked up {self.vms[slot].what}")
            except (OSError, ValueError, TypeError):
                shutil.rmtree(directory, ignore_errors=True)

    def refresh(self):
        forgejo.locate()
        orgs, users = forgejo.owners("orgs"), forgejo.owners("users")
        # A user gets a cache with their first job, and keeps it.
        served = {**{i: name for i, name in users.items()
                     if i in self.wanted or (DATA / "ports" / str(i)).exists()}, **orgs}
        services(served)
        self.orgs, self.served = orgs, served
        firewall(self.vms)
        self.refreshed = time.time()

    def remove(self, vm):
        vm.stop()
        del self.vms[vm.slot]

    def free_slot(self, profile):
        if sum(vm.profile == profile for vm in self.vms.values()) >= PROFILES[profile]["max"]:
            return None
        return next((int(s) for s in PROFILES[profile]["vms"] if int(s) not in self.vms), None)

    def boot(self, profile, **kw):
        slot = self.free_slot(profile)
        if slot is None:
            return None
        vm = self.vms[slot] = VM(slot, profile, PROFILES[profile]["vms"][str(slot)], **kw)
        log(f"slot {slot}: booting {vm.what}")
        try:
            vm.boot()
            firewall(self.vms)
        except Exception as e:
            log(f"slot {slot}: boot failed: {e} {getattr(e, 'stderr', '')}")
            self.backoff[profile] = time.time() + 30
            self.remove(vm)
            return None
        return vm

    def reap(self):
        for vm in list(self.vms.values()):
            now = time.time()
            limit = (vm.assigned + JOB_TIMEOUT + GRACE if vm.job else
                     vm.started + 900 if vm.warmup else None)
            done = vm.done()
            if not done and not (limit and now > limit):
                continue
            log(f"slot {vm.slot}: {vm.what} {'powered off' if done else 'TIMED OUT, killing VM'} "
                f"after {now - (vm.assigned or vm.started):.1f}s")
            if vm.idle and now - vm.started < 60:
                self.backoff[vm.profile] = now + 30
            self.remove(vm)
            firewall(self.vms)

    def replace_stale(self):
        """Idle VMs from before an update of the VM or of its preloaded disk."""
        for vm in list(self.vms.values()):
            if not vm.idle:
                continue
            current = PROFILES.get(vm.profile, {}).get("vms", {}).get(str(vm.slot))
            disk = golden(vm.profile)
            if vm.path != current or (disk.exists() and disk.stat().st_mtime > vm.started):
                log(f"slot {vm.slot}: replacing outdated {vm.what}")
                self.remove(vm)

    def dispatch(self):
        jobs = forgejo.api("GET", f"/admin/actions/runners/jobs?labels={','.join(LABELS)}") or []
        for job in sorted(jobs, key=lambda j: j["id"]):
            runs_on = job.get("runs_on") or []
            profile = LABELS.get(runs_on[0]) if len(runs_on) == 1 else None
            handle = job.get("handle")
            if job["status"] != "waiting" or not profile or not handle:
                continue
            if any(vm.job and vm.job["handle"] == handle for vm in self.vms.values()):
                continue
            if self.tries.get(handle, 0) >= 3:
                continue
            owner = job["owner_id"]
            if owner not in self.served and time.time() - self.refreshed > 2:
                self.wanted.add(owner)
                self.refresh()  # a new organisation, or a user's first job
            if owner not in self.served:
                continue
            vm = next((v for v in self.vms.values() if v.idle and v.profile == profile), None)
            if vm is None and golden_usable(profile):
                vm = self.boot(profile)
            if vm is None:
                continue  # at its limit, or waiting for the warm-up
            self.tries[handle] = self.tries.get(handle, 0) + 1
            try:
                if owner in self.orgs:
                    scope = f"/orgs/{self.orgs[owner]}"
                else:  # users have no runners an admin can register, repositories do
                    repo = forgejo.api("GET", f"/repositories/{job['repo_id']}")
                    scope = f"/repos/{repo['full_name']}"
                vm.assign(job, scope)
                firewall(self.vms)  # opens the owner's cache
                vm.go()
                log(f"slot {vm.slot}: job {job['id']} ({job['name']}) of {self.served[owner]}")
            except Exception as e:
                log(f"slot {vm.slot}: could not assign job {job['id']}: {e} {getattr(e, 'stderr', '')}")
                if vm.job:
                    self.remove(vm)

    def provision(self):
        """Warm-ups, then the idle VMs."""
        now = time.time()
        for name, profile in PROFILES.items():
            disk = golden(name)
            stale = not golden_usable(name) or (profile["images"] and now - disk.stat().st_mtime > GOLDEN_AGE)
            warming = any(vm.warmup and vm.profile == name for vm in self.vms.values())
            if stale and not warming and now - self.warmed.get(name, 0) > 600:
                if self.boot(name, warmup=True):
                    self.warmed[name] = now
            idle = sum(vm.idle and vm.profile == name for vm in self.vms.values())
            while (idle < profile["idle"] and golden_usable(name) and now > self.backoff.get(name, 0)
                   and self.boot(name)):
                idle += 1

    def step(self):
        if time.time() - self.refreshed > REFRESH:
            self.refresh()
        self.reap()
        self.replace_stale()
        self.dispatch()
        self.provision()


def main():
    # Stopping the controller leaves the VMs running: they finish their jobs.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    STATE.mkdir(parents=True, exist_ok=True, mode=0o700)
    log(f"serving {', '.join(LABELS)}")
    controller = Controller()
    failing = None
    while True:
        try:
            controller.step()
            if failing:
                log("working again")
            failing = None
        except Exception as e:  # Forgejo or the cluster restarting, for instance
            message = f"{type(e).__name__}: {e} {getattr(e, 'stderr', '') or ''}"
            if message != failing:
                log("error:", message)
            failing = message
        time.sleep(POLL)


if __name__ == "__main__":
    main()
