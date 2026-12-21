#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
#  sudo homelab · core/engine.sh — the per-app install engine
#
#  Everything generic about installing one app from a manifest lives here:
#  preflight, ports, disk, Docker bootstrap, native-install handlers, folders,
#  environment, compose rendering, health, state and uninstall.
#
#  Much of this is lifted from Media_Stack/linux/media-stack.sh, where it has
#  been through four stacks and three platforms. The app-specific half of that
#  script (a hardcoded compose heredoc + per-app wiring) is what manifests
#  replace.
#
#  RULE: no app-specific code in this file, ever. If a manifest cannot express
#  something, add a field to the schema — do not special-case an app here.
#
#  Sourced by linux/app.sh, proxmox/app.sh, truenas/app.sh.
# ──────────────────────────────────────────────────────────────────────────────
# shellcheck shell=bash disable=SC2034

ENGINE_VERSION="0.1.0"
REPO_RAW=${REPO_RAW:-https://raw.githubusercontent.com/Eportela99/sudohomelab/main}

# shellcheck source=./ui.sh
[[ -n ${UI_LOADED:-} ]] || { source "${CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")}/ui.sh"; UI_LOADED=1; }

# ── Paths ─────────────────────────────────────────────────────────────────────
SHL_ROOT=${SHL_ROOT:-/opt/sudohomelab}
APP_ROOT=""          # $SHL_ROOT/apps/<id>   — settings, compose file, state
DATA_ROOT=""         # where this app's volumes live
SHARED_DATA=${SHARED_DATA:-/srv/media}   # the tree shared with the Media Stack
SHL_TMP=""

# ── Manifest, as flat shell variables ─────────────────────────────────────────
# Loaded by load_manifest(). Keys become M_<UPPER>, lists become M_<UPPER>_N
# plus M_<UPPER>_0..n. Nested things come through the jq-ish helper mf().
declare -A MANIFEST=()
MANIFEST_JSON=""

cleanup() {
  [[ -n $SHL_TMP && -d $SHL_TMP ]] && rm -rf "$SHL_TMP" || true
}
trap cleanup EXIT

on_error() {
  local rc=$? line=$1
  err "Failed at line $line (exit $rc)."
  [[ -f $UI_LOG ]] && printf '    %sLast lines of the log:%s\n' "$C_GRAY" "$C_RESET" &&
    tail -n 8 "$UI_LOG" | while IFS= read -r l; do dim "$l"; done || true
  exit $rc
}
trap 'on_error $LINENO' ERR

# ══════════════════════════════════════════════════════════════════════════════
#  Manifest loading
# ══════════════════════════════════════════════════════════════════════════════

# Reads apps/<id>/app.yaml (or the generated bundle) into MANIFEST_JSON.
# Targets only need python3 + stdlib json; YAML is parsed when PyYAML exists,
# otherwise we fall back to the generated JSON bundle from the repo.
have_pyyaml() { python3 -c 'import yaml' >/dev/null 2>&1; }

load_manifest() {
  local id=$1 src="" tmp="$SHL_TMP/manifest.json" bundle=""

  if [[ -n ${MANIFEST_FILE:-} && -f ${MANIFEST_FILE:-} ]]; then
    src=$MANIFEST_FILE
  elif [[ -f "$SHL_TMP/apps/$id/app.yaml" ]] && have_pyyaml; then
    src="$SHL_TMP/apps/$id/app.yaml"
  fi

  # No usable YAML source: use a bundle we already have before reaching for the
  # network. A fresh Debian LXC has no PyYAML, which is precisely what
  # dist/apps.json is for.
  if [[ -z $src ]]; then
    for bundle in "${BUNDLE_FILE:-}" "$SHL_TMP/dist/apps.json" "$SHL_TMP/apps.json"; do
      [[ -n $bundle && -f $bundle ]] && { cp -f "$bundle" "$SHL_TMP/apps.json"; break; }
      bundle=""
    done
  fi

  if [[ -n $src ]]; then
    python3 - "$src" >"$tmp" <<'PY' || die "Could not read the manifest for this app."
import json, sys
p = sys.argv[1]
if p.endswith(('.yaml', '.yml')):
    try:
        import yaml
    except ImportError:
        sys.exit("PyYAML missing: use the generated apps.json bundle instead")
    data = yaml.safe_load(open(p, encoding='utf-8'))
else:
    data = json.load(open(p, encoding='utf-8'))
# default=str: YAML turns 2026-12-17 into a date object, which json refuses.
json.dump(data, sys.stdout, default=str)
PY
  else
    # Use the bundle we found, or fetch it.
    if [[ ! -s "$SHL_TMP/apps.json" ]]; then
      curl -fsSL "$REPO_RAW/dist/apps.json" -o "$SHL_TMP/apps.json" ||
        die "Could not download the app catalog. Check this machine's internet access."
    fi
    python3 - "$SHL_TMP/apps.json" "$id" >"$tmp" <<'PY' || die "App '$1' is not in the catalog."
import json, sys
bundle = json.load(open(sys.argv[1], encoding='utf-8'))
apps = bundle.get('apps', bundle)
app = apps.get(sys.argv[2]) if isinstance(apps, dict) else next(
    (a for a in apps if a.get('id') == sys.argv[2]), None)
if app is None:
    sys.exit(1)
json.dump(app, sys.stdout)
PY
  fi

  MANIFEST_JSON=$tmp
  [[ -s $MANIFEST_JSON ]] || die "The manifest for '$id' is empty or unreadable."

  APP_ID=$(mf '.id')
  APP_NAME=$(mf '.name')
  [[ $APP_ID == "$id" ]] || die "Manifest id '$APP_ID' does not match the folder '$id'."

  APP_ROOT="$SHL_ROOT/apps/$APP_ID"
  DATA_ROOT=${DATA_ROOT_OVERRIDE:-$APP_ROOT/data}
}

# mf '<path>' [default] → read one value out of the manifest.
# Path syntax is a tiny subset of jq: .a.b, .a[0], .a[].b (joined by newline).
mf() {
  local path=$1 def=${2:-}
  python3 - "$MANIFEST_JSON" "$path" "$def" <<'PY'
import json, sys, re
data = json.load(open(sys.argv[1], encoding='utf-8'))
path, default = sys.argv[2], sys.argv[3]

def walk(node, parts):
    if not parts:
        return [node]
    head, rest = parts[0], parts[1:]
    if head == '[]':
        if not isinstance(node, list):
            return []
        out = []
        for item in node:
            out.extend(walk(item, rest))
        return out
    m = re.fullmatch(r'\[(\d+)\]', head)
    if m:
        i = int(m.group(1))
        if not isinstance(node, list) or i >= len(node):
            return []
        return walk(node[i], rest)
    if not isinstance(node, dict) or head not in node:
        return []
    return walk(node[head], rest)

parts = [p for p in re.split(r'\.(?![^\[]*\])', path.lstrip('.')) if p != '']
flat = []
for p in parts:
    for piece in re.findall(r'[^\[\]]+|\[\d*\]', p):
        flat.append('[]' if piece == '[]' else piece)

res = [r for r in walk(data, flat) if r is not None]
if not res:
    print(default, end='')
else:
    for r in res:
        if isinstance(r, bool):
            print('true' if r else 'false')
        elif isinstance(r, (dict, list)):
            print(json.dumps(r))
        else:
            print(r)
PY
}

mf_has() { [[ -n $(mf "$1") ]]; }
mf_true() { [[ $(mf "$1" false) == true ]]; }

# ══════════════════════════════════════════════════════════════════════════════
#  Preflight
# ══════════════════════════════════════════════════════════════════════════════

need_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] ||
    die "Run this with sudo: sudo bash -c \"\$(curl -fsSL $REPO_RAW/linux/app.sh)\" _ --app=$APP_ID"
}

detect_os() {
  [[ -r /etc/os-release ]] || die "Cannot read /etc/os-release — unsupported system."
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_ID=$ID
  OS_LIKE=${ID_LIKE:-}
  OS_NAME=$PRETTY_NAME
  OS_CODENAME=${VERSION_CODENAME:-}
  case "$OS_ID $OS_LIKE" in
    *debian*|*ubuntu*) PKG=apt ;;
    *) die "This installer supports Debian and Ubuntu based systems. Found: $OS_NAME" ;;
  esac
  # Debian codename for vendor repos that only publish Debian suites.
  DEB_CODENAME=$OS_CODENAME
  case "$OS_ID" in
    ubuntu)
      case "$OS_CODENAME" in
        noble|oracular|plucky|questing|resolute) DEB_CODENAME=bookworm ;;
        *) DEB_CODENAME=bookworm ;;
      esac ;;
  esac
}

# TrueNAS SCALE mounts its root dataset read-only on purpose, so anything that
# writes to the system - apt above all - has to check first rather than fail
# half way through an install.
root_is_writable() {
  [[ -w / ]] || return 1
  mount | awk '$3 == "/" {print $6}' | grep -q '(ro[,)]' && return 1 || return 0
}

apt_update() {
  [[ -n ${APT_UPDATED:-} ]] && return 0 || true
  run "Refreshing the package list" env DEBIAN_FRONTEND=noninteractive apt-get update -qq
  APT_UPDATED=1
}

install_deps() {
  local -a missing=()
  local p
  for p in curl ca-certificates jq python3; do
    command -v "$p" >/dev/null 2>&1 || missing+=("$p")
  done
  # jq is convenient but not required; drop it if the distro lacks it.
  (( ${#missing[@]} )) || return 0
  apt_update
  run "Installing basics (${missing[*]})" \
    env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${missing[@]}" || true
}

detect_tz() {
  local tz
  tz=$(timedatectl show -p Timezone --value 2>/dev/null) ||
    tz=$(cat /etc/timezone 2>/dev/null) ||
    tz=$(readlink -f /etc/localtime 2>/dev/null | sed 's|.*/zoneinfo/||')
  printf '%s' "${tz:-UTC}"
}

host_ip() {
  local ip
  ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -1)
  [[ -z $ip ]] && ip=$(hostname -I 2>/dev/null | awk '{print $1}') || true
  printf '%s' "${ip:-127.0.0.1}"
}

gen_secret() {
  # gen_secret [hex|urlsafe] [bytes]
  local kind=${1:-hex} n=${2:-16}
  python3 -c "import secrets; print(secrets.token_${kind}($n))"
}

# sfile name value → path to a 0600 file holding value (keeps secrets off argv)
sfile() {
  local f="$SHL_TMP/$1"
  printf '%s' "$2" >"$f"
  chmod 600 "$f"
  printf '%s' "$f"
}

# ══════════════════════════════════════════════════════════════════════════════
#  Ports
# ══════════════════════════════════════════════════════════════════════════════
# Each manifest port becomes a shell variable named by its `var`, so the rest of
# the engine (and the compose renderer) can read ${!var}.

declare -a PORT_VARS=() PORT_PROTO=() PORT_LABEL=() PORT_FIXED=()

load_ports() {
  PORT_VARS=(); PORT_PROTO=(); PORT_LABEL=(); PORT_FIXED=()
  local n i var def proto label remap
  n=$(mf '.ports' '[]' | python3 -c 'import json,sys; d=sys.stdin.read().strip(); print(len(json.loads(d)) if d else 0)')
  for ((i = 0; i < n; i++)); do
    var=$(mf ".ports[$i].var")
    def=$(mf ".ports[$i].default")
    proto=$(mf ".ports[$i].protocol" tcp)
    label=$(mf ".ports[$i].label" "$var")
    remap=$(mf ".ports[$i].remappable" true)
    [[ -n $var ]] || continue
    # An env override wins, then the manifest default.
    printf -v "$var" '%s' "${!var:-$def}"
    PORT_VARS+=("$var"); PORT_PROTO+=("$proto"); PORT_LABEL+=("$label")
    PORT_FIXED+=("$([[ $remap == false ]] && echo 1 || echo 0)")
  done
}

# port_owner PORT [udp] → name of the process holding it, empty if free
port_owner() {
  local p=$1 proto=${2:-tcp} line
  if [[ $proto == udp ]]; then
    line=$(ss -Hlunp "sport = :$p" 2>/dev/null | head -n1)
  else
    line=$(ss -Hltnp "sport = :$p" 2>/dev/null | head -n1)
  fi
  [[ -z $line ]] && return 0 || true
  sed -n 's/.*users:(("\([^"]*\)".*/\1/p' <<<"$line" | head -n1
}

# port_taken PORT [udp] → 0 if something else holds it, or we already assigned it
port_taken() {
  local p=$1 proto=${2:-tcp} i
  [[ -n $(port_owner "$p" "$proto") ]] && return 0 || true
  for ((i = 0; i < ${#PORT_VARS[@]}; i++)); do
    [[ ${PORT_PROTO[i]} == "$proto" ]] || continue
    [[ ${!PORT_VARS[i]} == "$p" ]] && [[ ${PORT_VARS[i]} != "$CURRENT_PORT_VAR" ]] && return 0 || true
  done
  return 1
}

next_free_port() {
  local start=$1 proto=${2:-tcp} p
  for ((p = start + 1; p < start + 200; p++)); do
    (( p > 65535 )) && break
    port_taken "$p" "$proto" || { printf '%s' "$p"; return 0; }
  done
  return 1
}

# An app that is already installed owns the ports it was given. Without this a
# reinstall sees its own running container on 8096 and politely moves to 8097.
declare -A OWN_PORTS=()

load_previous_ports() {
  OWN_PORTS=()
  [[ -f "$APP_ROOT/state.json" ]] || return 0
  local line k v
  while IFS='=' read -r k v; do
    [[ -n $k ]] || continue
    OWN_PORTS[$k]=$v
    # Re-adopt the port we used last time so the install is idempotent.
    printf -v "$k" '%s' "$v"
  done < <(python3 -c '
import json,sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(0)
for k, v in (d.get("ports") or {}).items():
    print("%s=%s" % (k, v))' "$APP_ROOT/state.json")
  (( ${#OWN_PORTS[@]} )) && info "Reusing the ports from the previous install."
  return 0
}

check_ports() {
  local i var proto label owner alt
  for ((i = 0; i < ${#PORT_VARS[@]}; i++)); do
    var=${PORT_VARS[i]}; proto=${PORT_PROTO[i]}; label=${PORT_LABEL[i]}
    CURRENT_PORT_VAR=$var
    # Our own install from last time is not a conflict.
    if [[ -n ${OWN_PORTS[$var]:-} && ${OWN_PORTS[$var]} == "${!var}" ]]; then
      continue
    fi
    owner=$(port_owner "${!var}" "$proto")
    [[ -z $owner ]] && ! port_taken "${!var}" "$proto" && continue || true

    if (( PORT_FIXED[i] )); then
      # The app genuinely cannot move. Say so plainly instead of shifting it.
      die "Port ${!var}/$proto ($label) is held by '${owner:-another app in this install}', and $APP_NAME cannot use a different port for it. Stop that service and run this again."
    fi

    alt=$(next_free_port "${!var}" "$proto") ||
      die "Could not find a free port near ${!var} for $label."
    warn "Port ${!var} ($label) is used by '${owner:-something else}' — using $alt instead."
    printf -v "$var" '%s' "$alt"
  done
  CURRENT_PORT_VAR=""
}

report_ports() {
  local i var proto label owner
  for ((i = 0; i < ${#PORT_VARS[@]}; i++)); do
    var=${PORT_VARS[i]}; proto=${PORT_PROTO[i]}; label=${PORT_LABEL[i]}
    owner=$(port_owner "${!var}" "$proto")
    if [[ -n $owner ]]; then
      if (( PORT_FIXED[i] )); then
        warn "$label wants ${!var}/$proto, held by '$owner' — cannot be moved, install would stop"
      else
        warn "$label wants ${!var}/$proto, held by '$owner' — would move to $(next_free_port "${!var}" "$proto")"
      fi
    else
      ui_kv "$label" "${!var}/$proto"
    fi
  done
}

# ══════════════════════════════════════════════════════════════════════════════
#  Disk
# ══════════════════════════════════════════════════════════════════════════════

free_gb() { df -Pk "$1" 2>/dev/null | awk 'NR==2 {printf "%.1f", $4/1048576}'; }
lt() { awk -v a="$1" -v b="$2" 'BEGIN {exit !(a < b)}'; }

# resources.disk_gb is how much room the app needs IN TOTAL, which is the right
# figure for a first install and the wrong one for a reinstall: by then the
# app's own images and data already occupy most of it, so asking for the whole
# figure again is asking for the space twice.
#
# Immich hit this on every second install. disk_gb is 20, the adapter sizes its
# LXC at 20 + 3 GB overhead, the first install fills a chunk of that, and the
# reinstall then found less than 20 GB free -> warn -> ui_confirm "Carry on
# anyway?" with default `no` -> and under --yes a default of `no` is a die. So
# a reinstall of any sizable app failed, on every platform, with a disk error
# on a disk that was fine.
REINSTALL_HEADROOM_GB=${REINSTALL_HEADROOM_GB:-2}

check_disk() {
  local need target=$SHL_ROOT free
  need=$(mf '.resources.disk_gb' 5)
  mkdir -p "$target"
  free=$(free_gb "$target")
  [[ -z $free ]] && return 0 || true
  # A reinstall needs headroom to pull into, not the app's whole footprint.
  # Still a real check: a genuinely full disk stops here the same way.
  if is_installed; then
    need=$REINSTALL_HEADROOM_GB
    if lt "$free" "$need"; then
      warn "Only ${free} GB free on $target - too little to reinstall $APP_NAME safely."
      ui_confirm "Carry on anyway?" no || die "Not enough disk space. Free some up and run this again."
    else
      ui_kv "Disk" "${free} GB free (reinstall - what $APP_NAME already uses is not needed twice)"
    fi
    return 0
  fi
  if lt "$free" "$need"; then
    warn "$APP_NAME wants about ${need} GB and $target has ${free} GB free."
    ui_confirm "Carry on anyway?" no || die "Not enough disk space. Free some up and run this again."
  else
    ui_kv "Disk" "${free} GB free, needs about ${need} GB"
  fi
}

# ══════════════════════════════════════════════════════════════════════════════
#  Docker (compose recipe)
# ══════════════════════════════════════════════════════════════════════════════

docker_ready() { command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; }

install_docker() {
  docker_ready && { ui_kv "Docker" "already installed"; return 0; }
  step "Installing Docker"
  apt_update
  run "Installing prerequisites" env DEBIAN_FRONTEND=noninteractive \
    apt-get install -y -qq --no-install-recommends ca-certificates curl gnupg
  install -m 0755 -d /etc/apt/keyrings
  if run "Adding Docker's official repository" bash -c "
      curl -fsSL https://download.docker.com/linux/${OS_ID}/gpg -o /etc/apt/keyrings/docker.asc &&
      chmod a+r /etc/apt/keyrings/docker.asc &&
      echo 'deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${OS_ID} ${OS_CODENAME} stable' > /etc/apt/sources.list.d/docker.list"; then
    APT_UPDATED=""
    apt_update
    run "Installing Docker Engine" env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
      docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin ||
      docker_distro
  else
    docker_distro
  fi
  run "Starting Docker" systemctl enable --now docker
  docker_ready || die "Docker installed but 'docker compose' is not working."
}

docker_distro() {
  warn "Docker's own repository did not work — using the distribution's packages."
  APT_UPDATED=""
  apt_update
  run "Installing docker.io" env DEBIAN_FRONTEND=noninteractive \
    apt-get install -y -qq docker.io docker-compose-v2
}

dc() { docker compose --project-directory "$APP_ROOT" -f "$APP_ROOT/docker-compose.yml" "$@"; }

# ══════════════════════════════════════════════════════════════════════════════
#  Folders and environment
# ══════════════════════════════════════════════════════════════════════════════

# Apps that share the media tree need a common group, or a native install ends
# up with a service user that cannot read the library. The Media Stack makes one
# too; this creates it when a solo install is the first thing on the machine.
MEDIA_GROUP=${MEDIA_GROUP:-media}

ensure_media_group() {
  # Empty on TrueNAS: users and groups live in the appliance's own database.
  [[ -n $MEDIA_GROUP ]] || return 0
  if ! getent group "$MEDIA_GROUP" >/dev/null 2>&1; then
    run "Creating the shared '$MEDIA_GROUP' group" groupadd -f "$MEDIA_GROUP"
  fi
  if [[ -d $SHARED_DATA ]]; then
    chgrp -R "$MEDIA_GROUP" "$SHARED_DATA" 2>/dev/null || true
    chmod -R g+rwX "$SHARED_DATA" 2>/dev/null || true
    find "$SHARED_DATA" -type d -exec chmod g+s {} + 2>/dev/null || true
  fi
}

prepare_folders() {
  local n i dir shared path has_shared=0
  mkdir -p "$APP_ROOT"
  chmod 755 "$SHL_ROOT" "$SHL_ROOT/apps" 2>/dev/null || true
  n=$(mf '.volumes' '[]' | python3 -c 'import json,sys; d=sys.stdin.read().strip(); print(len(json.loads(d)) if d else 0)')
  for ((i = 0; i < n; i++)); do
    dir=$(mf ".volumes[$i].dir")
    shared=$(mf ".volumes[$i].shared" false)
    if [[ $shared == true ]]; then
      has_shared=1
      # No dir (or ".") means the shared tree itself, not a subfolder of it.
      [[ -z $dir || $dir == . ]] && path="$SHARED_DATA" || path="$SHARED_DATA/$dir"
    else
      [[ -n $dir ]] || continue
      path="$DATA_ROOT/$dir"
    fi
    mkdir -p "$path"
  done
  (( has_shared )) && ensure_media_group || true
  ok "Folders ready under $APP_ROOT"
}

# Resolves every env entry into the ENV_KEYS/ENV_VALS arrays.
declare -a ENV_KEYS=() ENV_VALS=() ENV_SECRET=()

# ── Secrets must survive a reinstall ─────────────────────────────────────────
# Same reason ports must: the app's KEPT DATA was initialised with them.
# Postgres bakes POSTGRES_PASSWORD into its cluster on first boot and ignores
# the variable for ever after, so handing immich-server a freshly generated
# password on a reinstall means it can never authenticate again. The app comes
# back with nothing listening, and because wait_healthy is non-fatal
# (`wait_healthy || true`) the install still exits 0 - a silent, total failure.
# That is exactly what "before: [2283] - after: none" was.
#
# This bites every app with a generated secret and persistent state: Immich
# today, Nextcloud, Paperless and Authentik the moment they land.
PREV_ENV_FILE=""

load_previous_env() {
  PREV_ENV_FILE=""
  [[ -f "$APP_ROOT/.env" ]] && PREV_ENV_FILE="$APP_ROOT/.env" || true
}

prev_env_value() {
  [[ -n $PREV_ENV_FILE ]] || return 1
  local line
  line=$(grep -m1 "^$1=" "$PREV_ENV_FILE" 2>/dev/null) || return 1
  [[ -n $line ]] || return 1
  printf '%s' "${line#*=}"
}

load_env() {
  ENV_KEYS=(); ENV_VALS=(); ENV_SECRET=(); REUSED_SECRETS=()
  local n i key val from prompt secret required kind bytes src
  n=$(mf '.env' '[]' | python3 -c 'import json,sys; d=sys.stdin.read().strip(); print(len(json.loads(d)) if d else 0)')
  for ((i = 0; i < n; i++)); do
    key=$(mf ".env[$i].key"); [[ -n $key ]] || continue
    val=$(mf ".env[$i].value")
    from=$(mf ".env[$i].from")
    prompt=$(mf ".env[$i].prompt")
    secret=$(mf ".env[$i].secret" false)
    required=$(mf ".env[$i].required" false)

    # An environment override always wins, so --yes runs can be fully scripted.
    if [[ -n ${!key:-} ]]; then
      val=${!key}
    # Then anything we cannot re-derive and the app's data depends on: a
    # generated secret or any key the manifest marks secret. Re-detected
    # values (detect_tz, host_ip) deliberately fall through and are detected
    # again, because the machine may genuinely have moved.
    elif [[ $from == gen_secret:* || $secret == true ]] && val=$(prev_env_value "$key") &&
         [[ -n $val ]]; then
      REUSED_SECRETS+=("$key")
    elif [[ -n $from ]]; then
      case "$from" in
        detect_tz) val=$(detect_tz) ;;
        host_ip)   val=$(host_ip) ;;
        gen_secret:*)
          kind=$(cut -d: -f2 <<<"$from"); bytes=$(cut -d: -f3 <<<"$from")
          val=$(gen_secret "${kind:-hex}" "${bytes:-16}") ;;
        copy:*)
          # Same value under a second name. The source must be declared first.
          src=${from#copy:}
          val=$(env_value "$src")
          [[ -n $val ]] || die "Manifest asks $key to copy $src, but $src has no value yet (declare it earlier in env)." ;;
        *) die "Manifest uses an unknown env source '$from' for $key." ;;
      esac
    elif [[ -n $prompt ]]; then
      if [[ $secret == true ]]; then
        val=$(ui_ask_secret "$prompt")
        [[ -z $val ]] && val=$(gen_secret urlsafe 18) &&
          info "No $key given — generated one. It is in the summary at the end." || true
      else
        val=$(ui_ask "$prompt" "$val")
      fi
    fi

    if [[ $required == true && -z $val ]]; then
      die "$key is required by $APP_NAME and was not provided. Pass it as an environment variable."
    fi
    ENV_KEYS+=("$key"); ENV_VALS+=("$val")
    ENV_SECRET+=("$([[ $secret == true ]] && echo 1 || echo 0)")
  done
  (( ${#REUSED_SECRETS[@]} )) &&
    ui_kv "Secrets" "reusing ${#REUSED_SECRETS[@]} from the last install (${REUSED_SECRETS[*]})" || true
}

write_env_file() {
  local f="$APP_ROOT/.env" i
  : >"$f"
  chmod 600 "$f"
  for ((i = 0; i < ${#ENV_KEYS[@]}; i++)); do
    printf '%s=%s\n' "${ENV_KEYS[i]}" "${ENV_VALS[i]}" >>"$f"
  done
  for ((i = 0; i < ${#PORT_VARS[@]}; i++)); do
    printf '%s=%s\n' "${PORT_VARS[i]}" "${!PORT_VARS[i]}" >>"$f"
  done
  printf 'DATA_ROOT=%s\nSHARED_DATA=%s\n' "$DATA_ROOT" "$SHARED_DATA" >>"$f"
}

env_value() {
  local want=$1 i
  for ((i = 0; i < ${#ENV_KEYS[@]}; i++)); do
    [[ ${ENV_KEYS[i]} == "$want" ]] && { printf '%s' "${ENV_VALS[i]}"; return 0; } || true
  done
}

# Every string a manifest hands to the shell -- pre_files content,
# post_install_cmd, uninstall_cmd -- goes through this one pass, so a
# placeholder can never work in one hook and be ignored in another.
#
# Ports need their own loop: check_ports resolves them into PORT_VARS, not into
# ENV_KEYS, and missing that is exactly how a literal %PIHOLE_WEB_PORT% reached
# pihole-FTL, which quietly kept its default port.
expand_placeholders() {
  local s=$1 k
  s=${s//%MEDIA_GROUP%/${MEDIA_GROUP:-media}}
  for k in "${ENV_KEYS[@]:-}"; do
    [[ -n $k ]] || continue
    s=${s//%$k%/$(env_value "$k")}
  done
  for k in "${PORT_VARS[@]:-}"; do
    [[ -n $k ]] || continue
    s=${s//%$k%/${!k}}
  done
  printf '%s' "$s"
}

# ══════════════════════════════════════════════════════════════════════════════
#  Compose rendering
# ══════════════════════════════════════════════════════════════════════════════

render_compose() {
  local out="$APP_ROOT/docker-compose.yml"
  python3 - "$MANIFEST_JSON" "$APP_ROOT" "$DATA_ROOT" "$SHARED_DATA" >"$out" <<'PY' || die "Could not build the compose file from the manifest."
import json, sys

mani, app_root, data_root, shared = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
m = json.load(open(mani, encoding='utf-8'))
comp = (m.get('install') or {}).get('compose') or {}
app_id = m['id']

# Single-image shorthand expands into one service named after the app.
services = comp.get('services')
if not services:
    image = comp.get('image')
    if not image:
        sys.exit("manifest has no install.compose.image or .services")
    services = {app_id: {'image': image, 'main': True}}

# Which service publishes ports / gets health-checked.
main = next((n for n, s in services.items() if s.get('main')), list(services)[0])

ports = m.get('ports') or []
volumes = m.get('volumes') or []
envs = m.get('env') or []

def vol_lines(svc_name):
    out = []
    for v in volumes:
        if v.get('service') and v['service'] != svc_name:
            continue
        if not v.get('service') and svc_name != main:
            continue
        if v.get('shared'):
            d = v.get('dir') or '.'
            src = shared if d == '.' else '%s/%s' % (shared, d)
        else:
            src = '${DATA_ROOT}/%s' % v['dir']
        out.append('      - %s:%s' % (src, v['path']))
    return out

lines = ['# Generated from apps/%s/app.yaml by core/engine.sh - do not edit by hand.' % app_id,
         '# Re-running the installer regenerates this file.',
         'name: sudohomelab-%s' % app_id,
         'services:']

for name, spec in services.items():
    lines.append('  %s:' % name)
    lines.append('    image: %s' % spec['image'])
    # Global docker name, so it must carry the app id: two apps both having
    # a service called "redis" would otherwise fight over one name.
    cname = name if name.startswith(app_id) else '%s-%s' % (app_id, name)
    lines.append('    container_name: sudohomelab-%s' % cname)
    lines.append('    restart: unless-stopped')
    if spec.get('depends_on'):
        lines.append('    depends_on:')
        for d in spec['depends_on']:
            lines.append('      - %s' % d)
    if name == main and ports:
        pub = [p for p in ports if p.get('expose', True)]
        if pub:
            lines.append('    ports:')
            for p in pub:
                proto = p.get('protocol', 'tcp')
                suffix = '/udp' if proto == 'udp' else ''
                lines.append('      - "${%s}:%s%s"' % (p['var'], p['default'], suffix))
    # env with no `service` goes to every service (so TZ lands everywhere and
    # single-service apps stay simple); `service: x` pins it to that one.
    mine = [e for e in envs if e.get('service') in (None, name)]
    if mine:
        lines.append('    environment:')
        for e in mine:
            lines.append('      %s: ${%s}' % (e['key'], e['key']))
    vl = vol_lines(name)
    if vl:
        lines.append('    volumes:')
        lines.extend(vl)
    devices = ((m.get('needs') or {}).get('devices')) or []
    if name == main and devices:
        want = [d for d in devices if d.get('when') != 'gpu' or __import__('os').environ.get('SHL_GPU') == '1']
        if want:
            lines.append('    devices:')
            for d in want:
                lines.append('      - %s:%s' % (d['path'], d['path']))

lines.append('')
print('\n'.join(lines))
PY
  [[ -s $out ]] || die "The compose file came out empty — the manifest is probably malformed."
  ok "Wrote $out"
}

# ══════════════════════════════════════════════════════════════════════════════
#  Native install handlers
# ══════════════════════════════════════════════════════════════════════════════
# One handler per `install.native.method`. Each is written once, here, and takes
# only what the manifest gives it. Adding a method means adding a case here and
# a row in apps/SCHEMA.md — never an app-specific branch.

native_supported() { [[ $(mf '.install.native.supported' false) == true ]]; }

native_install() {
  local method key list pkgs service url args
  method=$(mf '.install.native.method')
  [[ -n $method ]] || die "This app has no native install method in its manifest."

  step "Installing $APP_NAME ($method)"

  case "$method" in
    apt-repo) native_apt_repo ;;
    apt)      native_apt ;;
    script)   native_script ;;
    binary|npm|pip|jar|dotnet)
      die "The '$method' native handler is not built yet. Install $APP_NAME with Docker for now (drop --native)." ;;
    *) die "Unknown native method '$method' in the manifest." ;;
  esac

  native_data_dirs
  native_post_install
  native_enable_service
}

# Runs BEFORE check_ports: a hook's job is to make the install possible, and
# freeing port 53 for a DNS server is exactly that. Calling it afterwards
# meant check_ports saw systemd-resolved holding :53 and refused outright.
native_pre_install() {
  local hooks hook
  hooks=$(mf '.install.native.pre_install[]')
  [[ -z $hooks ]] && return 0 || true
  while IFS= read -r hook; do
    [[ -n $hook ]] || continue
    case "$hook" in
      free_port_53)      hook_free_port_53 ;;
      require_static_ip) hook_require_static_ip ;;
      *) die "Manifest asks for an unknown pre-install hook '$hook'." ;;
    esac
  done <<<"$hooks"
}

# systemd-resolved holds :53 on stock Debian/Ubuntu. Disable only the stub
# listener so the host itself keeps resolving names.
hook_free_port_53() {
  local owner svc
  svc=$(mf '.install.native.service')
  owner=$(port_owner 53 udp)
  [[ -z $owner ]] && { ok "Port 53 is free"; return 0; } || true

  # A reinstall finds our OWN service on :53. That is not a conflict, and
  # treating it as one meant an app could be installed once and never again.
  if [[ -n $svc && $owner == "${svc%%.service}"* ]] || [[ $owner == *"$APP_ID"* ]]; then
    ok "Port 53 is already held by $APP_NAME itself"
    return 0
  fi
  if [[ $owner == systemd-resolve* ]]; then
    info "systemd-resolved holds port 53 — turning off just its DNS stub listener."
    mkdir -p /etc/systemd/resolved.conf.d
    cat >/etc/systemd/resolved.conf.d/sudohomelab-dns.conf <<'EOF'
# sudo homelab: free port 53 for a local DNS server, keep the host resolving.
[Resolve]
DNSStubListener=no
EOF
    [[ -L /etc/resolv.conf ]] && ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf || true
    run "Restarting systemd-resolved" systemctl restart systemd-resolved
    sleep 1
    [[ -n $(port_owner 53 udp) ]] &&
      die "Port 53 is still held after freeing the stub listener. Check what is listening with: ss -lunp 'sport = :53'" || true
    ok "Port 53 freed, host DNS still working"
  else
    die "Port 53 is held by '$owner'. Stop it and run this again — a DNS server cannot use another port."
  fi
}

# The undo for free_port_53. Our shipped DNS stack promises the uninstall
# "gives port 53 back to your system"; the engine has to keep that promise too.
unhook_free_port_53() {
  [[ -f /etc/systemd/resolved.conf.d/sudohomelab-dns.conf ]] || return 0
  rm -f /etc/systemd/resolved.conf.d/sudohomelab-dns.conf
  rmdir /etc/systemd/resolved.conf.d 2>/dev/null || true
  run "Giving port 53 back to systemd-resolved" systemctl restart systemd-resolved || true
}

# Hooks whose effects must be reversed on uninstall. A hook with no entry here
# is assumed to change nothing that outlives the app.
run_undo_hooks() {
  local hooks hook
  hooks=$(mf '.install.native.pre_install[]')
  [[ -n $hooks ]] || return 0
  while IFS= read -r hook; do
    case "$hook" in
      free_port_53) unhook_free_port_53 ;;
      *) : ;;   # require_static_ip only asked a question
    esac
  done <<<"$hooks"
}

hook_require_static_ip() {
  local ip; ip=$(host_ip)
  warn "$APP_NAME needs a fixed address. This machine is currently $ip."
  dim "If DHCP changes it, every device pointing here loses name lookups."
  ui_interactive && { ui_confirm "Is $ip reserved or static?" no ||
    die "Set a static IP or a DHCP reservation for $ip first, then run this again."; }
}

# repo_has_suite "<deb line>" <suite> -> 0 when that suite actually exists
# The suite field of a one-line deb entry, exactly as the manifest wrote it:
#   deb [signed-by=...] <url> <suite> <components...>
# Needed because the suite is NOT always this machine's codename. Plex ships a
# single suite called "public", and a flat repository uses "./".
repo_suite_of() {
  local line=$1
  line=${line#deb }
  line=$(sed -E 's/^\s*\[[^]]*\]\s*//' <<<"$line")   # drop the [signed-by=...] options
  awk '{print $2}' <<<"$line"
}

repo_has_suite() {
  local line=$1 suite=$2 url path code
  url=$(grep -oE 'https?://[^ ]+' <<<"$line" | head -1 || true)
  [[ -n $url ]] || return 0
  url=${url%/}
  # A flat repository keeps its Release at the root - there is no dists/ tree.
  if [[ $suite == "./" || $suite == "." ]]; then
    path="$url/Release"
  else
    path="$url/dists/$suite/Release"
  fi
  for f in "$path" "${path%Release}InRelease"; do   # some repos sign in place and ship only InRelease
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$f" 2>/dev/null || echo 000)
    [[ $code == 200 ]] && return 0
  done
  return 1
}

native_apt_repo() {
  local key list pkgs keyring="/etc/apt/keyrings/${APP_ID}.gpg"
  key=$(mf '.install.native.key')
  list=$(mf '.install.native.list')
  pkgs=$(mf '.install.native.packages[]' | tr '\n' ' ')
  [[ -n $key && -n $list && -n $pkgs ]] ||
    die "Manifest is missing key, list or packages for the apt-repo method."

  install -m 0755 -d /etc/apt/keyrings
  run "Adding the $APP_NAME signing key" bash -c \
    "curl -fsSL '$key' | gpg --dearmor --yes -o '$keyring' && chmod a+r '$keyring'"

  # %KEY%, %DISTRO% and %CODENAME% keep one manifest working across releases.
  local suite fallback declared
  fallback=$(mf '.install.native.fallback_codename')
  list=${list//%KEY%/$keyring}
  list=${list//%DISTRO%/$OS_ID}
  declared=$(repo_suite_of "$list")

  # Probe before committing. A missing suite becomes a clear message now,
  # instead of an unsolvable dependency graph three minutes into apt.
  #
  # Only a vendor that publishes PER RELEASE (Jellyfin: ubuntu/noble,
  # debian/trixie) wants the codename substituted and a fallback. A vendor with
  # one suite for everyone (Plex: "public") or a flat repo ("./") must be probed
  # for the suite the manifest actually declares - probing those for this
  # machine's codename 404s and reported, wrongly, that the app has no packages
  # for this release.
  if [[ $declared == *%CODENAME%* ]]; then
    suite=$OS_CODENAME
    if ! repo_has_suite "${list//%CODENAME%/$suite}" "$suite"; then
      if [[ -n $fallback ]] && repo_has_suite "${list//%CODENAME%/$fallback}" "$fallback"; then
        warn "$APP_NAME has no build for $OS_ID $suite - using its $fallback packages."
        suite=$fallback
      else
        die "$APP_NAME publishes no packages for $OS_ID '$suite'. Install it with Docker instead (drop --native)."
      fi
    fi
  else
    suite=$declared
    repo_has_suite "$list" "$suite" ||
      die "The $APP_NAME repository has no '$suite' suite at the address in its manifest. Install it with Docker instead (drop --native)."
  fi

  list=${list//%CODENAME%/$suite}
  printf '%s
' "$list" >"/etc/apt/sources.list.d/${APP_ID}.list"
  ok "Added the $APP_NAME repository ($OS_ID $suite)"

  APT_UPDATED=""
  apt_update
  # shellcheck disable=SC2086
  run "Installing $pkgs" env DEBIAN_FRONTEND=noninteractive \
    apt-get install -y -qq --no-install-recommends $pkgs
}

native_apt() {
  local pkgs; pkgs=$(mf '.install.native.packages[]' | tr '\n' ' ')
  [[ -n $pkgs ]] || die "Manifest is missing packages for the apt method."
  apt_update
  # shellcheck disable=SC2086
  run "Installing $pkgs" env DEBIAN_FRONTEND=noninteractive \
    apt-get install -y -qq --no-install-recommends $pkgs
}

# Writes files the upstream installer expects to find BEFORE it runs. Several
# projects only have a real unattended mode if their seed config already exists.
# Placeholders: %HOST_IP%, %CIDR%, %INTERFACE%, and any env key as %KEY%.
native_pre_files() {
  local n i path content k
  n=$(mf '.install.native.pre_files' '[]' |
      python3 -c 'import json,sys; d=sys.stdin.read().strip(); print(len(json.loads(d)) if d else 0)')
  (( n )) || return 0
  local ip iface cidr
  ip=$(host_ip)
  iface=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -1)
  cidr=$(ip -o -4 addr show dev "${iface:-lo}" 2>/dev/null | awk '{print $4}' | head -1)
  for ((i = 0; i < n; i++)); do
    path=$(mf ".install.native.pre_files[$i].path")
    content=$(mf ".install.native.pre_files[$i].content")
    [[ -n $path ]] || continue
    content=${content//%HOST_IP%/$ip}
    content=${content//%INTERFACE%/${iface:-eth0}}
    content=${content//%CIDR%/${cidr:-$ip/24}}
    content=$(expand_placeholders "$content")
    mkdir -p "$(dirname "$path")"
    printf '%s\n' "$content" >"$path"
    chmod 644 "$path"
    ok "Seeded $path"
  done
}

native_script() {
  local url args sh="$SHL_TMP/install.sh" sum
  url=$(mf '.install.native.url')
  args=$(mf '.install.native.args[]' | tr '\n' ' ')
  [[ -n $url ]] || die "Manifest is missing the url for the script method."

  run "Downloading the official $APP_NAME installer" curl -fsSL "$url" -o "$sh"
  sum=$(sha256sum "$sh" | cut -d' ' -f1)
  info "Installer checksum ${sum:0:16}…"
  log "installer sha256 $sum ($url)"

  native_pre_files

  # Upstream installers expect a real environment, so this one is not wrapped
  # in run(): the user should see what it is doing. TERM matters -- an ncurses
  # installer exits with "cannot initialize terminal type" over a non-tty ssh
  # even when the box it wants to draw is purely informational.
  # shellcheck disable=SC2086
  env TERM="${TERM:-xterm}" DEBIAN_FRONTEND=noninteractive bash "$sh" $args ||
    die "The official $APP_NAME installer failed. Its output is above."
}

native_data_dirs() {
  local pairs line k v
  pairs=$(mf '.install.native.data_dirs' '{}')
  [[ $pairs == '{}' || -z $pairs ]] && return 0 || true
  python3 -c 'import json,sys; [print(k+"="+v) for k,v in json.loads(sys.stdin.read()).items()]' <<<"$pairs" |
    while IFS='=' read -r k v; do
      [[ -n $v ]] && mkdir -p "$v" || true
    done
  ok "Data folders in place"
}

native_post_install() {
  local cmds cmd i n raw when
  n=$(mf '.install.native.post_install_cmd' '[]' |
      python3 -c 'import json,sys; d=sys.stdin.read().strip(); print(len(json.loads(d)) if d else 0)')
  for ((i = 0; i < n; i++)); do
    raw=$(mf ".install.native.post_install_cmd[$i]")
    # An entry is either a plain string or {cmd, when}
    if [[ $raw == \{* ]]; then
      cmd=$(mf ".install.native.post_install_cmd[$i].cmd")
      when=$(mf ".install.native.post_install_cmd[$i].when")
      [[ $when == gpu && ${SHL_GPU:-0} != 1 ]] && continue || true
    else
      cmd=$raw
    fi
    [[ -n $cmd ]] || continue
    cmd=$(expand_placeholders "$cmd")
    run "Post-install step $((i + 1))" bash -c "$cmd" || warn "Post-install step $((i + 1)) did not succeed — carrying on."
  done
}

# The upstream project's own uninstaller, run before we touch anything.
#
# Why this has to exist: the native uninstall disables the service and
# apt-purges `packages`, but a script-method app declares NO packages -- the
# upstream installer put files, a user, a group and a unit on the machine and
# only its own uninstaller knows about them. Without this, removing Pi-hole
# left /etc/pihole, /opt/pihole, the `pihole` user and group and the FTL unit
# behind, and the smoke test's fingerprint showed `+ groups: pihole`.
#
# It runs FIRST, while the app is still fully installed: an uninstaller that
# finds its own service already gone tends to bail out half way.
native_uninstall_cmd() {
  local n i raw cmd when ucmd
  n=$(mf '.install.native.uninstall_cmd' '[]' |
      python3 -c 'import json,sys; d=sys.stdin.read().strip(); print(len(json.loads(d)) if d else 0)')
  (( n )) || return 0
  for ((i = 0; i < n; i++)); do
    raw=$(mf ".install.native.uninstall_cmd[$i]")
    # An entry is either a plain string or {cmd, when}, same as post_install_cmd.
    if [[ $raw == \{* ]]; then
      cmd=$(mf ".install.native.uninstall_cmd[$i].cmd")
      when=$(mf ".install.native.uninstall_cmd[$i].when")
      [[ $when == gpu && ${SHL_GPU:-0} != 1 ]] && continue || true
    else
      cmd=$raw
    fi
    [[ -n $cmd ]] || continue
    cmd=$(expand_placeholders "$cmd")
    # load_env does not run on the uninstall path, so a manifest leaning on an
    # env key would otherwise pass the literal %KEY% straight to the shell.
    [[ $cmd == *%*%* ]] &&
      warn "Uninstall step $((i + 1)) still has an unexpanded placeholder: $cmd" || true
    # Same environment as native_script: these are upstream scripts, several are
    # ncurses, and several ask y/N with no unattended flag -- which is why a
    # manifest pipes `yes` into them.
    ucmd=(env TERM="${TERM:-xterm}" DEBIAN_FRONTEND=noninteractive bash -c "$cmd")
    run "$APP_NAME's own uninstaller ($((i + 1))/$n)" "${ucmd[@]}" ||
      warn "The upstream uninstaller did not finish cleanly - carrying on with the rest."
  done
}

# The mirror image of uninstall_cmd, and it runs LAST rather than first.
#
# A Debian package may create a system user and group in its postinst and NOT
# remove them in its postrm - `apt-get purge` takes the files and leaves the
# account. Audiobookshelf does exactly this: everything else came away cleanly
# and the fingerprint still reported `+ groups: audiobookshelf`.
#
# It cannot go in uninstall_cmd, which runs while the app is still installed:
# deleting the service account out from under a running unit, before apt has
# purged anything, is how you get a half-removed package that needs dpkg by
# hand. So this runs after the packages are gone, and only on a purge - a plain
# uninstall keeps the data, and an account that owns that data must stay too.
native_purge_cmd() {
  local n i raw cmd when
  n=$(mf '.install.native.purge_cmd' '[]' |
      python3 -c 'import json,sys; d=sys.stdin.read().strip(); print(len(json.loads(d)) if d else 0)')
  (( n )) || return 0
  for ((i = 0; i < n; i++)); do
    raw=$(mf ".install.native.purge_cmd[$i]")
    if [[ $raw == \{* ]]; then
      cmd=$(mf ".install.native.purge_cmd[$i].cmd")
      when=$(mf ".install.native.purge_cmd[$i].when")
      [[ $when == gpu && ${SHL_GPU:-0} != 1 ]] && continue || true
    else
      cmd=$raw
    fi
    [[ -n $cmd ]] || continue
    cmd=$(expand_placeholders "$cmd")
    [[ $cmd == *%*%* ]] &&
      warn "Purge step $((i + 1)) still has an unexpanded placeholder: $cmd" || true
    run "Cleaning up after $APP_NAME ($((i + 1))/$n)"       env DEBIAN_FRONTEND=noninteractive bash -c "$cmd" ||
      warn "Cleanup step $((i + 1)) did not finish cleanly - carrying on."
  done
}

native_enable_service() {
  local svc; svc=$(mf '.install.native.service')
  [[ -n $svc ]] || return 0
  run "Enabling and starting $svc" systemctl enable --now "$svc"
}

# ══════════════════════════════════════════════════════════════════════════════
#  Health
# ══════════════════════════════════════════════════════════════════════════════

wait_healthy() {
  local type path port_var expect body timeout cmd url waited=0 code
  type=$(mf '.health.type' http)
  timeout=$(mf '.health.timeout' 90)
  expect=$(mf '.health.expect' 200)
  body=$(mf '.health.expect_body')
  path=$(mf '.health.path' /)
  port_var=$(mf '.health.port_var' "${PORT_VARS[0]:-}")
  cmd=$(mf '.health.cmd')

  # health.needs names the PACKAGES that usually ship the check's tool, but what
  # the check actually needs is the BINARY. Two things make that distinction
  # matter, and TrueNAS is both of them at once:
  #   - it has /usr/bin/dig but no `dnsutils` in dpkg, so the package probe lies;
  #   - its root dataset is mounted read-only, so apt cannot run there at all -
  #     and apt_update is a bare `run`, so under set -e a failed refresh killed
  #     the whole install instead of warning. Pi-hole on TrueNAS died right there.
  # Upstream is explicit that apt must not be used on SCALE in any case.
  local hneeds hbin
  hneeds=$(mf '.health.needs[]' | tr '\n' ' ')
  if [[ -n ${hneeds// /} ]]; then
    hbin=""
    [[ $type == cmd ]] && hbin=${cmd%% *} || true
    if [[ -n $hbin ]] && command -v "$hbin" >/dev/null 2>&1; then
      dim "Health check uses $(command -v "$hbin") - nothing to install."
    elif ! root_is_writable; then
      warn "Root is read-only - cannot install ${hneeds% }; the health check may not run."
    else
      local miss=""
      for h in $hneeds; do dpkg -s "$h" >/dev/null 2>&1 || miss+=" $h"; done
      if [[ -n ${miss// /} ]]; then
        apt_update || { warn "Could not refresh the package list - skipping$miss."; miss=""; }
        if [[ -n ${miss// /} ]]; then
          # shellcheck disable=SC2086
          run "Installing health-check tools ($miss )" env \
            DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends $miss || \
            warn "Could not install$miss - the health check may not be able to run."
        fi
      fi
    fi
  fi

  printf '  %s›%s Waiting for %s to answer' "$C_CYAN" "$C_RESET" "$APP_NAME"
  while (( waited < timeout )); do
    case "$type" in
      http)
        url="http://127.0.0.1:${!port_var}${path}"
        code=$(curl -s -o "$SHL_TMP/health" -w '%{http_code}' --max-time 5 "$url" 2>/dev/null || echo 000)
        if [[ -n $body ]]; then
          grep -qi -- "$body" "$SHL_TMP/health" 2>/dev/null && { printf '\r  %s✓%s %s is up on port %s\n' "$C_GREEN" "$C_RESET" "$APP_NAME" "${!port_var}"; return 0; }
        elif [[ $code == "$expect" ]]; then
          printf '\r  %s✓%s %s is up on port %s\n' "$C_GREEN" "$C_RESET" "$APP_NAME" "${!port_var}"; return 0
        fi ;;
      tcp)
        (exec 3<>"/dev/tcp/127.0.0.1/${!port_var}") 2>/dev/null &&
          { exec 3>&-; printf '\r  %s✓%s %s is listening on %s\n' "$C_GREEN" "$C_RESET" "$APP_NAME" "${!port_var}"; return 0; } ;;
      cmd)
        # Same expansion as every other manifest string. This used to carry a
        # hardcoded %PIHOLE_DNS_PORT% - an app name in the engine, against rule 1,
        # and correct only while that happened to be the app's first port.
        local c; c=$(expand_placeholders "$cmd")
        bash -c "$c" >/dev/null 2>&1 &&
          { printf '\r  %s✓%s %s is up (its own check answered)\n' "$C_GREEN" "$C_RESET" "$APP_NAME"; return 0; } ;;
    esac
    printf '.'
    sleep 3; waited=$((waited + 3))
  done
  printf '\r  %s!%s %s did not answer within %ss\n' "$C_YELLOW" "$C_RESET" "$APP_NAME" "$timeout"
  warn "It may still be starting. Check with: $( [[ $MODE == native ]] && echo "systemctl status $(mf '.install.native.service')" || echo "cd $APP_ROOT && docker compose logs -f" )"
  return 1
}

# ══════════════════════════════════════════════════════════════════════════════
#  State
# ══════════════════════════════════════════════════════════════════════════════

write_state() {
  local f="$APP_ROOT/state.json" i
  {
    printf '{\n'
    printf '  "id": "%s",\n' "$APP_ID"
    printf '  "name": "%s",\n' "$APP_NAME"
    printf '  "mode": "%s",\n' "$MODE"
    printf '  "engine": "%s",\n' "$ENGINE_VERSION"
    printf '  "installed": "%s",\n' "$(date -Iseconds)"
    printf '  "data_root": "%s",\n' "$DATA_ROOT"
    printf '  "ports": {'
    for ((i = 0; i < ${#PORT_VARS[@]}; i++)); do
      (( i )) && printf ', '
      printf '"%s": %s' "${PORT_VARS[i]}" "${!PORT_VARS[i]}"
    done
    printf '}\n}\n'
  } >"$f"
  chmod 644 "$f"
}

state_mode() { [[ -f "$APP_ROOT/state.json" ]] && sed -n 's/.*"mode": "\([^"]*\)".*/\1/p' "$APP_ROOT/state.json"; }
is_installed() { [[ -f "$APP_ROOT/state.json" ]]; }

# ══════════════════════════════════════════════════════════════════════════════
#  Uninstall
# ══════════════════════════════════════════════════════════════════════════════

# Anonymous volumes carry no compose label, so they survive both `down -v` and
# TrueNAS's app.delete. Only touch ones that are unused AND were created no
# earlier than this app's install, so a neighbouring app's volume is safe.
purge_orphan_volumes() {
  command -v docker >/dev/null 2>&1 || return 0
  local since gone
  since=$(sed -n 's/.*"installed": "\([^"]*\)".*/\1/p' "$APP_ROOT/state.json" 2>/dev/null)
  [[ -n $since ]] || return 0
  gone=$(docker volume ls -q --filter dangling=true 2>/dev/null | while IFS= read -r v; do
    [[ -n $v ]] || continue
    docker volume inspect "$v" --format '{{index .Labels "com.docker.volume.anonymous"}}|{{.CreatedAt}}' 2>/dev/null |
      awk -F'|' -v s="$since" -v id="$v" '$1 != "<no value>" && $2 >= s {print id}'
  done)
  [[ -n $gone ]] || return 0
  # shellcheck disable=SC2086
  run "Removing anonymous volumes this install created" docker volume rm -f $gone || true
}

uninstall_app() {
  local purge=${1:-0} mode svc
  is_installed || die "$APP_NAME does not look like it was installed by this script."
  mode=$(state_mode)

  step "Removing $APP_NAME"
  local safe; safe=$(mf '.uninstall.safe')
  [[ -n $safe ]] && warn "$safe" || true
  if (( purge )); then
    warn "$(mf '.uninstall.purge' 'This deletes the app and all of its data.')"
  else
    info "$(mf '.uninstall.keep' 'This removes the app and keeps its data.')"
  fi
  ui_interactive && { ui_confirm "Carry on?" no || die "Nothing was removed."; }

  if [[ $mode == native ]]; then
    native_uninstall_cmd
    svc=$(mf '.install.native.service')
    [[ -n $svc ]] && run "Stopping $svc" systemctl disable --now "$svc" || true
    local pkgs; pkgs=$(mf '.install.native.packages[]' | tr '\n' ' ')
    if [[ -n $pkgs ]]; then
      # shellcheck disable=SC2086
      run "Removing packages" env DEBIAN_FRONTEND=noninteractive apt-get -y purge $pkgs || true
      run "Cleaning up unused packages" env DEBIAN_FRONTEND=noninteractive apt-get -y autoremove --purge || true
    fi
    rm -f "/etc/apt/sources.list.d/${APP_ID}.list" "/etc/apt/keyrings/${APP_ID}.gpg"
    (( purge )) && native_purge_cmd || true
    run_undo_hooks
  else
    if [[ -f "$APP_ROOT/docker-compose.yml" ]]; then
      if (( purge )); then
        run "Removing the containers and their volumes" dc down -v --remove-orphans || true
        # Anonymous volumes from images that declare VOLUME but are not mapped
        # can survive `down -v` if the project was recreated in between.
        local vols
        vols=$(docker volume ls -q --filter "label=com.docker.compose.project=sudohomelab-$APP_ID" 2>/dev/null || true)
        if [[ -n $vols ]]; then
          # shellcheck disable=SC2086
          run "Removing leftover volumes" docker volume rm -f $vols || true
        fi
        purge_orphan_volumes
      else
        run "Removing the containers" dc down --remove-orphans || true
      fi
    fi
  fi

  if (( purge )); then
    local dirs; dirs=$(mf '.install.native.data_dirs' '{}')
    if [[ $mode == native && $dirs != '{}' ]]; then
      python3 -c 'import json,sys; [print(v) for v in json.loads(sys.stdin.read()).values()]' <<<"$dirs" |
        while IFS= read -r d; do [[ -n $d && $d != / ]] && rm -rf "$d"; done
    fi
    run "Deleting $APP_ROOT" rm -rf "$APP_ROOT"
    ok "Removed, data deleted."
  else
    rm -f "$APP_ROOT/state.json"
    ok "Removed. Data kept in $DATA_ROOT — installing again reuses it."
  fi
}

# ══════════════════════════════════════════════════════════════════════════════
#  Summary
# ══════════════════════════════════════════════════════════════════════════════

summary() {
  local ip i first
  ip=$(host_ip)
  step "$APP_NAME is ready"
  for ((i = 0; i < ${#PORT_VARS[@]}; i++)); do
    [[ $(mf ".ports[$i].expose" true) == true ]] || continue
    [[ ${PORT_PROTO[i]} == tcp ]] || continue
    ui_url "${PORT_LABEL[i]}" "http://$ip:${!PORT_VARS[i]}"
  done
  for ((i = 0; i < ${#ENV_KEYS[@]}; i++)); do
    (( ENV_SECRET[i] )) && ui_kv "${ENV_KEYS[i]}" "${ENV_VALS[i]}"
  done

  local fl; fl=$(mf '.first_login')
  [[ -n $fl ]] && { printf '\n'; info "$fl"; } || true

  local notes; notes=$(mf '.post_install[]')
  if [[ -n $notes ]]; then
    printf '\n    %sNext steps:%s\n' "$C_GRAY" "$C_RESET"
    while IFS= read -r n; do [[ -n $n ]] && dim "· $n"; done <<<"$notes"
  fi

  printf '\n'
  if [[ $MODE == native ]]; then
    dim "Manage: systemctl status|restart $(mf '.install.native.service')"
  else
    dim "Manage: cd $APP_ROOT && docker compose ps | logs -f | pull && up -d"
  fi
  dim "Notes:  https://github.com/Eportela99/sudohomelab/blob/main/apps/$APP_ID/notes.md"
  dim "Log:    $UI_LOG"
  printf '\n'
}
