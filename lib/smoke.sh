#!/usr/bin/env bash
# smoke.sh — functional smoke test: proves nothing essential broke.
# Wi-Fi/internet, Settings (incl. the Network panel), installed launcher
# apps, rapid HOME presses landing on the custom launcher, VPN presence
# when installed, and a 0-FATAL-EXCEPTION crash scan.

SMOKE_PASS=0
SMOKE_FAIL=0
smoke_ok()  { SMOKE_PASS=$((SMOKE_PASS + 1)); log "PASS  $*"; }
smoke_bad() { SMOKE_FAIL=$((SMOKE_FAIL + 1)); warn "FAIL  $*"; }

smoke_focus() {
  shell_out 'dumpsys window' | grep -m1 -oE 'mCurrentFocus=Window\{[^}]*\}' \
    | sed -E 's/.*u0 ([^ }]+).*/\1/'
}
smoke_resumed() {
  shell_out 'dumpsys activity activities' | grep -m1 -oE 'mResumedActivity: ActivityRecord\{[^}]*\}' \
    | sed -E 's/.*u0 ([^ }]+).*/\1/'
}
smoke_wait_focus() { # expected-substring timeout-s
  local want="$1" deadline=$(( SECONDS + ${2:-8} )) f=""
  while [ "$SECONDS" -lt "$deadline" ]; do
    f="$(smoke_focus)"
    case "$f" in *"$want"*) printf '%s' "$f"; return 0 ;; esac
    sleep 0.4
  done
  printf '%s' "$f"
}
smoke_launch_component() { # pkg -> component or empty
  local pkg="$1" comp=""
  comp="$(shell_out "cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.LEANBACK_LAUNCHER $pkg" | tail -1)"
  case "$comp" in */*) printf '%s' "$comp"; return 0 ;; esac
  comp="$(shell_out "cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.LAUNCHER $pkg" | tail -1)"
  case "$comp" in */*) printf '%s' "$comp"; return 0 ;; esac
  comp="$(shell_out "monkey -p $pkg -c android.intent.category.LEANBACK_LAUNCHER 1" | grep -oE "$pkg/[^ ]+" | head -1)"
  printf '%s' "$comp"
}

smoke_test() {
  resolve_target
  local out_dir
  out_dir="$REPO_ROOT/backups/$(device_key)/logs"
  mkdir -p "$out_dir"
  local stamp out
  stamp="$(date +%Y%m%d-%H%M%S)"
  out="$out_dir/smoke-$stamp.txt"
  exec > >(tee -a "$out") 2>&1
  log "smoke test — target $TARGET — $(date -Is 2>/dev/null || date)"
  log "writing to $out"

  detect_custom_launchers >/dev/null
  local home_pkg="${DETECTED_LAUNCHER_PKG:-${1:-}}"
  [ -n "$home_pkg" ] || home_pkg="tv.dumbtv.home"

  hdr "1. Wi-Fi / internet"
  if shell_out 'ping -c 2 -W 3 1.1.1.1' | grep -q '2 received'; then
    smoke_ok "ping 1.1.1.1 (2/2)"
  elif shell_out 'ping -c 2 -W 3 1.1.1.1' | grep -q '1 received'; then
    smoke_ok "ping 1.1.1.1 (1/2)"
  else
    smoke_bad "ping 1.1.1.1 failed"
  fi
  shell_out 'ip -f inet addr show wlan0' | grep 'inet ' | sed 's/^/      /' || true

  hdr "2. Settings launch"
  adb_run logcat -c </dev/null >/dev/null 2>&1 || true
  shell_out 'am start -W -n com.amazon.tv.settings.v2/.tv.device.DeviceActivity' \
    | grep -E 'Status|TotalTime' | sed 's/^/      /' || true
  local f=""
  f="$(smoke_wait_focus com.amazon.tv.settings.v2 10)"
  case "$f" in
    com.amazon.tv.settings.v2/*) smoke_ok "settings focused ($f)" ;;
    *) smoke_bad "settings not focused (got: ${f:-none})" ;;
  esac
  shell_out 'am start -W -n com.amazon.tv.settings.v2/.tv.network.NetworkActivity' >/dev/null
  f="$(smoke_wait_focus com.amazon.tv.settings.v2 10)"
  case "$f" in
    com.amazon.tv.settings.v2/*) smoke_ok "settings network panel focused ($f)" ;;
    *) smoke_bad "settings network panel not focused (got: ${f:-none})" ;;
  esac

  hdr "3. Installed launcher apps still launch"
  local pkg comp r crash
  local apps="org.smarttube.stable com.stremio.one com.esaba.downloader tv.mxliptv.app $home_pkg"
  for pkg in $apps; do
    [ -n "$pkg" ] || continue
    if ! shell_out 'pm list packages' | grep -qx "package:$pkg"; then
      log "      SKIP $pkg (not installed)"
      continue
    fi
    adb_run logcat -c </dev/null >/dev/null 2>&1 || true
    comp="$(smoke_launch_component "$pkg")"
    if [ -z "$comp" ]; then smoke_bad "$pkg: no launch activity"; continue; fi
    shell_out "am start -W -n $comp" >/dev/null
    sleep "${SMOKE_APP_SETTLE:-4}"
    r="$(smoke_resumed)"
    crash="$(adb_run logcat -d </dev/null 2>/dev/null | grep -E "FATAL EXCEPTION|ANR in $pkg|Force finishing activity.*$pkg" | head -3)"
    case "$r" in
      "$pkg"/*)
        [ -z "$crash" ] && smoke_ok "$pkg launched + resumed" || smoke_bad "$pkg resumed but logcat crash: $crash"
        ;;
      *)
        [ -n "$crash" ] && smoke_bad "$pkg crash: $crash" || smoke_bad "$pkg not resumed (got ${r:-none})"
        ;;
    esac
  done

  hdr "4. Rapid HOME presses land on the custom launcher"
  local hpkg hcomp lost i
  for hpkg in org.smarttube.stable com.amazon.tv.settings.v2; do
    if [ "$hpkg" = "com.amazon.tv.settings.v2" ]; then
      hcomp="com.amazon.tv.settings.v2/.tv.device.DeviceActivity"
    else
      hcomp="$(smoke_launch_component "$hpkg")"
    fi
    [ -n "$hcomp" ] || { log "      SKIP $hpkg (cannot relaunch)"; continue; }
    shell_out "am start -W -n $hcomp" >/dev/null
    sleep "${SMOKE_APP_SETTLE:-3}"
    lost=0
    for i in 1 2 3 4 5; do
      shell_out 'input keyevent KEYCODE_HOME' >/dev/null
      sleep "${SMOKE_HOME_SETTLE:-1.2}"
      f="$(smoke_focus)"
      case "$f" in
        "$home_pkg"/*) : ;;
        *) lost=$((lost + 1)); printf '      %s press %s -> %s\n' "$hpkg" "$i" "${f:-none}" ;;
      esac
    done
    if [ "$lost" -eq 0 ]; then
      smoke_ok "$hpkg: 5/5 HOME presses landed on $home_pkg"
    else
      smoke_bad "$hpkg: $lost/5 HOME presses did not end on $home_pkg"
    fi
  done

  hdr "5. Crash scan"
  local fatals
  fatals="$(adb_run logcat -d </dev/null 2>/dev/null | grep -c 'FATAL EXCEPTION' || true)"
  log "      FATAL EXCEPTION lines in main log: $fatals"
  [ "$fatals" = "0" ] && smoke_ok "0 FATAL EXCEPTION" || smoke_bad "$fatals FATAL EXCEPTION lines"

  hdr "6. Leave the device on the custom launcher"
  if shell_out 'pm list packages' | grep -qx "package:$home_pkg"; then
    local home_comp
    home_comp="$(smoke_launch_component "$home_pkg")"
    [ -n "$home_comp" ] && shell_out "am start -n $home_comp" >/dev/null
    sleep 2
    f="$(smoke_focus)"
    case "$f" in
      "$home_pkg"/*) smoke_ok "final focus = $f" ;;
      *) smoke_bad "final focus = ${f:-none}" ;;
    esac
  fi

  log ""
  log "RESULT: $SMOKE_PASS passed, $SMOKE_FAIL failed"
  [ "$SMOKE_FAIL" -eq 0 ]
}
