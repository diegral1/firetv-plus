#!/usr/bin/env bash
# shellcheck disable=SC2034  # LAST_OUT/LAST_RC/DETECTED_* are the cross-lib API used by apply/rollback/smoke
# common.sh — shared helpers for FireTV+ (sourced by firetv-plus.sh).
# Kept dependency-free: bash + adb + python3 (stdlib only).

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ADB_BIN="${ADB_BIN:-adb}"
TARGET="${TARGET:-}"
ASSUME_YES="${ASSUME_YES:-0}"
LAST_OUT=""
LAST_RC=0
DETECTED_LAUNCHER_PKG=""
DETECTED_LAUNCHER_COMPONENT=""

log()  { printf '%s\n' "$*"; }
warn() { printf '!! %s\n' "$*"; }
hdr()  { printf '\n== %s ==\n' "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# adb with -s $TARGET when a target is set.
adb_run() {
  if [ -n "${TARGET:-}" ]; then
    "$ADB_BIN" -s "$TARGET" "$@"
  else
    "$ADB_BIN" "$@"
  fi
}

# Quiet shell command -> stdout (CR stripped). stdin is /dev/null so callers
# inside `while read` loops can never swallow the loop input.
shell_out() {
  adb_run shell "$1" </dev/null 2>/dev/null | tr -d '\r'
}

getprop() { shell_out "getprop $1" | head -1; }

# Logged shell command (apply path). Sets LAST_OUT / LAST_RC, always returns 0.
run() {
  local cmd="$1" out rc
  printf '\n$ adb -s %s shell %s\n' "${TARGET:-device}" "$cmd"
  out="$(adb_run shell "$cmd" </dev/null 2>&1)"; rc=$?
  [ -n "$out" ] && printf '%s\n' "$out" | sed 's/^/    /'
  printf '    (exit %s)\n' "$rc"
  LAST_OUT="$out"; LAST_RC="$rc"
  return 0
}

# Logged host-side adb command (install/pull/uninstall...). Same contract.
run_host() {
  local out rc
  printf '\n$ adb -s %s %s\n' "${TARGET:-device}" "$*"
  out="$(adb_run "$@" </dev/null 2>&1)"; rc=$?
  [ -n "$out" ] && printf '%s\n' "$out" | sed 's/^/    /'
  printf '    (exit %s)\n' "$rc"
  LAST_OUT="$out"; LAST_RC="$rc"
  return 0
}

print_adb_install_help() {
  cat <<'EOF'
`adb` (Android platform-tools) was not found on PATH. Install it, then re-run:

  Debian/Ubuntu : sudo apt install adb
  Fedora/RHEL   : sudo dnf install android-tools
  Arch          : sudo pacman -S android-tools
  macOS         : brew install android-platform-tools
  Windows       : winget install Google.PlatformTools

Then enable ADB debugging on the Fire TV:
Settings > My Fire TV > Developer Options > ADB debugging = ON
EOF
}

require_adb() {
  command -v "$ADB_BIN" >/dev/null 2>&1 || { print_adb_install_help; exit 1; }
}

require_python3() {
  command -v python3 >/dev/null 2>&1 || die "python3 not found on PATH (needed for the LAN scan and the backup manifest)"
}

# Yes/no prompt. Returns 0 for yes. ASSUME_YES=1 (or --yes) answers yes.
confirm() {
  local msg="$1" ans=""
  if [ "$ASSUME_YES" = "1" ]; then
    log "yes (assumed): $msg"
    return 0
  fi
  printf '%s [y/N] ' "$msg"
  if { exec 9</dev/tty; } 2>/dev/null; then
    IFS= read -r ans <&9 || ans=""
    exec 9<&-
  else
    IFS= read -r ans || ans=""
  fi
  case "$ans" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

# Read one line into the named variable (default shown in brackets).
prompt_read() {
  local var="$1" label="$2" def="${3:-}" ans=""
  printf '%s%s: ' "$label" "$([ -n "$def" ] && printf ' [%s]' "$def")"
  if { exec 9</dev/tty; } 2>/dev/null; then
    IFS= read -r ans <&9 || ans=""
    exec 9<&-
  else
    IFS= read -r ans || ans=""
  fi
  if [ -z "$ans" ]; then ans="$def"; fi
  printf -v "$var" '%s' "$ans"
}

sanitize_key() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }

# backups/<device>/ key: "<model>-<sanitized serial>". Resolved lazily
# because the model is only known once a target is connected.
device_key() {
  local model serial
  model="$(getprop ro.product.model)"
  [ -n "$model" ] || model="unknown"
  serial="$(sanitize_key "${TARGET:-usb}")"
  printf '%s-%s' "$model" "$serial"
}

backup_dir() { printf '%s/backups/%s' "$REPO_ROOT" "$(device_key)"; }

# Connect (TCP targets) and wait until the device answers. Gives the
# unauthorized/offline guidance the wizard needs.
ensure_connected() {
  require_adb
  if [ -n "$TARGET" ]; then
    case "$TARGET" in
      *:*)
        if adb_run connect "$TARGET" >/dev/null 2>&1; then :; fi
        ;;
    esac
  fi
  local state=""
  state="$(adb_run get-state 2>/dev/null | head -1 || true)"
  if [ "$state" != "device" ]; then
    # adb prints the real state in `adb devices`; surface it for guidance.
    local listing=""
    listing="$("$ADB_BIN" devices 2>/dev/null | grep -F "${TARGET}" || true)"
    case "$listing" in
      *unauthorized*)
        warn "device $TARGET is unauthorized."
        warn "On the Fire TV screen, tick \"Always allow from this computer\" and press OK, then re-run."
        return 1 ;;
      *offline*)
        warn "device $TARGET shows as offline. Wake the TV and check Settings > My Fire TV > Developer Options > ADB debugging = ON."
        return 1 ;;
      *)
        warn "cannot reach ${TARGET:-any device} via adb (state: ${state:-none})."
        warn "If the target is a Fire TV, enable ADB debugging: Settings > My Fire TV > Developer Options > ADB debugging = ON."
        return 1 ;;
    esac
  fi
  # timeout(1) cannot run a shell function, so call adb directly here.
  if command -v timeout >/dev/null 2>&1 && [ -n "${TARGET:-}" ]; then
    timeout 20 "$ADB_BIN" -s "$TARGET" wait-for-device >/dev/null 2>&1 \
      || warn "wait-for-device timed out (continuing)"
  elif command -v timeout >/dev/null 2>&1; then
    timeout 20 "$ADB_BIN" wait-for-device >/dev/null 2>&1 \
      || warn "wait-for-device timed out (continuing)"
  else
    adb_run wait-for-device >/dev/null 2>&1 || true
  fi
  return 0
}

is_firetv_model() {
  case "${1:-}" in AFT*) return 0 ;; *) return 1 ;; esac
}
