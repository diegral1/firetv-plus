#!/usr/bin/env bash
# shellcheck disable=SC2034  # OPT_* are consumed by the sourced libs
# ============================================================================
# FireTV+ — make a Fire TV Stick boot straight into YOUR launcher, fast.
#
#   ./firetv-plus.sh                              interactive wizard + menu
#   ./firetv-plus.sh apply --profile safe  --target <ip>
#   ./firetv-plus.sh apply --profile max   --target <ip> [--alexa] [--park]
#   ./firetv-plus.sh apply --profile homebridge --target <ip>
#   ./firetv-plus.sh rollback --target <ip> [--dry-run]
#   ./firetv-plus.sh bench    --target <ip> [--quick|--full] [--visual]
#   ./firetv-plus.sh doctor   [--target <ip>]
#
# Profiles (see lib/profiles.sh for the exact package tables):
#   safe       animations off, alarm min_futurity=0, safe telemetry/ads/
#              OTA debloat, appops starvation, AOT speed-profile on user
#              apps, optional HomeBridge. Alexa/Appstore/Wi-Fi/BT/CEC/
#              DRM/WebView/Settings and user apps stay intact.
#   max        safe + aggressive debloat, screensaver-gated disable,
#              backed-up /data/app stub reversion, optional boot-app
#              parking, optional Alexa (voice search dies — explicit opt-in).
#   homebridge installs only the tiny directBootAware HomeBridge APK.
#
# Every change is backed up to backups/<device>/ first (day-zero snapshot
# + manifest + stub APKs with SHA-256) and reversed by `rollback`.
# No root required. Tested on Fire OS 6.7.1.1 / API 25 (AFTMM).
# ============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$HERE/lib/common.sh"
# shellcheck source=lib/profiles.sh
source "$HERE/lib/profiles.sh"
# shellcheck source=lib/discover.sh
source "$HERE/lib/discover.sh"
# shellcheck source=lib/apply.sh
source "$HERE/lib/apply.sh"
# shellcheck source=lib/rollback.sh
source "$HERE/lib/rollback.sh"
# shellcheck source=lib/smoke.sh
source "$HERE/lib/smoke.sh"

OPT_PROFILE="safe"
OPT_HOME_BRIDGE=1
OPT_ALEXA=0
OPT_PARK=0
OPT_DRY_RUN=0
OPT_BENCH_MODE="quick"
OPT_VISUAL=0

usage() {
  cat <<'EOF'
FireTV+ — boot your Fire TV straight into your launcher, fast.

Usage:
  ./firetv-plus.sh                                  Interactive wizard + menu
  ./firetv-plus.sh apply --profile <safe|max|homebridge> --target <ip>
                    [--no-homebridge] [--alexa] [--park] [--yes]
  ./firetv-plus.sh rollback --target <ip> [--dry-run]
  ./firetv-plus.sh bench --target <ip> [--quick|--full] [--visual]
  ./firetv-plus.sh doctor [--target <ip>]
  ./firetv-plus.sh --help

<ip> is the Fire TV's LAN address; port 5555 is assumed when omitted.
EOF
}

# Interactive apply with per-option prompts (Alexa/parking/HomeBridge).
interactive_apply() {
  local profile="$1"
  device_card
  hdr "Profile: $profile"
  case "$profile" in
    safe)
      log "Animations off, min_futurity=0, safe telemetry/ads/OTA debloat,"
      log "AOT speed-profile on your apps. Alexa, Appstore, Wi-Fi, remote,"
      log "HDMI-CEC, DRM, WebView, Settings and your apps stay intact."
      ;;
    max)
      log "Everything in Safe, plus aggressive debloat, backed-up stub"
      log "reversion, and screensaver cleanup."
      ;;
  esac
  if [ "$profile" = "max" ]; then
    if confirm "Also disable the Alexa stack? This kills voice search (\"Alexa, switch to HDMI 1\")."; then
      OPT_ALEXA=1
    else
      OPT_ALEXA=0
    fi
    if confirm "Park heavy 3rd-party apps that auto-start at boot? Auto-detected; they stay fully usable, they just will not spawn at boot."; then
      OPT_PARK=1
    else
      OPT_PARK=0
    fi
  fi
  if [ "$profile" != "homebridge" ]; then
    if confirm "Install HomeBridge (tiny ~10 KB bridge so Fire OS boots directly into your launcher)?"; then
      OPT_HOME_BRIDGE=1
    else
      OPT_HOME_BRIDGE=0
    fi
  fi
  if ! confirm "Apply the $profile profile to ${TARGET}? Everything is backed up first and rollback reverses it exactly."; then
    log "Cancelled — nothing was changed."
    return 0
  fi
  apply_profile "$profile"
}

interactive_bench() {
  device_card
  hdr "Benchmark & smoke test"
  log "1) Quick — functional smoke test only (no reboot)"
  log "2) Visual — quick + screenshot verification"
  log "3) Full  — quick + full benchmark (reboots the TV several times!)"
  local pick=""
  prompt_read pick "Choose" "1"
  case "$pick" in
    2) OPT_BENCH_MODE="quick"; OPT_VISUAL=1 ;;
    3)
      confirm "Full benchmark reboots the TV repeatedly. Continue?" || { log "Cancelled."; return 0; }
      OPT_BENCH_MODE="full"; OPT_VISUAL=0 ;;
    *) OPT_BENCH_MODE="quick"; OPT_VISUAL=0 ;;
  esac
  run_bench
}

run_bench() {
  resolve_target
  require_python3
  local devdir logdir
  devdir="$(backup_dir)"
  logdir="$devdir/logs"
  mkdir -p "$logdir"
  log "output dir: $devdir"

  hdr "Smoke test"
  if smoke_test; then
    log "Smoke test: PASS"
  else
    warn "Smoke test: FAILURES (see $logdir/smoke-*.txt)"
  fi

  if [ "$OPT_VISUAL" = "1" ]; then
    hdr "Visual check (screenshots)"
    local shots="$logdir/screenshots"
    if bash "$REPO_ROOT/bench/visual_check.sh" "$TARGET" "$shots"; then
      log "Visual check: PASS"
    else
      warn "Visual check: FAILED (see $shots/visual_check.log)"
    fi
  fi

  if [ "$OPT_BENCH_MODE" = "full" ]; then
    hdr "Full benchmark (reboots the device!)"
    warn "This reboots the Fire TV several times and takes minutes."
    python3 "$REPO_ROOT/bench/benchmark.py" --target "$TARGET" \
      --out "$devdir/benchmark-full.json" --label "firetv-plus-full"
  elif [ "$OPT_BENCH_MODE" = "quick" ]; then
    hdr "Quick benchmark (current boot, no reboot)"
    python3 "$REPO_ROOT/bench/benchmark.py" --target "$TARGET" --skip-reboot --reboots 0 \
      --out "$devdir/benchmark-quick.json" --label "firetv-plus-quick" \
      || warn "quick benchmark did not finish cleanly (see output above)"
  fi
}

run_doctor() {
  hdr "FireTV+ doctor"
  local ok=1
  if command -v "$ADB_BIN" >/dev/null 2>&1; then
    log "adb        : $(command -v "$ADB_BIN") ($("$ADB_BIN" version 2>/dev/null | head -1))"
  else
    warn "adb        : NOT FOUND"
    print_adb_install_help
    ok=0
  fi
  if command -v python3 >/dev/null 2>&1; then
    log "python3    : $(python3 --version 2>&1)"
  else
    warn "python3    : NOT FOUND (needed for LAN scan + manifest)"
    ok=0
  fi
  for f in homebridge/dist/homebridge.apk bench/benchmark.py bench/visual_check.sh bench/check_screenshots.py; do
    if [ -f "$REPO_ROOT/$f" ]; then
      log "file       : $f OK"
    else
      warn "file       : $f MISSING"
      ok=0
    fi
  done
  if [ -n "${TARGET:-}" ]; then
    if ensure_connected; then
      device_card
    else
      ok=0
    fi
  else
    log "devices    : (pass --target <ip> for a device card)"
    "$ADB_BIN" devices 2>/dev/null | sed 's/^/              /' || true
  fi
  [ "$ok" = "1" ] && log "doctor: all good" || warn "doctor: problems above"
  [ "$ok" = "1" ]
}

interactive_menu() {
  require_adb
  require_python3
  log ""
  log "  FireTV+ — boot your Fire TV straight into YOUR launcher, fast."
  if ! choose_target_interactive; then
    warn "No device selected — exiting."
    exit 1
  fi
  device_card
  while true; do
    hdr "What should FireTV+ do?"
    log "  1) Safe Boost (recommended)"
    log "  2) Max Performance"
    log "  3) HomeBridge only (zero Amazon Home on boot)"
    log "  4) Benchmark & smoke test"
    log "  5) Full 1-click rollback"
    log "  0) Exit"
    local pick=""
    prompt_read pick "Choose" "1"
    case "$pick" in
      1) interactive_apply safe ;;
      2) interactive_apply max ;;
      3) interactive_apply homebridge ;;
      4) interactive_bench ;;
      5)
        device_card
        if confirm "Roll back ${TARGET} to its exact pre-FireTV+ state? (backups are in backups/$(device_key)/)"; then
          OPT_DRY_RUN=0
          rollback_profile
        else
          log "Cancelled — nothing was changed."
        fi
        ;;
      0) log "Bye."; return 0 ;;
      *) warn "Unknown choice: $pick" ;;
    esac
    # apply/rollback tee their output in a subshell; keep looping in the menu.
  done
}

main() {
  local cmd="${1:-}"
  case "$cmd" in
    "" )
      interactive_menu ;;
    -h|--help|help)
      usage ;;
    apply)
      shift
      while [ "$#" -gt 0 ]; do
        case "$1" in
          --profile) shift; OPT_PROFILE="${1:-safe}" ;;
          --target)  shift; TARGET="${1:-}" ;;
          --no-homebridge) OPT_HOME_BRIDGE=0 ;;
          --homebridge)    OPT_HOME_BRIDGE=1 ;;
          --alexa)         OPT_ALEXA=1 ;;
          --no-alexa)      OPT_ALEXA=0 ;;
          --park)          OPT_PARK=1 ;;
          --no-park)       OPT_PARK=0 ;;
          --yes|-y)        ASSUME_YES=1 ;;
          *) die "unknown apply option: $1 (see --help)" ;;
        esac
        shift
      done
      case "$OPT_PROFILE" in
        safe|max|homebridge) : ;;
        *) die "--profile must be safe, max or homebridge (got: $OPT_PROFILE)" ;;
      esac
      require_adb
      if [ -n "$TARGET" ]; then
        case "$TARGET" in *:*) : ;; *) TARGET="$TARGET:5555" ;; esac
      fi
      if [ "$OPT_PROFILE" = "max" ] && [ "$OPT_ALEXA" = "1" ] && [ "$ASSUME_YES" != "1" ]; then
        confirm "Disable the Alexa stack? This kills voice search." \
          || { log "Cancelled — nothing was changed."; exit 0; }
      fi
      apply_profile "$OPT_PROFILE"
      ;;
    rollback)
      shift
      while [ "$#" -gt 0 ]; do
        case "$1" in
          --target) shift; TARGET="${1:-}" ;;
          --dry-run|-n) OPT_DRY_RUN=1 ;;
          --yes|-y) ASSUME_YES=1 ;;
          *) die "unknown rollback option: $1 (see --help)" ;;
        esac
        shift
      done
      require_adb
      if [ -n "$TARGET" ]; then
        case "$TARGET" in *:*) : ;; *) TARGET="$TARGET:5555" ;; esac
      fi
      rollback_profile
      ;;
    bench)
      shift
      while [ "$#" -gt 0 ]; do
        case "$1" in
          --target) shift; TARGET="${1:-}" ;;
          --quick) OPT_BENCH_MODE="quick" ;;
          --full)  OPT_BENCH_MODE="full" ;;
          --visual) OPT_VISUAL=1 ;;
          --yes|-y) ASSUME_YES=1 ;;
          *) die "unknown bench option: $1 (see --help)" ;;
        esac
        shift
      done
      require_adb
      if [ -n "$TARGET" ]; then
        case "$TARGET" in *:*) : ;; *) TARGET="$TARGET:5555" ;; esac
      fi
      run_bench
      ;;
    doctor)
      shift
      while [ "$#" -gt 0 ]; do
        case "$1" in
          --target) shift; TARGET="${1:-}" ;;
          *) die "unknown doctor option: $1 (see --help)" ;;
        esac
        shift
      done
      if [ -n "${TARGET:-}" ]; then
        case "$TARGET" in *:*) : ;; *) TARGET="$TARGET:5555" ;; esac
      fi
      run_doctor
      ;;
    *)
      warn "unknown command: $cmd"
      usage
      exit 2 ;;
  esac
}

main "$@"
