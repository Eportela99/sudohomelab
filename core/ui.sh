#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
#  sudo homelab · core/ui.sh — every prompt and every line of output
#
#  This file is the ONLY place the engine talks to the user. Nothing else in
#  core/ or the platform adapters may call read, printf-to-user or tput
#  directly. That is deliberate: swapping in gum/whiptail for a prettier wizard
#  later means rewriting this one file, not 60 call sites spread across the
#  engine. (Roadmap item 7.)
#
#  Sourced by core/engine.sh. Not runnable on its own.
# ──────────────────────────────────────────────────────────────────────────────
# shellcheck shell=bash disable=SC2034

# ── Colours ───────────────────────────────────────────────────────────────────
if [[ -t 1 ]] && [[ ${TERM:-dumb} != dumb ]] && [[ -z ${NO_COLOR:-} ]]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m';  C_GRAY=$'\033[90m'
  C_RED=$'\033[31m';  C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'
  C_BLUE=$'\033[34m'; C_CYAN=$'\033[36m'
else
  C_RESET=''; C_BOLD=''; C_GRAY=''; C_RED=''; C_GREEN=''; C_YELLOW=''; C_BLUE=''; C_CYAN=''
fi

UI_LOG=${UI_LOG:-/var/log/sudohomelab-app.log}

# ── Logging ───────────────────────────────────────────────────────────────────
log() {
  [[ -n $UI_LOG ]] || return 0
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$UI_LOG" 2>/dev/null || true
}

say()  { printf '%s\n' "$*"; log "$*"; }
ok()   { printf '  %s✓%s %s\n' "$C_GREEN"  "$C_RESET" "$*"; log "OK   $*"; }
info() { printf '  %s›%s %s\n' "$C_CYAN"   "$C_RESET" "$*"; log "INFO $*"; }
warn() { printf '  %s!%s %s\n' "$C_YELLOW" "$C_RESET" "$*"; log "WARN $*"; }
err()  { printf '  %s✗%s %s\n' "$C_RED"    "$C_RESET" "$*" >&2; log "ERR  $*"; }
dim()  { printf '    %s%s%s\n' "$C_GRAY" "$*" "$C_RESET"; log "     $*"; }

die() {
  err "$*"
  [[ -n $UI_LOG && -f $UI_LOG ]] && printf '\n    %sFull log:%s %s\n' "$C_GRAY" "$C_RESET" "$UI_LOG" || true
  exit 1
}

banner() {
  local title=$1 sub=${2:-}
  printf '\n%s%s%s\n' "$C_BOLD" "$title" "$C_RESET"
  [[ -n $sub ]] && printf '%s%s%s\n' "$C_GRAY" "$sub" "$C_RESET" || true
  printf '\n'
  log "=== $title ${sub:+($sub)} ==="
}

# step "Doing a thing"  → prints a header for a group of actions
step() {
  printf '\n%s%s%s\n' "$C_BOLD" "$*" "$C_RESET"
  log "--- $* ---"
}

# ── Running things with a spinner ─────────────────────────────────────────────
# run "Message" cmd args...   → shows progress, hides output unless it fails
run() {
  local msg=$1; shift
  local out rc=0
  printf '  %s›%s %s' "$C_CYAN" "$C_RESET" "$msg"
  log "RUN  $msg :: $*"
  if out=$("$@" 2>&1); then
    printf '\r  %s✓%s %s\n' "$C_GREEN" "$C_RESET" "$msg"
    [[ -n $out ]] && log "     ${out//$'\n'/$'\n'     }" || true
  else
    rc=$?
    printf '\r  %s✗%s %s\n' "$C_RED" "$C_RESET" "$msg"
    log "FAIL ($rc) ${out//$'\n'/$'\n'     }"
    # Show the tail of the failure: the user needs it, the log has the rest.
    printf '%s' "$out" | tail -n 12 | while IFS= read -r l; do dim "$l"; done
    return $rc
  fi
}

# ── Is anybody there? ─────────────────────────────────────────────────────────
tty_foreground() {
  local pgid tpgid
  pgid=$(ps -o pgid= $$ 2>/dev/null | tr -d ' ') || return 1
  tpgid=$(ps -o tpgid= $$ 2>/dev/null | tr -d ' ') || return 1
  [[ -n $pgid && $pgid == "$tpgid" ]]
}

has_tty() { [[ -r /dev/tty ]] && { : </dev/tty; } 2>/dev/null && tty_foreground; }

# Non-interactive runs must pass --yes, so a `curl | bash` can never hang
# waiting for an answer nobody can give.
ASSUME_YES=${ASSUME_YES:-0}

ui_interactive() { (( ! ASSUME_YES )) && has_tty; }

# ── Prompts ───────────────────────────────────────────────────────────────────
# ui_ask "Question" [default] → echoes the answer
ui_ask() {
  local q=$1 def=${2:-} ans
  if ! ui_interactive; then printf '%s' "$def"; return 0; fi
  if [[ -n $def ]]; then
    printf '  %s?%s %s [%s]: ' "$C_BLUE" "$C_RESET" "$q" "$def" >/dev/tty
  else
    printf '  %s?%s %s: ' "$C_BLUE" "$C_RESET" "$q" >/dev/tty
  fi
  IFS= read -r ans </dev/tty || ans=''
  printf '%s' "${ans:-$def}"
}

# ui_ask_secret "Question" → echoes the answer, never echoes to screen or log
ui_ask_secret() {
  local q=$1 ans
  ui_interactive || { printf ''; return 0; }
  printf '  %s?%s %s: ' "$C_BLUE" "$C_RESET" "$q" >/dev/tty
  IFS= read -rs ans </dev/tty || ans=''
  printf '\n' >/dev/tty
  printf '%s' "$ans"
}

# ui_confirm "Question" [default:yes|no] → 0 for yes
ui_confirm() {
  local q=$1 def=${2:-yes} ans
  if ! ui_interactive; then [[ $def == yes ]]; return; fi
  local hint='[Y/n]'; [[ $def == no ]] && hint='[y/N]'
  printf '  %s?%s %s %s ' "$C_BLUE" "$C_RESET" "$q" "$hint" >/dev/tty
  IFS= read -r ans </dev/tty || ans=''
  ans=${ans:-$def}
  [[ ${ans,,} == y* ]]
}

# ui_menu "Title" default "label|description" ... → echoes the 1-based index
ui_menu() {
  local title=$1 def=$2; shift 2
  local -a items=("$@")
  local n=${#items[@]} i ans
  if ! ui_interactive; then printf '%s' "$def"; return 0; fi
  printf '\n  %s%s%s\n' "$C_BOLD" "$title" "$C_RESET" >/dev/tty
  for ((i = 0; i < n; i++)); do
    local label=${items[i]%%|*} desc=${items[i]#*|}
    [[ $desc == "${items[i]}" ]] && desc='' || true
    printf '    %s%2d%s) %s' "$C_CYAN" "$((i + 1))" "$C_RESET" "$label" >/dev/tty
    [[ -n $desc ]] && printf ' %s— %s%s' "$C_GRAY" "$desc" "$C_RESET" >/dev/tty || true
    printf '\n' >/dev/tty
  done
  while :; do
    printf '  %s?%s Choose [%s]: ' "$C_BLUE" "$C_RESET" "$def" >/dev/tty
    IFS= read -r ans </dev/tty || ans=''
    ans=${ans:-$def}
    [[ $ans =~ ^[0-9]+$ ]] && ((ans >= 1 && ans <= n)) && { printf '%s' "$ans"; return 0; } || true
    warn "Pick a number between 1 and $n."
  done
}

# ui_multiselect "Title" "id|label" ... → echoes the chosen ids, space separated
# Accepts "1 3 4", "1,3,4", "all", or empty for none.
ui_multiselect() {
  local title=$1; shift
  local -a items=("$@")
  local n=${#items[@]} i ans
  if ! ui_interactive; then printf ''; return 0; fi
  printf '\n  %s%s%s\n' "$C_BOLD" "$title" "$C_RESET" >/dev/tty
  for ((i = 0; i < n; i++)); do
    printf '    %s%2d%s) %s\n' "$C_CYAN" "$((i + 1))" "$C_RESET" "${items[i]#*|}" >/dev/tty
  done
  printf '  %s?%s Numbers, or "all", or blank for none: ' "$C_BLUE" "$C_RESET" >/dev/tty
  IFS= read -r ans </dev/tty || ans=''
  [[ -z $ans ]] && { printf ''; return 0; } || true
  if [[ ${ans,,} == all ]]; then
    for ((i = 0; i < n; i++)); do printf '%s ' "${items[i]%%|*}"; done
    return 0
  fi
  for i in ${ans//,/ }; do
    [[ $i =~ ^[0-9]+$ ]] && ((i >= 1 && i <= n)) && printf '%s ' "${items[i-1]%%|*}" || true
  done
}

# ── Result cards ──────────────────────────────────────────────────────────────
# ui_kv "Label" "value"  → aligned key/value line inside a card
ui_kv() { printf '    %s%-22s%s %s\n' "$C_GRAY" "$1" "$C_RESET" "$2"; log "     $1: $2"; }

ui_url() { printf '    %s%-22s%s %s%s%s\n' "$C_GRAY" "$1" "$C_RESET" "$C_CYAN" "$2" "$C_RESET"; log "     $1: $2"; }
