#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
#  sudo homelab · Individual app installer (TrueNAS SCALE 24.10+)
#  https://github.com/Eportela99/sudohomelab
#
#  Installs ONE app from the catalog as a TrueNAS "Custom App", with its
#  settings in a <pool>/apps/<app> dataset. Nothing is installed on the
#  TrueNAS OS itself.
#
#  Usage (TrueNAS shell): download first, then run the file.
#    curl -fsSL <url>/truenas/app.sh -o /tmp/app.sh && sudo bash /tmp/app.sh --app=jellyfin
#    … && sudo bash /tmp/app.sh --app=jellyfin --pool=tank --yes
#    … && sudo bash /tmp/app.sh --app=jellyfin --uninstall [--purge]
#
#  NOT `sudo bash -c "$(curl …)"`: TrueNAS enables sudo's log_subcmds, and sudo
#  1.9.13 kills a command whose text is the whole script (envp mismatch, exit 137).
#
#  There is no --native here, and there cannot be: SCALE mounts its root
#  dataset read-only, so a system service cannot be installed at all. Every app
#  on TrueNAS runs as a container. That is a property of the appliance, not a
#  gap in this script.
# ──────────────────────────────────────────────────────────────────────────────
set -Eeuo pipefail

VERSION="0.1.0"
REPO_RAW="${REPO_RAW:-https://raw.githubusercontent.com/Eportela99/sudohomelab/main}"

APP=""
POOL="${POOL:-}"
ACTION="install"
PURGE=0
ASSUME_YES=0
DRY_RUN=0
MODE=compose          # the only possibility here
UI_LOG=/var/log/sudohomelab-app.log

usage() {
  cat <<EOF
sudo homelab · app installer for TrueNAS SCALE v$VERSION

  --app=ID        which app to install (see --list)
  --pool=NAME     pool for the <pool>/apps/<app> dataset (default: the Apps pool)
  --uninstall     remove the app, keep its dataset
  --purge         with --uninstall: delete the dataset too
  --list          list the apps in the catalog
  --dry-run       say what would happen, change nothing
  -y, --yes       no questions
  -h, --help      this
EOF
}

for a in "$@"; do
  case "$a" in
    --app=*)     APP=${a#*=} ;;
    --pool=*)    POOL=${a#*=} ;;
    --uninstall) ACTION=uninstall ;;
    --purge)     PURGE=1 ;;
    --list)      ACTION=list ;;
    --dry-run)   DRY_RUN=1 ;;
    -y|--yes)    ASSUME_YES=1 ;;
    --native)    echo "TrueNAS cannot do native installs: its root dataset is read-only. Apps run as containers here." >&2; exit 2 ;;
    -h|--help)   usage; exit 0 ;;
    _)           ;;
    *) printf 'Unknown option: %s\n\n' "$a" >&2; usage >&2; exit 2 ;;
  esac
done

# ── Bring in core ─────────────────────────────────────────────────────────────
SELF_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || echo "")
if [[ -n $SELF_DIR && -f "$SELF_DIR/../core/engine.sh" ]]; then
  CORE_DIR="$SELF_DIR/../core"; REPO_DIR=$(cd "$SELF_DIR/.." && pwd)
else
  CORE_DIR=$(mktemp -d /tmp/shl-core-XXXXXX); REPO_DIR=""
  for f in ui.sh engine.sh; do
    curl -fsSL "$REPO_RAW/core/$f" -o "$CORE_DIR/$f" ||
      { echo "Could not download core/$f." >&2; exit 1; }
  done
fi
# shellcheck source=../core/engine.sh
source "$CORE_DIR/engine.sh"

SHL_TMP=$(mktemp -d /tmp/shl-app-XXXXXX); chmod 700 "$SHL_TMP"
[[ -n $REPO_DIR && -d "$REPO_DIR/apps" ]] && ln -sfn "$REPO_DIR/apps" "$SHL_TMP/apps" || true
# The generated bundle, for machines with no PyYAML (a bare Debian LXC).
[[ -n $REPO_DIR && -f "$REPO_DIR/dist/apps.json" ]] && BUNDLE_FILE="$REPO_DIR/dist/apps.json" || true

# No apt here, and no shared unix group: TrueNAS manages users in its own
# database, so the engine's group handling is turned off.
MEDIA_GROUP=""

# ── TrueNAS middleware ────────────────────────────────────────────────────────
mid() { midclt call "$@"; }
pyj() { python3 -c 'import json, sys; d = json.load(sys.stdin); print(eval(sys.argv[1]))' "$1"; }

# midclt has no job flag, so a long-running call has to go through the
# middleware client, which is what the shipped TrueNAS stacks already do.
# tn_job <method> '<JSON array of args>'
tn_job() {
  local f rc=0
  f=$(mktemp "$SHL_TMP/call.XXXXXX"); chmod 600 "$f"; printf '%s' "$2" >"$f"
  python3 - "$1" "$f" <<'PY' || rc=$?
import json, sys
try:
    from truenas_api_client import Client
except ImportError:
    from middlewared.client import Client
method, path = sys.argv[1], sys.argv[2]
args = json.load(open(path))
last = [None]
def progress(j):
    p = (j or {}).get("progress") or {}
    line = f'[{p.get("percent") or 0:>3}%] {p.get("description") or ""}'.rstrip()
    if line != last[0]:
        print(line, flush=True); last[0] = line
try:
    with Client() as c:
        try:
            res = c.call(method, *args, job=True, callback=progress)
        except TypeError:
            res = c.call(method, *args, job=True)
except Exception as e:
    print(f"TrueNAS {method} failed: {e}", file=sys.stderr); sys.exit(1)
if isinstance(res, dict) and "name" in res:
    print(f"-> {res.get('name')}: {res.get('state', 'ok')}")
PY
  rm -f "$f"
  return "$rc"
}

tn_app_exists() { [[ $(mid app.query "[[\"name\",\"=\",\"$1\"]]" | pyj 'len(d)') != 0 ]]; }
tn_app_state()  { mid app.query "[[\"name\",\"=\",\"$1\"]]" | pyj 'd[0]["state"] if d else ""'; }

tn_ensure_dataset() { # tn_ensure_dataset pool/path
  local ds=$1 parent=${1%/*}
  [[ $(mid pool.dataset.query "[[\"id\",\"=\",\"$ds\"]]" | pyj 'len(d)') != 0 ]] && return 0
  [[ $parent != "$ds" && $parent == */* ]] && tn_ensure_dataset "$parent"
  mid pool.dataset.create "{\"name\": \"$ds\", \"share_type\": \"GENERIC\"}" >/dev/null
}

tn_preflight() {
  command -v midclt >/dev/null 2>&1 ||
    die "midclt is not here, so this is not TrueNAS. On Ubuntu or Debian use linux/app.sh."
  local ver; ver=$(mid system.version 2>/dev/null | tr -d '"') ||
    die "Could not talk to the TrueNAS middleware."
  ui_kv "TrueNAS" "$ver"
  [[ $(mid docker.config | pyj 'd.get("pool") or ""') ]] ||
    die "TrueNAS Apps is not set up. Open Apps → Configuration → Choose Pool, pick a pool, then run this again."
}

tn_pick_pool() {
  [[ -n $POOL ]] && return 0
  POOL=$(mid docker.config | pyj 'd.get("pool") or ""')
  [[ -n $POOL ]] || die "Could not work out which pool holds Apps. Pass --pool=NAME."
}

# ── list ──────────────────────────────────────────────────────────────────────
if [[ $ACTION == list ]]; then
  banner "sudo homelab · app catalog"
  if [[ -n $REPO_DIR && -d "$REPO_DIR/apps" ]]; then
    for d in "$REPO_DIR"/apps/*/app.yaml; do
      [[ -f $d ]] || continue
      printf '  %s%-18s%s %s\n' "$C_CYAN" "$(basename "$(dirname "$d")")" "$C_RESET" \
        "$(sed -n 's/^tagline: *//p' "$d" | head -1)"
    done
  else
    curl -fsSL "$REPO_RAW/dist/apps.json" -o "$SHL_TMP/apps.json" || die "Could not download the catalog."
    python3 -c '
import json,sys
b=json.load(open(sys.argv[1],encoding="utf-8")); apps=b.get("apps",b)
for a in sorted((apps.values() if isinstance(apps,dict) else apps), key=lambda x: x["id"]):
    print("  %-18s %s" % (a["id"], a.get("tagline","")))' "$SHL_TMP/apps.json"
  fi
  printf '\n'; exit 0
fi

# ── setup ─────────────────────────────────────────────────────────────────────
[[ -n $APP ]] || { usage >&2; die "Tell me which app: --app=jellyfin (or --list)"; }
need_root
touch "$UI_LOG" 2>/dev/null && chmod 600 "$UI_LOG" || UI_LOG=""

if (( ! ASSUME_YES )) && ! has_tty; then
  die "No terminal to ask questions on. Add --yes."
fi

tn_preflight
tn_pick_pool
# Matches the convention the shipped TrueNAS stacks already use.
SHL_ROOT="/mnt/$POOL"
SHARED_DATA="/mnt/$POOL/media"

detect_os 2>/dev/null || true    # informational only; TrueNAS is Debian-based
load_manifest "$APP"
load_ports
load_previous_ports

TN_APP_NAME="sudohomelab-$APP_ID"

# ── uninstall ─────────────────────────────────────────────────────────────────
if [[ $ACTION == uninstall ]]; then
  banner "$APP_NAME" "removing from TrueNAS"
  tn_app_exists "$TN_APP_NAME" || is_installed ||
    die "$APP_NAME does not look like it was installed by this script."

  local_safe=$(mf '.uninstall.safe'); [[ -n $local_safe ]] && warn "$local_safe" || true
  if (( PURGE )); then
    warn "$(mf '.uninstall.purge' 'This deletes the app and all of its data.')"
    warn "The dataset $POOL/apps/$APP_ID will be deleted."
  else
    info "$(mf '.uninstall.keep' 'This removes the app and keeps its data.')"
  fi
  ui_interactive && { ui_confirm "Carry on?" no || die "Nothing was removed."; }

  if tn_app_exists "$TN_APP_NAME"; then
    run "Removing TrueNAS app '$TN_APP_NAME'" tn_job app.delete \
      "[\"$TN_APP_NAME\", {\"remove_images\": false}]"
  fi
  if (( PURGE )); then
    run "Deleting dataset $POOL/apps/$APP_ID" \
      mid pool.dataset.delete "$POOL/apps/$APP_ID" '{"recursive": true}'
    ok "Removed, data deleted."
  else
    rm -f "$APP_ROOT/state.json"
    ok "Removed. Settings kept in $APP_ROOT — installing again reuses them."
  fi
  exit 0
fi

# ── plan ──────────────────────────────────────────────────────────────────────
banner "$APP_NAME · $(mf '.tagline')" "TrueNAS SCALE · Custom App · engine $ENGINE_VERSION"

step "Plan"
ui_kv "App" "$APP_NAME ($APP_ID)"
ui_kv "TrueNAS app" "$TN_APP_NAME"
ui_kv "Dataset" "$POOL/apps/$APP_ID"
ui_kv "Data in" "$DATA_ROOT"
ui_kv "Needs" "$(mf '.resources.cores' 1) cores · $(mf '.resources.ram_mb' 512) MB RAM"
report_ports

if (( DRY_RUN )); then printf '\n'; info "Dry run — nothing was changed."; exit 0; fi
ui_interactive && { ui_confirm "Install $APP_NAME?" yes || die "Nothing was installed."; }

# ── install ───────────────────────────────────────────────────────────────────
check_disk
check_ports
load_previous_env   # before load_env: secrets the kept data was built with
load_env

step "Preparing storage"
run "Dataset $POOL/apps/$APP_ID" tn_ensure_dataset "$POOL/apps/$APP_ID"
prepare_folders

render_compose

# TrueNAS takes the compose as a parsed object, so it never sees our .env file:
# every ${VAR} has to be resolved into the document before it is handed over.
step "Building the app definition"
write_env_file
python3 - "$APP_ROOT/docker-compose.yml" "$APP_ROOT/.env" >"$SHL_TMP/compose.json" <<'PY' || die "Could not turn the compose file into a TrueNAS app definition."
import json, os, re, sys
import yaml

compose_path, env_path = sys.argv[1], sys.argv[2]
env = {}
for line in open(env_path, encoding='utf-8'):
    line = line.strip()
    if line and not line.startswith('#') and '=' in line:
        k, v = line.split('=', 1)
        env[k] = v

text = open(compose_path, encoding='utf-8').read()

missing = []
def sub(m):
    key = m.group(1) or m.group(2)
    if key not in env:
        missing.append(key)
        return m.group(0)
    return env[key]

text = re.sub(r'\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)', sub, text)
if missing:
    sys.exit("compose references %s, which nothing defines" % ', '.join(sorted(set(missing))))

doc = yaml.safe_load(text)
# TrueNAS manages the project name itself.
doc.pop('name', None)
json.dump(doc, sys.stdout)
PY
chmod 600 "$SHL_TMP/compose.json"

CFG=$(cat "$SHL_TMP/compose.json")
step "Deploying to TrueNAS"
if tn_app_exists "$TN_APP_NAME"; then
  run "Updating TrueNAS app '$TN_APP_NAME'" tn_job app.update \
    "[\"$TN_APP_NAME\", {\"custom_compose_config\": $CFG}]"
else
  run "Creating TrueNAS app '$TN_APP_NAME'" tn_job app.create \
    "[{\"custom_app\": true, \"app_name\": \"$TN_APP_NAME\", \"custom_compose_config\": $CFG}]"
fi

write_state
wait_healthy || true

# TrueNAS shows DEPLOYING until its own health check passes, which can lag the
# app actually answering. Report what the middleware thinks, either way.
st=$(tn_app_state "$TN_APP_NAME")
[[ $st == RUNNING ]] && ok "TrueNAS reports '$TN_APP_NAME' RUNNING" ||
  info "TrueNAS reports '$TN_APP_NAME' ${st:-unknown} (it shows DEPLOYING until its own check passes)"

summary
printf '    %sManage:%s TrueNAS → Apps → %s · settings in %s\n\n' \
  "$C_GRAY" "$C_RESET" "$TN_APP_NAME" "$APP_ROOT"
