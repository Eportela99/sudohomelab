#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
#  sudo homelab · Individual app installer (Ubuntu / Debian)
#  https://github.com/Eportela99/sudohomelab
#
#  Installs ONE app from the catalog, with its ports checked, its folders made
#  and its settings generated. Run it again for a menu.
#
#  Usage:
#    sudo bash -c "$(curl -fsSL <url>/linux/app.sh)" _ --app=jellyfin
#    sudo bash -c "$(curl -fsSL <url>/linux/app.sh)" _ --app=jellyfin --native
#    sudo bash -c "$(curl -fsSL <url>/linux/app.sh)" _ --app=jellyfin --uninstall [--purge]
#    sudo bash -c "$(curl -fsSL <url>/linux/app.sh)" _ --list
#
#  Docker is the default here; --native installs it as a system service instead.
#  (On Proxmox the native recipe is the default — see proxmox/app.sh.)
#
#  `curl | sudo bash` only works with --yes: there is no terminal to ask on.
# ──────────────────────────────────────────────────────────────────────────────
set -Eeuo pipefail

VERSION="0.1.0"
REPO_RAW="${REPO_RAW:-https://raw.githubusercontent.com/Eportela99/sudohomelab/main}"

APP=""
MODE=""                 # compose | native   (default compose on Linux)
ACTION="install"
PURGE=0
ASSUME_YES=0
DRY_RUN=0
UI_LOG=/var/log/sudohomelab-app.log

usage() {
  cat <<EOF
sudo homelab · app installer v$VERSION

  --app=ID            which app to install (see --list)
  --native            install as a system service instead of Docker
  --uninstall         remove it, keep its data
  --purge             with --uninstall: delete its data too
  --list              list the apps in the catalog
  --dry-run           say what would happen, change nothing
  -y, --yes           no questions (required for curl | sudo bash)
  -h, --help          this

Examples
  sudo bash app.sh --app=jellyfin
  sudo bash app.sh --app=pihole --native --yes
  sudo bash app.sh --app=immich --uninstall --purge
EOF
}

for a in "$@"; do
  case "$a" in
    --app=*)      APP=${a#*=} ;;
    --native)     MODE=native ;;
    --docker)     MODE=compose ;;
    --uninstall)  ACTION=uninstall ;;
    --purge)      PURGE=1 ;;
    --list)       ACTION=list ;;
    --dry-run)    DRY_RUN=1 ;;
    -y|--yes)     ASSUME_YES=1 ;;
    -h|--help)    usage; exit 0 ;;
    _)            ;;
    *) printf 'Unknown option: %s\n\n' "$a" >&2; usage >&2; exit 2 ;;
  esac
done

# ── Bring in core ─────────────────────────────────────────────────────────────
# Running from a clone uses the local core/; a curl'd run fetches it.
SELF_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || echo "")
if [[ -n $SELF_DIR && -f "$SELF_DIR/../core/engine.sh" ]]; then
  CORE_DIR="$SELF_DIR/../core"
  REPO_DIR=$(cd "$SELF_DIR/.." && pwd)
else
  CORE_DIR=$(mktemp -d /tmp/shl-core-XXXXXX)
  REPO_DIR=""
  for f in ui.sh engine.sh; do
    curl -fsSL "$REPO_RAW/core/$f" -o "$CORE_DIR/$f" ||
      { echo "Could not download core/$f — check this machine's internet access." >&2; exit 1; }
  done
fi
# shellcheck source=../core/engine.sh
source "$CORE_DIR/engine.sh"

SHL_TMP=$(mktemp -d /tmp/shl-app-XXXXXX)
chmod 700 "$SHL_TMP"
# A local clone can read its own manifests; otherwise the engine fetches them.
[[ -n $REPO_DIR && -d "$REPO_DIR/apps" ]] && ln -sfn "$REPO_DIR/apps" "$SHL_TMP/apps" || true
# The generated bundle, for machines with no PyYAML (a bare Debian LXC).
[[ -n $REPO_DIR && -f "$REPO_DIR/dist/apps.json" ]] && BUNDLE_FILE="$REPO_DIR/dist/apps.json" || true

# ── Actions that need no app ──────────────────────────────────────────────────
list_apps() {
  banner "sudo homelab · app catalog"
  if [[ -n $REPO_DIR && -d "$REPO_DIR/apps" ]]; then
    local d id name tag
    for d in "$REPO_DIR"/apps/*/app.yaml; do
      [[ -f $d ]] || continue
      id=$(basename "$(dirname "$d")")
      name=$(sed -n 's/^name: *//p' "$d" | head -1)
      tag=$(sed -n 's/^tagline: *//p' "$d" | head -1)
      printf '  %s%-18s%s %s\n' "$C_CYAN" "$id" "$C_RESET" "${tag:-$name}"
    done
  else
    curl -fsSL "$REPO_RAW/dist/apps.json" -o "$SHL_TMP/apps.json" 2>/dev/null ||
      die "Could not download the catalog."
    python3 -c '
import json,sys
b=json.load(open(sys.argv[1],encoding="utf-8")); apps=b.get("apps",b)
items=apps.values() if isinstance(apps,dict) else apps
for a in sorted(items, key=lambda x: x["id"]):
    print("  %-18s %s" % (a["id"], a.get("tagline","")))' "$SHL_TMP/apps.json"
  fi
  printf '\n'
  dim "Install one with: --app=<id>"
  printf '\n'
}

if [[ $ACTION == list ]]; then list_apps; exit 0; fi

# ── Everything else needs root and an app ─────────────────────────────────────
[[ -n $APP ]] || { usage >&2; die "Tell me which app: --app=jellyfin (or --list)"; }
need_root
touch "$UI_LOG" 2>/dev/null && chmod 600 "$UI_LOG" || UI_LOG=""

if (( ! ASSUME_YES )) && ! has_tty; then
  die "No terminal to ask questions on. Add --yes:
    sudo bash -c \"\$(curl -fsSL $REPO_RAW/linux/app.sh)\" _ --app=$APP --yes"
fi

detect_os
load_manifest "$APP"
load_ports
load_previous_ports

# Default recipe for Linux is Docker; honour the manifest when native is impossible.
[[ -z $MODE ]] && MODE=compose || true
if [[ $MODE == native ]] && ! native_supported; then
  warn "$APP_NAME has no native install: $(mf '.install.native.reason')"
  ui_confirm "Install it with Docker instead?" yes || die "Nothing was installed."
  MODE=compose
fi

# ── Uninstall ─────────────────────────────────────────────────────────────────
if [[ $ACTION == uninstall ]]; then
  banner "$APP_NAME" "removing"
  uninstall_app "$PURGE"
  exit 0
fi

# ── Plan ──────────────────────────────────────────────────────────────────────
banner "$APP_NAME · $(mf '.tagline')" "$OS_NAME · $([[ $MODE == native ]] && echo 'system service' || echo 'Docker') · engine $ENGINE_VERSION"

step "Plan"
ui_kv "App" "$APP_NAME ($APP_ID)"
ui_kv "Install as" "$([[ $MODE == native ]] && echo "native service ($(mf '.install.native.method'))" || echo "Docker container")"
ui_kv "Settings in" "$APP_ROOT"
ui_kv "Data in" "$DATA_ROOT"
ui_kv "Needs" "$(mf '.resources.cores' 1) cores · $(mf '.resources.ram_mb' 512) MB RAM"
report_ports

if (( DRY_RUN )); then
  printf '\n'
  info "Dry run — nothing was changed."
  exit 0
fi

ui_interactive && { ui_confirm "Install $APP_NAME?" yes || die "Nothing was installed."; }

# ── Install ───────────────────────────────────────────────────────────────────
install_deps
check_disk

# Before check_ports: a native pre-install hook may be what frees the port
# the app needs (Pi-hole and :53).
[[ $MODE == native ]] && native_pre_install || true

check_ports
load_previous_env   # before load_env: secrets the kept data was built with
load_env
prepare_folders

if [[ $MODE == native ]]; then
  native_install
else
  install_docker
  write_env_file
  render_compose
  step "Starting $APP_NAME"
  run "Downloading images" dc --progress plain pull
  run "Starting containers" dc --progress plain up -d --remove-orphans
fi

write_state
wait_healthy || true
summary
