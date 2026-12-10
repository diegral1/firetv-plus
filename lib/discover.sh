#!/usr/bin/env bash
# shellcheck disable=SC2034  # DETECTED_LAUNCHER_* are read by apply/smoke libs
# discover.sh — Fire TV auto-discovery and the onboarding wizard.
# Checks already-connected devices, offers a fast parallel LAN scan on
# port 5555, verifies ro.product.model (AFT*), allows manual IP entry,
# and prints a crisp device card.

# Serials currently reported by `adb devices` (one per line).
connected_serials() {
  "$ADB_BIN" devices 2>/dev/null | tail -n +2 | awk 'NF>=2 && $1!="" {print $1"\t"$2}'
}

# Best-effort local IPv4 (for the subnet guess), or empty.
local_ipv4() {
  local ip=""
  ip="$(ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -1)"
  [ -n "$ip" ] || ip="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)"
  [ -n "$ip" ] || ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
  [ -n "$ip" ] || ip="$(ifconfig 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | grep -v '^127\.' | head -1)"
  printf '%s' "$ip"
}

# Parallel LAN scan of the local /24 on TCP 5555 (python3 stdlib threads).
# Prints candidate "ip:5555" lines. Fast: ~254 connects with a short timeout.
lan_scan_candidates() {
  require_python3
  local base_ip
  base_ip="$(local_ipv4)"
  [ -n "$base_ip" ] || { warn "could not determine the local subnet (tried ip/ifconfig/hostname)"; return 1; }
  log "Scanning ${base_ip%.*}.0/24 on port 5555 ..."
  python3 - "$base_ip" <<'PY'
import concurrent.futures, socket, sys

base = sys.argv[1].rsplit(".", 1)[0]

def probe(i):
    ip = "%s.%d" % (base, i)
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(0.35)
    try:
        if s.connect_ex((ip, 5555)) == 0:
            return ip + ":5555"
    except OSError:
        pass
    finally:
        s.close()
    return None

with concurrent.futures.ThreadPoolExecutor(max_workers=128) as ex:
    for hit in ex.map(probe, range(1, 255)):
        if hit:
            print(hit, flush=True)
PY
}

# Verify a serial really is a Fire TV (ro.product.model AFT*).
# Connects first for TCP targets. Returns 0 when verified.
verify_firetv() {
  local serial="$1" model=""
  case "$serial" in
    *:*)
      if [ -n "$TARGET" ] && [ "$TARGET" = "$serial" ]; then :;
      elif ! "$ADB_BIN" connect "$serial" >/dev/null 2>&1; then return 1; fi
      ;;
  esac
  model="$("$ADB_BIN" -s "$serial" shell getprop ro.product.model </dev/null 2>/dev/null | tr -d '\r' | head -1)"
  is_firetv_model "$model"
}

# Custom (non-Amazon) HOME launchers on the current TARGET.
# Sets DETECTED_LAUNCHER_PKG / DETECTED_LAUNCHER_COMPONENT to the first hit.
detect_custom_launchers() {
  local home out=""
  home="$(shell_out 'cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.HOME')"
  DETECTED_LAUNCHER_PKG=""
  DETECTED_LAUNCHER_COMPONENT=""
  out="$(printf '%s\n' "$home" | awk '/\// {print $NF}' \
    | grep -v '^com\.amazon\.tv\.launcher/' \
    | grep -v '^com\.amazon\.firehomestarter/' \
    | grep -v '^com\.amazon\.tv\.settings\.v2/' \
    | grep -v '^tv\.dumbtv\.homebridge/' || true)"
  if [ -n "$out" ]; then
    DETECTED_LAUNCHER_COMPONENT="$(printf '%s\n' "$out" | head -1)"
    DETECTED_LAUNCHER_PKG="${DETECTED_LAUNCHER_COMPONENT%%/*}"
  fi
  printf '%s\n' "$out"
}

# Crisp device card for the current TARGET.
device_card() {
  local model device osver sdk fp ram free
  model="$(getprop ro.product.model)"
  device="$(getprop ro.product.device)"
  osver="$(getprop ro.build.version.release)"
  sdk="$(getprop ro.build.version.sdk)"
  fp="$(getprop ro.build.fingerprint)"
  ram="$(shell_out 'cat /proc/meminfo' | sed -n 's/^MemTotal:[[:space:]]*\([0-9]*\) kB.*/\1 MB-total=\1KB/p' | head -1)"
  if [ -n "$ram" ]; then ram="$(printf '%s' "$ram" | sed 's/ MB-total=.*//')"; fi
  free="$(shell_out 'df /data' | awk 'NR==2 {print $4" free ("$2" total)"}')"
  hdr "Device"
  log "  Target      : ${TARGET:-usb}"
  log "  Model       : ${model:-?} (${device:-?})"
  log "  Android     : ${osver:-?} (API ${sdk:-?})"
  [ -n "$fp" ] && log "  Build       : $fp"
  if [ -n "$ram" ]; then
    local mb=$(( ${ram% *} / 1024 ))
    log "  RAM         : ${mb} MB"
  fi
  [ -n "$free" ] && log "  /data       : $free"
  local custom=""
  custom="$(detect_custom_launchers)"
  if [ -n "$custom" ]; then
    log "  Custom HOME : $(printf '%s' "$custom" | tr '\n' ' ')"
  else
    log "  Custom HOME : none detected (install a launcher.app, or install HomeBridge later)"
  fi
  if shell_out 'pm list packages' | grep -qx "package:$BRIDGE_PKG"; then
    log "  HomeBridge  : installed ($BRIDGE_PKG)"
  else
    log "  HomeBridge  : not installed"
  fi
}

# Interactive target picker: connected devices first, then LAN scan,
# then manual entry. Sets TARGET and verifies AFT*.
choose_target_interactive() {
  require_adb
  local serials="" state="" serial model pick="" manual=""
  serials="$(connected_serials)"
  if [ -n "$serials" ]; then
    hdr "Connected devices"
    local i=0
    local -a devs=()
    while IFS=$'\t' read -r serial state; do
      [ -n "$serial" ] || continue
      i=$((i + 1))
      devs+=("$serial")
      model="$("$ADB_BIN" -s "$serial" shell getprop ro.product.model </dev/null 2>/dev/null | tr -d '\r' | head -1)"
      printf '  %d) %s  [%s]%s\n' "$i" "$serial" "$state" "$([ -n "$model" ] && printf '  %s' "$model")"
    done <<EOF
$serials
EOF
    printf '  s) Scan my network for Fire TVs on port 5555\n'
    printf '  m) Enter an IP manually\n'
    printf '  0) Cancel\n'
    prompt_read pick "Choose a device" ""
    case "$pick" in
      ''|0) return 1 ;;
      s|S) : ;;
      m|M)
        prompt_read manual "Fire TV IP (port 5555 is assumed)" ""
        [ -n "$manual" ] || return 1
        case "$manual" in *:*) TARGET="$manual" ;; *) TARGET="$manual:5555" ;; esac
        ;;
      *[!0-9]*)
        warn "not a valid choice: $pick"
        return 1 ;;
      *)
        if [ "$pick" -ge 1 ] 2>/dev/null && [ "$pick" -le "${#devs[@]}" ]; then
          TARGET="${devs[$((pick - 1))]}"
        else
          warn "choice out of range: $pick"
          return 1
        fi
        ;;
    esac
  fi

  if [ -z "${TARGET:-}" ]; then
    # LAN scan path (also the fallback when nothing answered yet)
    hdr "Network scan"
    local candidates="" c verified=""
    candidates="$(lan_scan_candidates || true)"
    for c in $candidates; do
      if verify_firetv "$c"; then
        printf '  found Fire TV: %s\n' "$c"
        verified="$verified $c"
      fi
    done
    if [ -n "$verified" ]; then
      # shellcheck disable=SC2086
      set -- $verified
      if [ "$#" -eq 1 ]; then
        TARGET="$1"
      else
        prompt_read pick "Choose a Fire TV (number)" "1"
        eval "TARGET=\${$pick:-$1}"
      fi
    else
      warn "no Fire TV answered on the LAN scan."
      prompt_read manual "Enter the Fire TV IP manually (blank = cancel)" ""
      [ -n "$manual" ] || return 1
      case "$manual" in *:*) TARGET="$manual" ;; *) TARGET="$manual:5555" ;; esac
    fi
  fi

  case "$TARGET" in
    *:*)
      "$ADB_BIN" connect "$TARGET" >/dev/null 2>&1 || true
      ;;
  esac
  ensure_connected || return 1
  local m
  m="$(getprop ro.product.model)"
  if is_firetv_model "$m"; then
    log "Verified Fire TV: $m at $TARGET"
  else
    warn "target answered but ro.product.model is '${m:-empty}' (expected AFT*). Continuing anyway."
  fi
  return 0
}

# Non-interactive target resolution: TARGET must be preset and verified.
resolve_target() {
  [ -n "${TARGET:-}" ] || die "no --target given. Usage: firetv-plus.sh apply --profile safe --target <ip>"
  ensure_connected || exit 1
  local m
  m="$(getprop ro.product.model)"
  is_firetv_model "$m" || warn "ro.product.model is '${m:-empty}' (expected AFT*); continuing anyway."
  return 0
}
