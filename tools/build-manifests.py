#!/usr/bin/env python3
"""Build dist/apps.json from apps/*/app.yaml.

The installers fetch this bundle instead of parsing YAML, so a target machine
only needs python3 and stdlib json -- no PyYAML, no yq. A fresh Debian LXC has
neither, which is exactly where the Proxmox adapter runs.

This also validates every manifest against apps/SCHEMA.md's rules, so a broken
manifest fails here on the dev machine rather than halfway through an install
on someone's server.

    python tools/build-manifests.py            # build + validate
    python tools/build-manifests.py --check    # validate only, no write
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APPS = ROOT / "apps"
CATS = ROOT / "categories"
OUT = ROOT / "dist" / "apps.json"

ID_RE = re.compile(r"^[a-z0-9][a-z0-9-]*$")
NATIVE_METHODS = {"apt-repo", "apt", "binary", "script", "npm", "pip", "jar",
                  "dotnet", "compose-in-lxc"}
# Handlers core/engine.sh actually implements today. Anything else is accepted
# into the catalog but flagged, so we never ship an install command for a
# recipe the engine cannot run.
IMPLEMENTED = {"apt-repo", "apt", "script"}
ENV_SOURCES_RE = re.compile(
    r"^(detect_tz|host_ip|gen_secret:(hex|urlsafe):\d+|copy:[A-Z0-9_]+)$")
PRE_HOOKS = {"free_port_53", "require_static_ip"}
GPU = {"none", "optional", "required"}
STATUS = {"planned", "beta", "ready"}
PLATFORMS = {"linux", "proxmox", "truenas"}

errors: list[str] = []
warnings: list[str] = []


def err(app: str, msg: str) -> None:
    errors.append(f"{app}: {msg}")


def warn(app: str, msg: str) -> None:
    warnings.append(f"{app}: {msg}")


def load_yaml(path: Path):
    try:
        import yaml
    except ImportError:
        sys.exit("PyYAML is needed to build the bundle:  python -m pip install pyyaml")
    with path.open(encoding="utf-8") as fh:
        return yaml.safe_load(fh)


def validate(app_id: str, m: dict, known_cats: set[str]) -> None:
    for field in ("id", "name", "tagline", "description", "category"):
        if not m.get(field):
            err(app_id, f"missing required field '{field}'")

    if m.get("id") != app_id:
        err(app_id, f"id '{m.get('id')}' does not match its folder name")
    if m.get("id") and not ID_RE.match(m["id"]):
        err(app_id, "id must be lowercase letters, digits and hyphens")

    if known_cats:
        for c in [m.get("category")] + list(m.get("also_in") or []):
            if c and c not in known_cats:
                err(app_id, f"unknown category '{c}'")

    if len(m.get("tagline", "")) > 90:
        warn(app_id, "tagline is longer than 90 chars, it will be clipped on cards")

    # ── resources ─────────────────────────────────────────────────────────
    res = m.get("resources") or {}
    for k in ("cores", "ram_mb", "disk_gb"):
        if k not in res:
            warn(app_id, f"resources.{k} missing - the advisor and LXC sizing need it")

    needs = m.get("needs") or {}
    if needs.get("gpu") and needs["gpu"] not in GPU:
        err(app_id, f"needs.gpu must be one of {sorted(GPU)}")

    # ── ports ─────────────────────────────────────────────────────────────
    seen_vars: set[str] = set()
    for i, p in enumerate(m.get("ports") or []):
        if not p.get("var"):
            err(app_id, f"ports[{i}] has no var")
            continue
        if p["var"] in seen_vars:
            err(app_id, f"ports[{i}] repeats var '{p['var']}'")
        seen_vars.add(p["var"])
        if not isinstance(p.get("default"), int):
            err(app_id, f"ports[{i}] default must be a number")
        if p.get("protocol", "tcp") not in ("tcp", "udp"):
            err(app_id, f"ports[{i}] protocol must be tcp or udp")

    # ── volumes ───────────────────────────────────────────────────────────
    for i, v in enumerate(m.get("volumes") or []):
        if not v.get("dir") and not v.get("shared"):
            err(app_id, f"volumes[{i}] has no dir (only a shared volume may omit it)")
        if not v.get("path"):
            err(app_id, f"volumes[{i}] has no path (needed by the compose recipe)")

    # ── env ───────────────────────────────────────────────────────────────
    for i, e in enumerate(m.get("env") or []):
        if not e.get("key"):
            err(app_id, f"env[{i}] has no key")
            continue
        src = [k for k in ("value", "from", "prompt") if e.get(k) is not None]
        if not src:
            err(app_id, f"env[{i}] '{e['key']}' needs one of value/from/prompt")
        if e.get("from") and not ENV_SOURCES_RE.match(str(e["from"])):
            err(app_id, f"env[{i}] '{e['key']}' has unknown from: '{e['from']}'")
        if e.get("required") and e.get("secret") and not e.get("prompt"):
            warn(app_id, f"env '{e['key']}' is required+secret with no prompt")

    # ── install ───────────────────────────────────────────────────────────
    inst = m.get("install") or {}
    if not inst:
        err(app_id, "no install section")
        return

    nat = inst.get("native") or {}
    if "supported" not in nat:
        err(app_id, "install.native.supported must be set true or false")
    elif nat["supported"] is True:
        method = nat.get("method")
        if method not in NATIVE_METHODS:
            err(app_id, f"install.native.method '{method}' is not a known handler")
        elif method not in IMPLEMENTED:
            warn(app_id, f"native method '{method}' is not implemented in the engine yet")
        if not nat.get("service"):
            warn(app_id, "install.native has no service - nothing will be enabled on boot")
        if method == "apt-repo":
            for k in ("key", "list", "packages"):
                if not nat.get(k):
                    err(app_id, f"install.native.{k} is required for apt-repo")
            if nat.get("list") and "%KEY%" not in nat["list"]:
                warn(app_id, "install.native.list has no %KEY% placeholder")
        if method == "apt" and not nat.get("packages"):
            err(app_id, "install.native.packages is required for apt")
        if method == "script" and not nat.get("url"):
            err(app_id, "install.native.url is required for script")
        # A script install declares no packages, so the generic uninstall path
        # (disable the service, apt-purge `packages`) has nothing to remove and
        # the upstream installer's files, users and groups survive a purge.
        if method == "script" and not nat.get("uninstall_cmd"):
            err(app_id, "install.native.uninstall_cmd is required for script "
                        "(nothing else can undo what the upstream installer did)")
        for hook in nat.get("pre_install") or []:
            if hook not in PRE_HOOKS:
                err(app_id, f"unknown pre_install hook '{hook}'")
    else:
        if not nat.get("reason"):
            err(app_id, "install.native.supported is false but there is no reason to show the user")
        if nat.get("fallback") != "compose-in-lxc":
            warn(app_id, "native unsupported but fallback is not compose-in-lxc")

    comp = inst.get("compose") or {}
    if not comp:
        err(app_id, "install.compose is required - TrueNAS can only run containers")
    else:
        svcs = comp.get("services")
        if svcs:
            mains = [n for n, s in svcs.items() if s.get("main")]
            if len(mains) != 1:
                err(app_id, f"install.compose.services needs exactly one service with main: true (found {len(mains)})")
            for n, s in svcs.items():
                if not s.get("image"):
                    err(app_id, f"compose service '{n}' has no image")
                for dep in s.get("depends_on") or []:
                    if dep not in svcs:
                        err(app_id, f"compose service '{n}' depends on unknown '{dep}'")
        elif not comp.get("image"):
            err(app_id, "install.compose needs either image or services")

    # A volume naming a service must name one that exists.
    svc_names = set((comp.get("services") or {}).keys())

    # An env entry naming a service must name one that exists.
    for i, e in enumerate(m.get("env") or []):
        if e.get("service") and svc_names and e["service"] not in svc_names:
            err(app_id, f"env '{e.get('key')}' references unknown service '{e['service']}'")

    for v in m.get("volumes") or []:
        if v.get("service") and svc_names and v["service"] not in svc_names:
            err(app_id, f"volume references unknown service '{v['service']}'")

    # ── health ────────────────────────────────────────────────────────────
    h = m.get("health") or {}
    if not h:
        warn(app_id, "no health check - the installer cannot confirm it actually came up")
    else:
        if h.get("type") not in ("http", "tcp", "cmd", None):
            err(app_id, "health.type must be http, tcp or cmd")
        if h.get("type") in ("http", "tcp") and h.get("port_var"):
            if h["port_var"] not in seen_vars:
                err(app_id, f"health.port_var '{h['port_var']}' is not one of this app's ports")
        if h.get("type") == "cmd" and not h.get("cmd"):
            err(app_id, "health.type is cmd but no cmd given")

    # ── status ────────────────────────────────────────────────────────────
    if m.get("status") not in STATUS:
        err(app_id, f"status must be one of {sorted(STATUS)}")
    tested = m.get("tested") or {}
    for p in PLATFORMS:
        if p not in tested:
            warn(app_id, f"tested.{p} missing (use null until the harness fills it)")

    if not (APPS / app_id / "notes.md").is_file():
        warn(app_id, "no notes.md - the app page and the post-install notes will be bare")


def main() -> int:
    check_only = "--check" in sys.argv

    known_cats: set[str] = set()
    categories: dict[str, dict] = {}
    if CATS.is_dir():
        for cf in sorted(CATS.glob("*.yaml")):
            data = load_yaml(cf) or {}
            cid = data.get("id", cf.stem)
            categories[cid] = data
            known_cats.add(cid)

    apps: dict[str, dict] = {}
    for d in sorted(APPS.iterdir()):
        if not d.is_dir() or d.name.startswith("_"):
            continue
        mf = d / "app.yaml"
        if not mf.is_file():
            warn(d.name, "folder has no app.yaml - skipped")
            continue
        m = load_yaml(mf)
        if not isinstance(m, dict):
            err(d.name, "app.yaml did not parse into a mapping")
            continue
        validate(d.name, m, known_cats)
        notes = d / "notes.md"
        if notes.is_file():
            m["_notes"] = notes.read_text(encoding="utf-8")
        apps[d.name] = m

    # Cross-manifest references resolve only once every app is loaded.
    for aid, m in apps.items():
        for field in ("alternatives", "requires", "pairs_well_with"):
            for ref in m.get(field) or []:
                if ref not in apps:
                    warn(aid, f"{field} points at '{ref}', which has no manifest yet")

    for w in warnings:
        print(f"  warn  {w}")
    for e in errors:
        print(f"  ERROR {e}", file=sys.stderr)

    print(f"\n{len(apps)} app(s), {len(categories)} categor(y/ies), "
          f"{len(errors)} error(s), {len(warnings)} warning(s)")

    if errors:
        print("\nNot writing the bundle while there are errors.", file=sys.stderr)
        return 1
    if check_only:
        return 0

    OUT.parent.mkdir(parents=True, exist_ok=True)
    bundle = {
        "generated_by": "tools/build-manifests.py",
        "schema": "apps/SCHEMA.md",
        "categories": categories,
        "apps": apps,
    }
    # default=str: tested.<platform>.date comes back from YAML as a date object.
    OUT.write_text(json.dumps(bundle, indent=1, sort_keys=True, default=str) + "\n",
                   encoding="utf-8")
    print(f"wrote {OUT.relative_to(ROOT)}  ({OUT.stat().st_size:,} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
