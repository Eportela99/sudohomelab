#!/usr/bin/env python3
"""Smoke-test one or more catalog apps against the throwaway test VMs.

Every app gets a VM rolled back to a known-clean snapshot first, so no test can
be contaminated by the one before it. Then the whole lifecycle runs and the
machine is checked against a fingerprint taken before anything was installed:

    rollback -> fingerprint -> install -> verify -> reinstall (idempotent)
             -> uninstall (keep data) -> verify data survived -> install again
             -> purge -> verify nothing is left -> fingerprint diff

A pass writes `tested.<platform>` into the app's manifest. Nothing else may
write that field: an app with no passing run shows as `planned` on the website
and gets no install command, which makes shipping an untested app impossible
by accident.

    python tools/smoke-test.py --app jellyfin
    python tools/smoke-test.py --app jellyfin --mode native
    python tools/smoke-test.py --all --platform linux
    python tools/smoke-test.py --app pihole --no-rollback --keep   # iterating
    python tools/smoke-test.py --app jellyfin --fixture busy-host  # contested ports

The sudo password comes from $SHL_TEST_PASS or ~/.shl-testlab, never the repo.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import subprocess
import sys
import time
from datetime import date
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LAB = json.loads((ROOT / "tools" / "testlab.json").read_text(encoding="utf-8"))
APPS = ROOT / "apps"
REPORT = ROOT / "dist" / "smoke-report.json"

RAW = "https://raw.githubusercontent.com/Eportela99/sudohomelab/main"

C_OK, C_BAD, C_WARN, C_DIM, C_OFF = "\033[32m", "\033[31m", "\033[33m", "\033[90m", "\033[0m"
if os.name == "nt" and not os.environ.get("WT_SESSION"):
    os.system("")  # ask the console host for ANSI

# Installer output is full of box-drawing and tick marks, and a Windows console
# defaults to cp1252. Without this the harness dies inside its own print() with
# "charmap codec can't encode character" and reports a harness failure for an
# app that was installing perfectly well.
for _stream in (sys.stdout, sys.stderr):
    try:
        _stream.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass


def password() -> str:
    pw = os.environ.get("SHL_TEST_PASS")
    if pw:
        return pw
    f = Path.home() / ".shl-testlab"
    if f.is_file():
        return f.read_text(encoding="utf-8").strip()
    sys.exit("No test password. Set $SHL_TEST_PASS or put it in ~/.shl-testlab (chmod 600).")


# ── plumbing ──────────────────────────────────────────────────────────────────

def sh(cmd: list[str], timeout: int = 120) -> tuple[int, str]:
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout,
                           encoding="utf-8", errors="replace")
        return p.returncode, (p.stdout or "") + (p.stderr or "")
    except subprocess.TimeoutExpired:
        return 124, f"timed out after {timeout}s"


def ssh(dest: str, script: str, timeout: int = 300) -> tuple[int, str]:
    return sh(["ssh", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=no",
               "-o", "ConnectTimeout=10", dest, script], timeout)


def ssh_sudo(tgt: dict, script: str, timeout: int = 900) -> tuple[int, str]:
    """Run a command as root, using whichever sudo trick this platform needs."""
    method = tgt["sudo"]
    if method == "root":
        return ssh(tgt["ssh"], script, timeout)
    if method == "askpass":
        return ssh(tgt["ssh"], f"SUDO_ASKPASS=/tmp/.shl-ap sudo -A bash -c {shlex.quote(script)}", timeout)
    if method == "stdin":
        pw = shlex.quote(password())
        return ssh(tgt["ssh"], f"echo {pw} | sudo -S -p '' bash -c {shlex.quote(script)}", timeout)
    raise SystemExit(f"unknown sudo method {method!r}")


def prime_sudo(tgt: dict) -> None:
    """Ubuntu 26.04 needs an askpass helper on the box itself."""
    if tgt["sudo"] != "askpass":
        return
    pw = password().replace("'", "'\\''")
    ssh(tgt["ssh"], f"printf '#!/bin/sh\\necho {shlex.quote(pw)}\\n' > /tmp/.shl-ap && chmod 700 /tmp/.shl-ap", 60)


def rollback(tgt: dict, snapshot: str | None = None) -> None:
    snap = snapshot or tgt["snapshot"]
    hv = LAB["hypervisor"]["host"]
    say(f"rolling {tgt['name']} back to '{snap}'", dim=True)
    rc, out = sh(["ssh", "-o", "BatchMode=yes", hv,
                  f"qm rollback {tgt['vmid']} {snap} && qm start {tgt['vmid']}"], 600)
    if rc != 0 and "already running" not in out:
        raise RuntimeError(f"rollback failed: {out.strip()[:300]}")
    deadline = time.time() + 300
    while time.time() < deadline:
        if ssh(tgt["ssh"], "true", 15)[0] == 0:
            prime_sudo(tgt)
            return
        time.sleep(5)
    raise RuntimeError("VM did not come back after rollback")


def say(msg: str, dim: bool = False) -> None:
    print(f"{C_DIM if dim else ''}    {msg}{C_OFF if dim else ''}", flush=True)


# ── manifest helpers ──────────────────────────────────────────────────────────

def load_app(app_id: str) -> dict:
    import yaml
    f = APPS / app_id / "app.yaml"
    if not f.is_file():
        sys.exit(f"no manifest at {f}")
    return yaml.safe_load(f.read_text(encoding="utf-8"))


def app_ports(m: dict) -> list[dict]:
    return m.get("ports") or []


def exposed_tcp(m: dict) -> list[int]:
    return [p["default"] for p in app_ports(m)
            if p.get("expose", True) and p.get("protocol", "tcp") == "tcp"]


# ── the machine fingerprint ───────────────────────────────────────────────────
# Taken before anything is installed and again after purge. Anything an app
# leaves behind shows up as a diff, including things no per-app assertion would
# ever think to check.

FINGERPRINT = r"""
echo "## ports"
ss -Hltun 2>/dev/null | awk '{print $1, $5}' | sed 's/.*://' | sort -u
echo "## units"
systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null | awk '{print $1}' | sort
echo "## sudohomelab"
ls -A /opt/sudohomelab/apps 2>/dev/null | sort
echo "## apt-sources"
ls -A /etc/apt/sources.list.d 2>/dev/null | sort
echo "## apt-keyrings"
ls -A /etc/apt/keyrings 2>/dev/null | sort
echo "## containers"
docker ps -a --format '{{.Names}}' 2>/dev/null | sort
echo "## volumes"
docker volume ls -q 2>/dev/null | sort
echo "## groups"
getent group 2>/dev/null | cut -d: -f1 | sort
"""


def fingerprint(tgt: dict, settle: bool = False) -> dict[str, set[str]]:
    """settle=True waits until two consecutive samples agree.

    TrueNAS carries on starting middleware services for a minute or more after
    boot. Sampling the baseline too early made SMB (nmbd, winbind, wsdd and
    their ports) show up in the diff as though an app had left it behind.
    """
    if settle:
        prev, stable = None, 0
        for _ in range(12):
            cur = fingerprint(tgt)
            if prev is not None and cur == prev:
                stable += 1
                if stable >= 1:
                    return cur
            else:
                stable = 0
            prev = cur
            time.sleep(10)
        say("machine never settled; using the last sample", dim=True)
        return prev or {}

    rc, out = ssh_sudo(tgt, FINGERPRINT, 180)
    section, data = None, {}
    for line in out.splitlines():
        if line.startswith("## "):
            section = line[3:].strip()
            data[section] = set()
        elif section and line.strip():
            data[section].add(line.strip())
    return data


# Things an install may legitimately leave behind after a purge. These are
# reported, never failed on, because removing them would break other apps:
#   - Docker itself is shared infrastructure; purging Jellyfin must not take
#     away the engine that Immich and Vaultwarden are also using.
#   - the shared media group is relied on by the Media Stack.
EXPECTED_RESIDUE = (
    r"\+ units: (docker|containerd)\.service",
    r"\+ groups: (media|docker)$",
)

# Ambient churn that has nothing to do with us: systemd's own transient units,
# apt/snap housekeeping, and services that start or stop on their own between
# the two samples.
AMBIENT = (
    r"(session-|user@|run-|systemd-|logrotate|man-db|apt-daily|motd|dpkg|fwupd)",
    r"units: (packagekit|snapd|unattended-upgrades|update-notifier)",
    # dbus/socket-activated system services. They come up on demand during apt
    # work and have nothing to do with the app being installed.
    r"units: (upower|polkit|accounts-daemon|udisks2|ModemManager|rtkit-daemon|colord)",
    # podman/PVE network helpers that start and stop on their own.
    r"units: (netavark|pve-daily-update|pvesr)",
    r"ports: (68|546|5353)$",
)


def fp_diff(before: dict, after: dict) -> tuple[list[str], list[str]]:
    """→ (unexpected, expected_residue). Only the first list is a failure."""
    raw = []
    for sect in sorted(set(before) | set(after)):
        for item in sorted(after.get(sect, set()) - before.get(sect, set())):
            raw.append(f"+ {sect}: {item}")
        for item in sorted(before.get(sect, set()) - after.get(sect, set())):
            raw.append(f"- {sect}: {item}")

    unexpected, expected = [], []
    for d in raw:
        if any(re.search(pat, d) for pat in AMBIENT):
            continue
        if any(re.search(pat, d) for pat in EXPECTED_RESIDUE):
            expected.append(d)
        else:
            unexpected.append(d)
    return unexpected, expected


# ── the checks ────────────────────────────────────────────────────────────────

class Result:
    def __init__(self, app: str, platform: str, mode: str):
        self.app, self.platform, self.mode = app, platform, mode
        self.steps: list[dict] = []
        self.started = time.time()

    def step(self, name: str, ok: bool, detail: str = "") -> bool:
        self.steps.append({"step": name, "ok": ok, "detail": detail[:2000]})
        mark = f"{C_OK}PASS{C_OFF}" if ok else f"{C_BAD}FAIL{C_OFF}"
        print(f"  [{mark}] {name}" + (f"  {C_DIM}{detail[:140]}{C_OFF}" if detail and not ok else ""), flush=True)
        return ok

    @property
    def ok(self) -> bool:
        return all(s["ok"] for s in self.steps)

    def as_dict(self) -> dict:
        return {"app": self.app, "platform": self.platform, "mode": self.mode,
                "ok": self.ok, "seconds": round(time.time() - self.started),
                "steps": self.steps}


def px_container(tgt: dict, app_id: str) -> tuple[str, str]:
    """→ (ctid, ip) for a Proxmox install, read from the file the adapter wrote."""
    _, out = ssh_sudo(tgt, f"cat /opt/sudohomelab/apps/{app_id}/.proxmox 2>/dev/null || true", 60)
    vals = dict(l.split("=", 1) for l in out.strip().splitlines() if "=" in l)
    return vals.get("CTID", ""), vals.get("CT_IP", "")


def px_ct_exists(tgt: dict, ctid: str) -> bool:
    """Ask Proxmox, never the .proxmox file: that file lives in $HOST_SETTINGS,
    which an uninstall-keeping-data deliberately leaves behind, so it still
    names a container long after the container is gone."""
    if not ctid:
        return False
    rc, _ = ssh_sudo(tgt, f"pct config {shlex.quote(ctid)} >/dev/null 2>&1", 60)
    return rc == 0


def install_cmd(tgt: dict, app_id: str, mode: str, extra: str = "") -> str:
    # Absolute, because "~" becomes /root the moment sudo is involved and the
    # tree was staged into the login user's home.
    flag = " --native" if mode == "native" else ""
    return f"bash {tgt['_stage']}/{tgt['adapter']} --app={app_id}{flag} --yes {extra}".strip()


def stage_repo(tgt: dict) -> None:
    """Copy the working tree to the VM, so we test what is on disk, not what is
    on GitHub. (test_published() covers the GitHub path separately.)"""
    rc, home = ssh(tgt["ssh"], "echo $HOME", 30)
    tgt["_stage"] = (home.strip() or "/tmp") + "/shl"
    say(f"staging the working tree to {tgt['_stage']}", dim=True)
    # Only the dirs that exist: truenas/ and proxmox/ are not written yet.
    want = [d for d in ("core", "linux", "truenas", "proxmox", "apps", "dist", "categories")
            if (ROOT / d).is_dir()]
    tar = subprocess.Popen(["tar", "czf", "-", *want],
                           cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    p = subprocess.Popen(["ssh", "-o", "BatchMode=yes", tgt["ssh"],
                          "rm -rf ~/shl && mkdir -p ~/shl && tar xzf - --no-same-owner -C ~/shl"],
                         stdin=tar.stdout, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    tar.stdout.close()
    p.communicate(timeout=300)

    # Normalise line endings in the staged copy.
    #
    # GitHub serves these files LF (.gitattributes pins it), so a curl install is
    # always fine - but the harness stages the WORKING TREE, and anything a Windows
    # tool wrote here lands CRLF. bash then dies on the first line carrying a CR:
    #     core/engine.sh: line 20: $'\r': command not found
    # which points at a line that is not the problem and reads exactly like a broken
    # manifest. It cost one VM cycle for Plex and another for Audiobookshelf.
    local_crlf = [f.relative_to(ROOT) for d in want for f in (ROOT / d).rglob('*')
                  if f.suffix in ('.sh', '.py', '.yaml', '.yml', '.json')
                  and f.is_file() and bytes([13, 10]) in f.read_bytes()]
    if local_crlf:
        shown = ', '.join(str(f) for f in local_crlf[:4])
        say(f'normalising CRLF in {len(local_crlf)} staged file(s): {shown}'
            + (' ...' if len(local_crlf) > 4 else ''), dim=True)
        stage = tgt['_stage']
        sed = "-exec sed -i 's/\r$//' {} +"
        fix = ' ; '.join("find {} -type f -name '*.{}' {}".format(stage, ext, sed)
                         for ext in ('sh', 'py', 'yaml', 'yml', 'json'))
        ssh(tgt['ssh'], fix, 180)


def listening_ports(tgt: dict, platform: str, app_id: str, ports: list) -> tuple:
    """Which of the app's declared ports are really open, asked of the machine
    that actually runs it. On Proxmox that is inside the LXC: the container has
    its own netns and the host cannot see any of it.

    Returns (open_ports, raw_output). An empty set with output is a real
    answer (nothing listening); an empty set with no output means we could not
    ask, which the caller must not read as success."""
    if not ports:
        return set(), ""
    checks = " ; ".join(f"ss -Hltn 'sport = :{p}' | grep -q . && echo {p}:open || echo {p}:CLOSED"
                        for p in ports)
    if platform == "proxmox":
        ctid, _ = px_container(tgt, app_id)
        if not ctid:
            return set(), ""
        _, out = ssh_sudo(tgt, f"pct exec {ctid} -- sh -c {shlex.quote(checks)}", 120)
    else:
        _, out = ssh(tgt["ssh"], checks, 60)
    return {int(x.split(":")[0]) for x in re.findall(r"\d+:open", out)}, out


def run_app(app_id: str, platform: str, mode: str, args) -> Result:
    tgt = LAB["targets"][platform]
    m = load_app(app_id)
    r = Result(app_id, platform, mode)
    svc = (m.get("install", {}).get("native", {}) or {}).get("service", "")
    ports = exposed_tcp(m)
    health = m.get("health") or {}

    print(f"\n{'=' * 72}\n{app_id}  ·  {platform}  ·  {mode}\n{'=' * 72}", flush=True)

    if not args.no_rollback:
        snap = LAB["fixtures"][args.fixture]["snapshot"] if args.fixture else None
        rollback(tgt, snap)
    else:
        prime_sudo(tgt)

    stage_repo(tgt)
    say("waiting for the machine to settle", dim=True)
    before = fingerprint(tgt, settle=True)

    # 1 ── install
    rc, out = ssh_sudo(tgt, install_cmd(tgt, app_id, mode))
    if not r.step("install", rc == 0, out[-2000:]):
        return r

    # 2 ── it is actually answering
    if health:
        # Anchored to the app's own display name on purpose. The Proxmox
        # adapter prints "Container <id> is up at <ip>", which satisfied a bare
        # "is (up|listening)" -- so this step passed on Proxmox without the
        # health check having reported anything at all.
        ok = bool(re.search(rf"{re.escape(m['name'])} is (up|listening)", out))
        r.step("health check reported up", ok, out[-400:])

    # 3 ── the port is really open, independently of what the installer said
    open_before = set()
    if ports:
        open_before, pout = listening_ports(tgt, platform, app_id, ports)
        label = "ports listening (in the container)" if platform == "proxmox" else "ports listening"
        r.step(label, bool(pout.strip()) and "CLOSED" not in pout,
               pout.strip() or "could not ask the machine which ports are open")

    # 4 ── native: the service is enabled so it survives a reboot
    if mode == "native" and svc:
        cmd = f"systemctl is-active {svc}; systemctl is-enabled {svc}"
        if platform == "proxmox":
            ctid, _ = px_container(tgt, app_id)
            _, sout = ssh_sudo(tgt, f"pct exec {ctid} -- sh -c {shlex.quote(cmd)}", 120) if ctid else (1, "")
        else:
            _, sout = ssh(tgt["ssh"], cmd, 60)
        r.step("service active and enabled",
               "active" in sout and "enabled" in sout, sout.strip())

    # 5 ── reinstall must not move the ports (the 8096 -> 8097 bug)
    #
    # This used to grep the installer's output for "port <n>" or "Reusing",
    # which is prose and differs per adapter: the Proxmox adapter prints its
    # ports as `ui_kv "Admin UI" "8080/tcp"` and a URL, so the pattern matched
    # nothing and EVERY port looked moved. Ask the machine instead - the same
    # set of ports open before and after is the actual invariant, and it holds
    # on a busy host too, where the engine is SUPPOSED to have moved one.
    rc, out2 = ssh_sudo(tgt, install_cmd(tgt, app_id, mode))
    open_after, pout2 = listening_ports(tgt, platform, app_id, ports)
    if ports:
        same = bool(pout2.strip()) and open_after == open_before
        detail = (f"before: {sorted(open_before) or 'none'} · after: {sorted(open_after) or 'none'}"
                  if pout2.strip() else "could not ask the machine which ports are open")
    else:
        same, detail = True, "no exposed ports to compare"
    # On a failure show BOTH the comparison and the installer's own output: a
    # reinstall that exits 0 and still leaves nothing listening says nothing
    # about why, and the comparison alone sent me back for another VM cycle.
    ok5 = rc == 0 and same
    r.step("reinstall is idempotent", ok5,
           detail if ok5 else f"{detail}\n--- reinstall output (tail) ---\n{out2[-2000:]}")

    # 6 ── uninstall keeping data
    rc, out3 = ssh_sudo(tgt, install_cmd(tgt, app_id, mode, "--uninstall"))
    r.step("uninstall (keep data)", rc == 0, out3[-400:])

    _, dout = ssh_sudo(tgt, f"ls -A /opt/sudohomelab/apps/{app_id}/data 2>/dev/null | head -5; "
                            f"test -f /opt/sudohomelab/apps/{app_id}/state.json && echo STATE_PRESENT || echo state_cleared")
    if mode == "compose":
        if platform == "proxmox":
            # Proxmox's contract is deliberately the OPPOSITE of Linux's and
            # the assertion used to apply Linux's blindly. Here --uninstall
            # destroys the LXC and KEEPS $HOST_SETTINGS, state.json included,
            # which is exactly what makes "a reinstall comes back as it was"
            # (port re-adoption) work - see proxmox/app.sh's uninstall branch.
            ctid_was, _ = px_container(tgt, app_id)
            still_there = px_ct_exists(tgt, ctid_was)
            kept = bool(dout.strip()) and "STATE_PRESENT" in dout
            r.step("data and settings survived the uninstall", kept, dout.strip())
            r.step("the LXC itself is gone", not still_there,
                   f"container {ctid_was} still exists" if still_there
                   else f"container {ctid_was or '?'} destroyed, settings kept")
        else:
            r.step("data survived the uninstall", "state_cleared" in dout, dout.strip())

    # 7 ── and it comes back
    rc, _ = ssh_sudo(tgt, install_cmd(tgt, app_id, mode))
    r.step("reinstall after uninstall", rc == 0)

    # 8 ── purge
    rc, out4 = ssh_sudo(tgt, install_cmd(tgt, app_id, mode, "--uninstall --purge"))
    r.step("purge", rc == 0, out4[-400:])

    if args.keep:
        say("--keep: leaving the VM as-is for inspection", dim=True)
        return r

    # 9 ── nothing of ours is left
    _, cout = ssh_sudo(tgt, f"test -d /opt/sudohomelab/apps/{app_id} && echo DIR_LEFT || echo dir_gone; "
                            f"docker ps -a --format '{{{{.Names}}}}' 2>/dev/null | grep -c sudohomelab- || true")
    r.step("app directory removed", "dir_gone" in cout, cout.strip())

    if platform == "proxmox":
        _, lout = ssh_sudo(tgt, "pct list 2>/dev/null | awk 'NR>1 {print $1}' | while read i; do "
                                "pct config $i 2>/dev/null | grep -q 'tags:.*sudohomelab-app' && echo $i; done", 120)
        r.step("LXC removed", not lout.strip(), f"container(s) still present: {lout.strip()}")
    elif mode == "native" and svc:
        _, sout = ssh(tgt["ssh"], f"systemctl is-active {svc} 2>&1 || true", 60)
        r.step("service stopped", "active" not in sout or "inactive" in sout, sout.strip())

    # 10 ── the fingerprint has to match what we started from
    after = fingerprint(tgt)
    if platform == "proxmox":
        # The host cannot see inside an LXC, so this only proves the HOST is
        # clean (no leftover container, mount, or template litter). What the
        # container held went with it when the container was destroyed.
        say("fingerprint covers the Proxmox host only, not the container", dim=True)
    unexpected, expected = fp_diff(before, after)
    if expected:
        say("expected residue (shared infrastructure, left on purpose):", dim=True)
        for d in expected:
            say(f"  {d}", dim=True)
    if not r.step("no unexpected residue after purge", not unexpected, "; ".join(unexpected[:8])):
        for d in unexpected[:20]:
            say(d, dim=True)
    return r


def test_published(app_id: str, platform: str) -> Result:
    """The command a real visitor copies off the website: curl | sudo bash."""
    tgt = LAB["targets"][platform]
    r = Result(app_id, platform, "published")
    print(f"\n{'=' * 72}\n{app_id}  ·  {platform}  ·  published (curl from GitHub)\n{'=' * 72}", flush=True)
    rollback(tgt)
    cmd = f'bash -c "$(curl -fsSL {RAW}/{tgt["adapter"]})" _ --app={app_id} --yes'
    rc, out = ssh_sudo(tgt, cmd)
    r.step("curl | sudo bash install", rc == 0, out[-600:])
    r.step("health check reported up",
           bool(re.search(rf"{re.escape(load_app(app_id)['name'])} is (up|listening)", out)), out[-300:])
    ssh_sudo(tgt, f'bash -c "$(curl -fsSL {RAW}/{tgt["adapter"]})" _ --app={app_id} --uninstall --purge --yes')
    return r


# ── recording results ─────────────────────────────────────────────────────────

def record(results: list[Result]) -> None:
    """Write tested.<platform> into each manifest.

    Only a fully passing run counts. A failure writes null rather than
    "result: fail", so anything downstream asking "has this been tested?" gets
    the honest answer and an untested app can never get an install command.

    Modes are merged: testing native must not erase the compose result.
    """
    import yaml
    by_app: dict[str, list[Result]] = {}
    for r in results:
        if r.mode != "published":
            by_app.setdefault(r.app, []).append(r)

    for app_id, rs in by_app.items():
        f = APPS / app_id / "app.yaml"
        text = f.read_text(encoding="utf-8")
        current = (yaml.safe_load(text) or {}).get("tested") or {}

        for r in rs:
            if r.ok:
                prev = current.get(r.platform) or {}
                modes = set()
                if isinstance(prev, dict):
                    modes |= set(prev.get("modes") or ([prev["mode"]] if prev.get("mode") else []))
                modes.add(r.mode)
                value = (f"{{ date: {date.today().isoformat()}, "
                         f"modes: [{', '.join(sorted(modes))}], result: pass }}")
            else:
                # A failure clears only THIS mode. A broken native run must not
                # erase a compose pass that is still true.
                prev = current.get(r.platform) or {}
                left = set()
                if isinstance(prev, dict):
                    left = set(prev.get("modes") or ([prev["mode"]] if prev.get("mode") else []))
                left.discard(r.mode)
                if left:
                    value = (f"{{ date: {prev.get('date', date.today().isoformat())}, "
                             f"modes: [{', '.join(sorted(left))}], result: pass }}")
                    print(f"{C_WARN}  {app_id}: {r.mode} failed; keeping "
                          f"{r.platform}/{','.join(sorted(left))}{C_OFF}")
                else:
                    value = "null"

            line = f"  {r.platform}: {value}"
            pat = re.compile(rf"^  {r.platform}:.*$", re.M)
            if pat.search(text):
                text = pat.sub(line, text, count=1)
            else:
                text = re.sub(r"^tested:[ \t]*$", f"tested:\n{line}", text, count=1, flags=re.M)

        if any(r.ok for r in rs) and re.search(r"^status: planned$", text, re.M):
            text = re.sub(r"^status: planned$", "status: beta", text, count=1, flags=re.M)
            print(f"{C_WARN}  {app_id}: status planned -> beta{C_OFF}")

        f.write_text(text, encoding="utf-8", newline="")
        passed = ", ".join(f"{r.platform}/{r.mode}" for r in rs if r.ok) or "nothing"
        print(f"  apps/{app_id}/app.yaml: recorded {passed}")



def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--app", action="append", help="app id (repeatable)")
    ap.add_argument("--all", action="store_true", help="every app with a manifest")
    ap.add_argument("--platform", action="append", help="linux | truenas | proxmox")
    ap.add_argument("--mode", help="compose | native (default: the platform's own default)")
    ap.add_argument("--published", action="store_true", help="also test the curl|bash command from GitHub")
    ap.add_argument("--fixture", help="roll back to a fixture snapshot instead (e.g. busy-host)")
    ap.add_argument("--no-rollback", action="store_true", help="do not reset the VM first (fast iteration)")
    ap.add_argument("--keep", action="store_true", help="leave the app installed at the end")
    ap.add_argument("--no-record", action="store_true", help="do not write tested[] into manifests")
    args = ap.parse_args()

    apps = args.app or []
    if args.all:
        apps = sorted(d.name for d in APPS.iterdir() if (d / "app.yaml").is_file())
    if not apps:
        ap.error("give --app <id> or --all")

    platforms = args.platform or [p for p, t in LAB["targets"].items() if t.get("enabled", True)]
    for p in platforms:
        if p not in LAB["targets"]:
            ap.error(f"unknown platform {p}")
        if not LAB["targets"][p].get("enabled", True):
            print(f"{C_WARN}skipping {p}: {LAB['targets'][p].get('_why_disabled','disabled')}{C_OFF}")
    platforms = [p for p in platforms if LAB["targets"][p].get("enabled", True)]
    if not platforms:
        return print(f"{C_BAD}no enabled platforms{C_OFF}") or 1

    password()  # fail fast if it is missing

    # Rebuild the bundle before anything is staged. Machines with no PyYAML (a
    # bare Debian LXC) install from dist/apps.json, so a stale bundle would
    # quietly test yesterday's manifest and report a pass for it.
    rc, out = sh([sys.executable, str(ROOT / "tools" / "build-manifests.py")], 300)
    if rc != 0:
        print(out)
        return print(f"{C_BAD}manifests do not validate; not testing anything{C_OFF}") or 1
    print(f"{C_DIM}    rebuilt dist/apps.json{C_OFF}")

    results: list[Result] = []
    for app_id in apps:
        for platform in platforms:
            tgt = LAB["targets"][platform]
            mode = args.mode or tgt["default_mode"]
            if mode not in tgt["modes"]:
                print(f"{C_WARN}{app_id}: {platform} cannot do '{mode}', skipping{C_OFF}")
                continue
            try:
                results.append(run_app(app_id, platform, mode, args))
            except Exception as e:  # a broken VM must not sink the whole run
                r = Result(app_id, platform, mode)
                r.step("harness", False, str(e))
                results.append(r)
            if args.published:
                try:
                    results.append(test_published(app_id, platform))
                except Exception as e:
                    r = Result(app_id, platform, "published")
                    r.step("harness", False, str(e))
                    results.append(r)

    print(f"\n{'=' * 72}\nSUMMARY\n{'=' * 72}")
    for r in results:
        mark = f"{C_OK}PASS{C_OFF}" if r.ok else f"{C_BAD}FAIL{C_OFF}"
        bad = [s["step"] for s in r.steps if not s["ok"]]
        print(f"  [{mark}] {r.app:<14} {r.platform:<9} {r.mode:<10} {r.as_dict()['seconds']:>4}s"
              + (f"   {C_BAD}{', '.join(bad)}{C_OFF}" if bad else ""))

    REPORT.parent.mkdir(parents=True, exist_ok=True)
    REPORT.write_text(json.dumps(
        {"generated": date.today().isoformat(), "results": [r.as_dict() for r in results]},
        indent=1) + "\n", encoding="utf-8")
    print(f"\n  report: {REPORT.relative_to(ROOT)}")

    if not args.no_record and not args.keep and not args.no_rollback:
        record(results)
        # record() writes tested[] into the manifests, so the bundle built at the
        # top of this run is now a version behind -- and the bundle is what the
        # installers fetch and what the site reads. Rebuild it, or the results
        # just recorded are invisible to everything downstream.
        rc, out = sh([sys.executable, str(ROOT / "tools" / "build-manifests.py")], 300)
        if rc == 0:
            print(f"{C_DIM}    rebuilt dist/apps.json with the new tested[]{C_OFF}")
        else:
            print(f"{C_BAD}  could not rebuild dist/apps.json after recording{C_OFF}")
            print(out)
    elif not args.no_record:
        print(f"{C_WARN}  not recording tested[]: --keep/--no-rollback means the run was not clean{C_OFF}")

    failed = sum(1 for r in results if not r.ok)
    print(f"\n  {len(results) - failed} passed, {failed} failed\n")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
