#!/usr/bin/env bash
# =============================================================================================
# visual_check.sh — MANDATORY visual verification of the Round-2 HOME/boot behaviour.
#
# Captures real PNG screenshots at every user-visible moment and then validates each one with
# scripts/check_screenshots.py (valid PNG, 1920x1080 or 3840x2160, >20 KB, non-black, non-blank).
#
#   . 01_home_on_boot.png                      HOME after boot (DumbTV focused)
#   . 03_smarttube.png                         SmartTube running
#   . 02_home_after_homekey_from_smarttube.png HOME 1.5 s after KEYCODE_HOME from SmartTube
#   . 04_settings.png                          Fire TV Settings
#   . 05_home_after_homekey_from_settings.png  HOME 1.5 s after KEYCODE_HOME from Settings
#   . 06_stremio.png                           Stremio running
#   . 07_downloader.png                        Downloader running
#   . 08_after_sleep_wake.png                  screen after KEYCODE_SLEEP -> WAKEUP
#
# Run it right after a fresh boot (it waits for sys.boot_completed, it does NOT reboot):
#     bench/visual_check.sh <ip>:5555
#     bench/visual_check.sh <ip>:5555 screenshots/
#
# Exit 0 = all 8 screenshots captured AND passed the visual sanity check; 1 otherwise.
# =============================================================================================
set -uo pipefail

TARGET="${1:-${ADB_TARGET:-}}"
OUTDIR="${2:-screenshots}"
BOOT_WAIT_S="${BOOT_WAIT_S:-120}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
case "$OUTDIR" in /*) ;; *) OUTDIR="$ROOT/$OUTDIR" ;; esac
LOG="$OUTDIR/visual_check.log"

mkdir -p "$OUTDIR"
: > "$LOG"
exec > >(tee -a "$LOG") 2>&1

ADB=(adb -s "$TARGET")

log()  { printf '%s\n' "$*"; }
warn() { printf '!! %s\n' "$*"; }
hdr()  { printf '\n--- %s\n' "$*"; }

FAILURES=0
declare -a CAPTURED=()

sh() { "${ADB[@]}" shell "$1" 2>/dev/null | tr -d '\r'; }

ensure_adb() {
  command -v adb >/dev/null 2>&1 || { warn "adb not found on PATH"; return 1; }
  "${ADB[@]}" connect "$TARGET" >/dev/null 2>&1 || true
  timeout 20 "${ADB[@]}" wait-for-device || { warn "cannot reach $TARGET"; return 1; }
  return 0
}

focus_pkg() {
  sh "dumpsys window | grep -m1 mCurrentFocus" \
    | sed -n 's/.*mCurrentFocus=Window{[^ ]* [^ ]* \([^/} ]*\).*/\1/p'
}

wait_focus() { # pkg timeout_s
  local pkg="$1" timeout="${2:-10}" i
  for ((i = 0; i < timeout * 5; i++)); do
    [ "$(focus_pkg)" = "$pkg" ] && return 0
    sleep 0.2
  done
  return 1
}

wait_home() { # timeout_s
  local i
  for ((i = 0; i < ${1:-6} * 5; i++)); do
    [ "$(focus_pkg)" = "tv.dumbtv.home" ] && return 0
    sleep 0.2
  done
  return 1
}

resolve_activity() { # package
  local pkg="$1" out
  out="$(sh "cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.LEANBACK_LAUNCHER $pkg" | tail -1)"
  case "$out" in
    */*) printf '%s' "$out" ;;
    *)   return 1 ;;
  esac
}

cap() { # filename
  local name="$1" path="$OUTDIR/$1" rc size
  "${ADB[@]}" exec-out screencap -p > "$path" 2>/dev/null
  rc=$?
  size=$(stat -c %s "$path" 2>/dev/null || echo 0)
  if [ "$rc" -ne 0 ] || [ "$size" -le 0 ]; then
    warn "screencap failed for $name (rc=$rc, ${size}B)"
    FAILURES=$((FAILURES + 1))
    return 1
  fi
  log "  captured $name (${size}B)"
  CAPTURED+=("$name")
  return 0
}

start_app() { # label package fallback_component
  local label="$1" pkg="$2" fallback="$3" comp
  hdr "launch $label"
  comp="$(resolve_activity "$pkg")" || comp="$fallback"
  if [ -z "$comp" ]; then
    warn "no launch component for $label ($pkg)"
    FAILURES=$((FAILURES + 1))
    return 1
  fi
  sh "am start -n $comp" >/dev/null
  if ! wait_focus "$pkg" 12; then
    warn "$label did not gain focus (current: $(focus_pkg))"
  fi
  return 0
}

go_home() {
  sh "input keyevent KEYCODE_HOME" >/dev/null
  sleep 1.5
  if ! wait_home 5; then
    warn "HOME did not land on tv.dumbtv.home (current: $(focus_pkg))"
  fi
}

# =============================================================================================
hdr "Visual check — target $TARGET -> $OUTDIR"
ensure_adb || exit 1

hdr "wait for boot_completed and DumbTV home (up to ${BOOT_WAIT_S}s)"
BOOT_OK=0
for ((i = 0; i < BOOT_WAIT_S; i++)); do
  if [ "$(sh 'getprop sys.boot_completed')" = "1" ] && [ "$(focus_pkg)" = "tv.dumbtv.home" ]; then
    BOOT_OK=1
    break
  fi
  sleep 1
done
if [ "$BOOT_OK" = "1" ]; then
  log "  boot_completed=1, focus=$(focus_pkg) after ~${i}s"
else
  warn "boot/focus not ready after ${BOOT_WAIT_S}s (focus=$(focus_pkg)); capturing anyway"
  FAILURES=$((FAILURES + 1))
fi
sleep 1.0
cap "01_home_on_boot.png"

# ---- SmartTube -> HOME ---------------------------------------------------------------------
start_app "SmartTube" "org.smarttube.stable" \
  "org.smarttube.stable/com.liskovsoft.smartyoutubetv2.tv.ui.main.SplashActivity"
sleep 3.0
cap "03_smarttube.png"
go_home
cap "02_home_after_homekey_from_smarttube.png"

# ---- Settings -> HOME ----------------------------------------------------------------------
hdr "launch Fire TV Settings"
sh "am start -n com.amazon.tv.settings.v2/.tv.device.DeviceActivity" >/dev/null
wait_focus "com.amazon.tv.settings.v2" 12 || warn "Settings did not gain focus"
sleep 2.5
cap "04_settings.png"
go_home
cap "05_home_after_homekey_from_settings.png"

# ---- Stremio -------------------------------------------------------------------------------
start_app "Stremio" "com.stremio.one" "com.stremio.one/com.stremio.tv.MainActivity"
sleep 5.0
cap "06_stremio.png"
go_home

# ---- Downloader ----------------------------------------------------------------------------
start_app "Downloader" "com.esaba.downloader" "com.esaba.downloader/.ui.main.MainActivity"
sleep 3.0
cap "07_downloader.png"
go_home

# ---- sleep / wake --------------------------------------------------------------------------
hdr "sleep -> wake"
sh "input keyevent KEYCODE_SLEEP" >/dev/null
sleep 4.0
sh "input keyevent KEYCODE_WAKEUP" >/dev/null
sleep 2.0
if ! ensure_adb; then warn "adb did not come back after wake"; fi
cap "08_after_sleep_wake.png"
if ! wait_home 5; then
  warn "after wake focus=$(focus_pkg), expected tv.dumbtv.home"
fi

# ---- visual sanity check -------------------------------------------------------------------
hdr "visual sanity check"
EXPECTED=(
  01_home_on_boot.png 02_home_after_homekey_from_smarttube.png 03_smarttube.png
  04_settings.png 05_home_after_homekey_from_settings.png 06_stremio.png
  07_downloader.png 08_after_sleep_wake.png
)
MISSING=0
for f in "${EXPECTED[@]}"; do
  if [ ! -s "$OUTDIR/$f" ]; then
    warn "missing/empty: $f"
    MISSING=$((MISSING + 1))
  fi
done

CHECK_ARGS=()
for f in "${EXPECTED[@]}"; do CHECK_ARGS+=("$OUTDIR/$f"); done
python3 "$ROOT/bench/check_screenshots.py" --json "$OUTDIR/check_screenshots.json" \
  "${CHECK_ARGS[@]}"
CHECK_RC=$?

hdr "result"
log "captured: ${#CAPTURED[@]}/8"
log "missing : $MISSING"
log "check   : exit $CHECK_RC"
log "dir     : $OUTDIR"
if [ "$CHECK_RC" -eq 0 ] && [ "$MISSING" -eq 0 ] && [ "$FAILURES" -eq 0 ]; then
  log "VISUAL CHECK PASSED — every screenshot is a real, non-black, non-blank PNG"
  exit 0
fi
warn "VISUAL CHECK FAILED (failures=$FAILURES, missing=$MISSING, check=$CHECK_RC)"
exit 1
