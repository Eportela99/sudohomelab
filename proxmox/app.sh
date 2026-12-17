#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
#  sudo homelab · Individual app installer (Proxmox VE 8 / 9)
#  https://github.com/Eportela99/sudohomelab
#
#  Run on the Proxmox host shell as root. Creates ONE unprivileged Debian LXC
#  per app and installs the app inside it as a native system service -- no
#  Docker, which is the Proxmox way of doing this and the whole reason the
#  catalog carries a native recipe for every app.
#
#    Proxmox host
#     └── LXC "<app>" (tag sudohomelab-app)
#          └── /opt/sudohomelab/apps/<app>   ← settings, bind-mounted from the host
#
#  Apps with no native install (Immich, Frigate, NPM, Dozzle, Portainer and a
#  few others) fall back to Docker inside the LXC, and the installer says so
#  before it does it.
#
#  Usage (Proxmox host shell):
#    bash -c "$(curl -fsSL <url>/proxmox/app.sh)" _ --app=jellyfin
#    bash -c "$(curl -fsSL <url>/proxmox/app.sh)" _ --app=pihole --ip=192.168.1.53/24
#    bash -c "$(curl -fsSL <url>/proxmox/app.sh)" _ --app=jellyfin --uninstall [--purge]
# ──────────────────────────────────────────────────────────────────────────────
set -Eeuo pipefail

VERSION="0.1.0"
REPO_RAW="${REPO_RAW:-https://raw.githubusercontent.com/Eportela99/sudohomelab/main}"

APP=""; ACTION="install"; PURGE=0; ASSUME_YES=0; DRY_RUN=0; MODE=""
CTID=""; CT_IP_MODE="dhcp"; CT_GW=""; CT_BRIDGE="vmbr0"; CT_STORAGE=""
CT_TAG="sudohomelab-app"
UID_SHIFT=100000        # unprivileged LXC: container uid N = host uid 100000+N
UI_LOG=/var/log/sudohomelab-app.log

usage() {
  cat <<EOF
sudo homelab · app installer for Proxmox VE v$VERSION

  --app=ID            which app to install (see --list)
  --ctid=N            container id (default: the next free one)
  --ip=A.B.C.D/NN     static address (default: DHCP; forced for apps that need it)
  --gw=A.B.C.D        gateway for a static address (default: this host's)
  --bridge=NAME       network bridge (default: vmbr0)
  --storage=NAME      storage for the container disk
  --docker            use the app's container recipe instead of the native one
  --uninstall         delete the container, keep its settings on the host
  --purge             with --uninstall: delete the settings too
  --list              list the apps in the catalog
  --dry-run           say what would happen, change nothing
  -y, --yes           no questions
  -h, --help          this
EOF
}

for a in "$@"; do
  case "$a" in
    --app=*)     APP=${a#*=} ;;
    --ctid=*)    CTID=${a#*=} ;;
    --ip=*)      CT_IP_MODE=${a#*=} ;;
    --gw=*)      CT_GW=${a#*=} ;;
    --bridge=*)  CT_BRIDGE=${a#*=} ;;
    --storage=*) CT_STORAGE=${a#*=} ;;
    --docker)    MODE=compose ;;
    --native)    MODE=native ;;
    --uninstall) ACTION=uninstall ;;
    --purge)     PURGE=1 ;;
    --list)      ACTION=list ;;
    --dry-run)   DRY_RUN=1 ;;
    -y|--yes)    ASSUME_YES=1 ;;
    -h|--help)   usage; exit 0 ;;
    _)           ;;
    *) printf 'Unknown option: %s\n\n' "$a" >&2; usage >&2; exit 2 ;;
  esac
done

# ── Bring in core (for the manifest reader and the UI only) ───────────────────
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

# ── Proxmox helpers ───────────────────────────────────────────────────────────
px_need_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Run this in the Proxmox host shell as root."
  command -v pct >/dev/null 2>&1 ||
    die "pct is not here, so this is not a Proxmox host. On Ubuntu or Debian use linux/app.sh."
}

px_ct_by_tag() {   # the container we made for this app, if any
  local id
  for id in $(pct list 2>/dev/null | awk 'NR>1 {print $1}'); do
    pct config "$id" 2>/dev/null | grep -q "^tags:.*${CT_TAG}" || continue
    [[ $(pct config "$id" | sed -n 's/^hostname: //p') == "$APP_ID" ]] && { printf '%s' "$id"; return 0; }
  done
}

px_next_ctid() { pvesh get /cluster/nextid 2>/dev/null || echo 200; }
px_ct_ip() { pct exec "$1" -- sh -c "ip -4 -o addr show dev eth0 2>/dev/null | awk '{print \$4}' | cut -d/ -f1" 2>/dev/null | head -n1; }
px_running() { [[ $(pct status "$1" 2>/dev/null | awk '{print $2}') == running ]]; }
px_storages() { pvesm status -content rootdir 2>/dev/null | awk 'NR > 1 && $3 == "active" {print $1}'; }

px_template() {
  TEMPLATE_STORE=$(pvesm status -content vztmpl 2>/dev/null | awk 'NR > 1 && $3 == "active" {print $1; exit}')
  [[ -n $TEMPLATE_STORE ]] ||
    die "No storage allows container templates (content 'vztmpl'). Enable it on 'local' in Datacenter → Storage."
  run "Refreshing the template list" pveam update
  local arch; arch=$(dpkg --print-architecture 2>/dev/null || echo amd64)
  TEMPLATE=$(pveam available --section system | awk '{print $2}' |
             grep -E "^debian-1[2-9]-standard_.*${arch}" | sort -V | tail -n1)
  [[ -n $TEMPLATE ]] || die "No Debian $arch template in 'pveam available'. Check this host's internet access and DNS."
  if pveam list "$TEMPLATE_STORE" 2>/dev/null | grep -q "$TEMPLATE"; then
    ok "Template $TEMPLATE is already here"
  else
    run "Downloading $TEMPLATE" pveam download "$TEMPLATE_STORE" "$TEMPLATE"
  fi
}

px_ip_in_use() {
  local ip=${1%%/*}
  ip -4 -o addr show 2>/dev/null | grep -q " ${ip}/" && return 0
  ping -c1 -W1 "$ip" >/dev/null 2>&1
}

px_suggest_ip() {
  local base gw n
  gw=$(ip -4 route show default | awk '{print $3; exit}')
  base=${gw%.*}
  for n in 50 51 52 53 60 61 70 80 90; do
    px_ip_in_use "$base.$n" || { printf '%s.%s/24' "$base" "$n"; return 0; }
  done
}

# Runs the Linux adapter inside the container: same engine, same manifests,
# same lifecycle. The container is just where it happens.
px_inner() {
  local args=("$@")
  if [[ -n $REPO_DIR ]]; then
    pct exec "$CTID" -- bash "/opt/shl/${ADAPTER_REL}" "${args[@]}"
  else
    pct exec "$CTID" -- bash -c \
      "bash -c \"\$(curl -fsSL $REPO_RAW/linux/app.sh)\" _ $(printf '%q ' "${args[@]}")"
  fi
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
px_need_root
touch "$UI_LOG" 2>/dev/null && chmod 600 "$UI_LOG" || UI_LOG=""
if (( ! ASSUME_YES )) && ! has_tty; then die "No terminal to ask questions on. Add --yes."; fi

load_manifest "$APP"
HOST_SETTINGS="$SHL_ROOT/apps/$APP_ID"
ADAPTER_REL="linux/app.sh"

# Native is the default here. Fall back only when the manifest says it cannot.
if [[ -z $MODE ]]; then
  if native_supported; then MODE=native; else
    MODE=compose
    warn "$APP_NAME has no native install:"
    dim "$(mf '.install.native.reason')"
    info "It will run in Docker inside the container instead."
  fi
fi

CT_EXISTS=0
[[ -z $CTID ]] && CTID=$(px_ct_by_tag || true)
if [[ -n $CTID ]] && pct config "$CTID" >/dev/null 2>&1; then CT_EXISTS=1; else
  [[ -n $CTID ]] || CTID=$(px_next_ctid)
fi

# ── uninstall ─────────────────────────────────────────────────────────────────
if [[ $ACTION == uninstall ]]; then
  banner "$APP_NAME" "removing from Proxmox"
  (( CT_EXISTS )) || die "No container for $APP_NAME on this host."
  warn "This stops and deletes container $CTID ($APP_ID)."
  safe=$(mf '.uninstall.safe'); [[ -n $safe ]] && warn "$safe" || true
  (( PURGE )) && warn "The settings in $HOST_SETTINGS will be deleted too." || \
    info "The settings in $HOST_SETTINGS are kept, so a reinstall comes back as it was."
  ui_interactive && { ui_confirm "Carry on?" no || die "Nothing was removed."; }

  px_running "$CTID" && run "Stopping container $CTID" pct stop "$CTID" || true
  run "Deleting container $CTID" pct destroy "$CTID" --purge
  if (( PURGE )); then
    run "Deleting $HOST_SETTINGS" rm -rf "$HOST_SETTINGS"
    ok "Removed, settings deleted."
  else
    ok "Removed. Settings kept in $HOST_SETTINGS."
  fi
  exit 0
fi

# ── plan ──────────────────────────────────────────────────────────────────────
CT_CORES=$(mf '.resources.cores' 2)
CT_MEMORY=$(mf '.resources.ram_mb' 1024)
CT_APP_DISK=$(mf '.resources.disk_gb' 8)
CT_OS_OVERHEAD=${CT_OS_OVERHEAD:-3}   # Debian rootfs + apt cache + headroom
CT_DISK=$(( CT_APP_DISK + CT_OS_OVERHEAD ))

# An app whose users point their devices at it cannot be on DHCP.
if [[ $(mf '.needs.static_ip' false) == true && $CT_IP_MODE == dhcp ]]; then
  suggested=$(px_suggest_ip || true)
  warn "$APP_NAME needs a fixed address: every device on the network will point at it."
  if ui_interactive; then
    CT_IP_MODE=$(ui_ask "Address for the container (CIDR)" "${suggested:-}")
  else
    CT_IP_MODE=${suggested:?Could not suggest a free address - pass --ip=A.B.C.D/NN}
    info "Using $CT_IP_MODE (nothing else answered there)."
  fi
fi
[[ $CT_IP_MODE != dhcp && -z $CT_GW ]] && CT_GW=$(ip -4 route show default | awk '{print $3; exit}') || true
[[ -z $CT_STORAGE ]] && CT_STORAGE=$(px_storages | head -1) || true
[[ -n $CT_STORAGE ]] || die "No active storage for container disks."

banner "$APP_NAME · $(mf '.tagline')" "Proxmox VE · LXC $CTID · $([[ $MODE == native ]] && echo 'native service' || echo 'Docker in LXC') · engine $ENGINE_VERSION"
step "Plan"
ui_kv "App" "$APP_NAME ($APP_ID)"
ui_kv "Container" "$CTID · $APP_ID · $([[ $CT_EXISTS == 1 ]] && echo 'exists, reused' || echo 'new, Debian unprivileged')"
ui_kv "Resources" "$CT_CORES cores · $CT_MEMORY MB RAM · ${CT_DISK} GB disk (${CT_APP_DISK} for the app + ${CT_OS_OVERHEAD} for Debian)"
ui_kv "Network" "$CT_BRIDGE · $CT_IP_MODE${CT_GW:+ via $CT_GW}"
ui_kv "Settings on host" "$HOST_SETTINGS"
ui_kv "Install as" "$([[ $MODE == native ]] && echo "native service ($(mf '.install.native.method'))" || echo 'Docker container inside the LXC')"

if (( DRY_RUN )); then printf '\n'; info "Dry run — nothing was changed."; exit 0; fi
ui_interactive && { ui_confirm "Install $APP_NAME?" yes || die "Nothing was installed."; }

# ── container ─────────────────────────────────────────────────────────────────
if (( ! CT_EXISTS )); then
  px_template
  step "Creating the container"
  mkdir -p "$HOST_SETTINGS"
  # Unprivileged LXC: container uid N is host uid 100000+N, so a root-owned
  # host directory is unwritable from inside. Hand it to the shifted root, or
  # the engine's very first mkdir in there fails with Permission denied.
  chown "$UID_SHIFT:$UID_SHIFT" "$HOST_SETTINGS" 2>/dev/null || true
  chmod 700 "$HOST_SETTINGS"
  net="name=eth0,bridge=$CT_BRIDGE,ip=$CT_IP_MODE"
  [[ $CT_IP_MODE != dhcp ]] && net+=",gw=$CT_GW"
  # nesting+keyctl so the Docker fallback works; both are harmless for a
  # native install.
  args=(
    "$CTID" "$TEMPLATE_STORE:vztmpl/$TEMPLATE"
    --hostname "$APP_ID" --tags "$CT_TAG" --description "sudo homelab · $APP_NAME · $REPO_RAW"
    --unprivileged 1 --features nesting=1,keyctl=1 --onboot 1 --timezone host
    --cores "$CT_CORES" --memory "$CT_MEMORY" --swap 512
    --rootfs "$CT_STORAGE:$CT_DISK" --net0 "$net"
    --mp0 "$HOST_SETTINGS,mp=$SHL_ROOT/apps/$APP_ID"
  )
  run "Creating container $CTID (Debian, unprivileged)" pct create "${args[@]}"
  run "Starting container $CTID" pct start "$CTID"
else
  px_running "$CTID" || run "Starting container $CTID" pct start "$CTID"
fi

step "Waiting for the container's network"
CT_IP=""
for i in $(seq 1 60); do
  CT_IP=$(px_ct_ip "$CTID" || true)
  [[ -n $CT_IP ]] && pct exec "$CTID" -- getent hosts deb.debian.org >/dev/null 2>&1 && break
  sleep 2
done
[[ -n $CT_IP ]] || die "Container $CTID has no address after two minutes. Check bridge $CT_BRIDGE."
pct exec "$CTID" -- getent hosts deb.debian.org >/dev/null 2>&1 ||
  die "Container $CTID ($CT_IP) cannot look up names. Check its gateway and this host's DNS."
ok "Container $CTID is up at $CT_IP"

# A fresh Debian template has neither curl nor python3; the inner engine needs both.
run "Installing basics in the container" pct exec "$CTID" -- bash -c \
  'export DEBIAN_FRONTEND=noninteractive; apt-get update -qq && apt-get install -y -qq --no-install-recommends curl ca-certificates python3 gnupg'

# Hand our working tree to the container when running from a clone, so a test
# exercises the code on disk rather than whatever is on GitHub.
if [[ -n $REPO_DIR ]]; then
  step "Copying the installer into the container"
  tar czf "$SHL_TMP/shl.tgz" --owner=0 --group=0 -C "$REPO_DIR" \
    $(for d in core linux apps dist categories; do [[ -d "$REPO_DIR/$d" ]] && echo "$d"; done)
  pct exec "$CTID" -- mkdir -p /opt/shl
  pct push "$CTID" "$SHL_TMP/shl.tgz" /tmp/shl.tgz
  # --no-same-owner: as root, GNU tar restores the archive's uid/gid, and an
  # archive built on a Windows workstation carries uids that exist nowhere here.
  pct exec "$CTID" -- tar xzf /tmp/shl.tgz --no-same-owner -C /opt/shl
  pct exec "$CTID" -- rm -f /tmp/shl.tgz
fi

# ── install, inside ───────────────────────────────────────────────────────────
step "Installing $APP_NAME inside container $CTID"
inner=(--app="$APP_ID" --yes)
[[ $MODE == native ]] && inner+=(--native) || inner+=(--docker)
px_inner "${inner[@]}" || die "The install inside container $CTID failed. Its output is above."

printf 'CTID=%s\nCT_IP=%s\nMODE=%s\n' "$CTID" "$CT_IP" "$MODE" >"$HOST_SETTINGS/.proxmox"

# ── summary ───────────────────────────────────────────────────────────────────
step "$APP_NAME is ready"
n=$(mf '.ports' '[]' | python3 -c 'import json,sys; d=sys.stdin.read().strip(); print(len(json.loads(d)) if d else 0)')
for ((i = 0; i < n; i++)); do
  [[ $(mf ".ports[$i].expose" true) == true ]] || continue
  [[ $(mf ".ports[$i].protocol" tcp) == tcp ]] || continue
  ui_url "$(mf ".ports[$i].label")" "http://$CT_IP:$(mf ".ports[$i].default")"
done
fl=$(mf '.first_login'); [[ -n $fl ]] && { printf '\n'; info "$fl"; } || true
printf '\n'
dim "Manage:  pct enter $CTID   ·   container $CTID, settings in $HOST_SETTINGS"
dim "Notes:   https://github.com/Eportela99/sudohomelab/blob/main/apps/$APP_ID/notes.md"
printf '\n'
