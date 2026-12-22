#!/usr/bin/env bash
# apply.sh — FireTV+ apply engine (Safe / Max / HomeBridge-only profiles).
#
# Everything is idempotent, journaled to backups/<device>/journal.tsv and
# merged into backups/<device>/manifest.json so rollback.sh can reverse
# 100% of it. A first-time-only state snapshot (settings lists, package
# lists) is kept in backups/<device>/state/ and never overwritten.
#
# Globals set by the entrypoint before calling apply_profile():
#   TARGET, ASSUME_YES, OPT_PROFILE, OPT_HOME_BRIDGE (0/1),
#   OPT_ALEXA (0/1), OPT_PARK (0/1)

APPLY_LOG=""
JOURNAL=""
MANIFEST=""
WORK_DIR=""
BACKUP_DIR_CUR=""

journal() { # kind name before after note
  printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "${5:-}" >> "$JOURNAL"
}
journal_has() {
  awk -F'\t' -v k="$1" -v n="$2" '$1==k && $2==n {f=1} END {exit !f}' "$JOURNAL" 2>/dev/null
}

pkg_state() { # enabled | disabled | absent (working sets, kept current)
  local p="$1"
  grep -qxF "$p" "$WORK_DIR/pkg_disabled_now" && { echo disabled; return; }
  grep -qxF "$p" "$WORK_DIR/pkg_enabled_now" && { echo enabled; return; }
  echo absent
}

get_setting() { shell_out "settings get $1 $2" | head -1; }

set_setting() { # namespace key value
  local ns="$1" key="$2" val="$3" before now
  before="$(get_setting "$ns" "$key")"
  [ -z "$before" ] && before="null"
  if [ "$before" = "$val" ]; then
    log "= $ns/$key already '$val' (no change)"
    return 0
  fi
  run "settings put $ns $key $val"
  now="$(get_setting "$ns" "$key")"
  # Fire OS 6 quirk: settings put on secure can return 0 yet drop the write.
  if [ "$now" != "$val" ] && [ "$ns" = "secure" ]; then
    warn "secure write did not stick, retrying via content insert: $key"
    run "content insert --uri content://settings/secure --bind name:s:$key --bind value:s:$val"
    now="$(get_setting "$ns" "$key")"
  fi
  if [ "$now" = "$val" ]; then
    journal setting "$ns/$key" "$before" "$val" "verified"
  else
    warn "$ns/$key did not stick (still '$now')"
    journal setting "$ns/$key" "$before" "$now" "FAILED-verify"
  fi
}

disable_package() { # package tier-label
  local p="$1" tier="$2" state
  if is_do_not_touch "$p"; then
    warn "refusing to disable protected/allowlisted package: $p"
    journal package "$p" "enabled" "unchanged" "$tier-refused-protected"
    return 1
  fi
  state="$(pkg_state "$p")"
  case "$state" in
    disabled) log "= $p already disabled"; return 0 ;;
    absent)   log "= $p not installed, skipping"; return 0 ;;
  esac
  journal_has package "$p" && { log "= $p already handled this run"; return 0; }
  run "pm disable-user --user 0 $p"
  if printf '%s' "$LAST_OUT" | grep -q "new state: disabled" && \
     ! printf '%s' "$LAST_OUT" | grep -qi "error\|exception"; then
    journal package "$p" "enabled" "disabled-user" "$tier"
    grep -vxF "$p" "$WORK_DIR/pkg_enabled_now" > "$WORK_DIR/pkg_enabled_now.tmp" || true
    mv "$WORK_DIR/pkg_enabled_now.tmp" "$WORK_DIR/pkg_enabled_now"
    echo "$p" >> "$WORK_DIR/pkg_disabled_now"
  else
    warn "could not disable $p"
    journal package "$p" "enabled" "unchanged" "$tier-FAILED"
  fi
  return 0
}

component_is_disabled() { # pkg full.class.Name
  shell_out "dumpsys package $1" | awk -v want="$2" '
      /^      disabledComponents:/ { inlist = 1; next }
      inlist && /^      [A-Za-z]/   { inlist = 0 }
      inlist && index($0, want)    { found = 1 }
      END { exit !found }
    '
}

disable_component() { # pkg/cls
  local c="$1" pkg="${1%%/*}" cls="${1#*/}"
  if is_protected "$pkg"; then warn "refusing component on protected package: $c"; return 1; fi
  pkg_state "$pkg" | grep -q absent && { log "= $pkg not installed, skipping $c"; return 0; }
  journal_has component "$c" && { log "= $c already handled this run"; return 0; }
  case "$cls" in .*) cls="$pkg$cls" ;; esac
  if component_is_disabled "$pkg" "$cls"; then log "= $c already disabled"; return 0; fi
  run "pm disable-user --user 0 $c"
  if printf '%s' "$LAST_OUT" | grep -q "new state: disabled" && \
     ! printf '%s' "$LAST_OUT" | grep -qi "error\|exception"; then
    journal component "$c" "enabled" "disabled-user" "boot-receiver"
  else
    warn "could not disable component $c"
    journal component "$c" "enabled" "unchanged" "boot-receiver-FAILED"
  fi
}

appop_get() { # pkg op -> allow|ignore|deny|default
  local out
  out="$(shell_out "appops get $1 $2" | head -1)"
  out="$(printf '%s' "$out" | sed -n 's/^[A-Z_0-9]*: *\([a-z]*\).*/\1/p')"
  [ -z "$out" ] && out="default"
  printf '%s' "$out"
}

appop_set() { # pkg op mode
  local pkg="$1" op="$2" mode="$3" before
  before="$(appop_get "$pkg" "$op")"
  if [ "$before" = "$mode" ]; then
    log "= appops $pkg $op already $mode"
    return 0
  fi
  run "appops set $pkg $op $mode"
  if printf '%s' "$LAST_OUT" | grep -qi "error\|exception"; then
    warn "appops $pkg $op $mode failed"
    return 1
  fi
  journal appop "$pkg|$op" "$before" "$mode" ""
}

compile_filter() { # package
  shell_out "dumpsys package $1" | grep -m1 'compilation_filter=' \
    | sed 's/.*compilation_filter=\([^,]*\).*/\1/'
}

compile_package() { # package mode
  local p="$1" mode="${2:-speed-profile}" before
  if pkg_state "$p" | grep -q absent; then log "= $p not installed, skipping compile"; return 0; fi
  before="$(compile_filter "$p")"
  [ -z "$before" ] && before="unknown"
  if [ "$before" = "$mode" ]; then
    log "= $p already compiled with filter '$mode'"
    return 0
  fi
  journal_has dexopt "$p" && { log "= $p already compiled this run"; return 0; }
  run "cmd package compile -m $mode -f $p"
  if printf '%s' "$LAST_OUT" | grep -qi "error\|exception\|failure"; then
    warn "compile failed for $p (continuing)"
    journal dexopt "$p" "$before" "$mode" "FAILED"
    return 1
  fi
  journal dexopt "$p" "$before" "$mode" ""
}

# --- stub reversion (Max) ---------------------------------------------------
# For each currently-disabled candidate whose APK lives in /data/app:
# pull it to backups/<device>/stub_updates/<pkg>.apk, record SHA-256,
# only then `pm uninstall` (reverts to the /system "-stub"), then re-assert
# the disabled-user state. Any pull failure aborts that package's revert.
stub_revert_candidates() {
  local p path stub_dir
  stub_dir="$BACKUP_DIR_CUR/stub_updates"
  mkdir -p "$stub_dir"
  for p in "${STUB_CANDIDATES[@]}"; do
    if pkg_state "$p" | grep -vq disabled; then
      log "= stub: $p is $(pkg_state "$p"), only disabled bloat is reverted — skipping"
      continue
    fi
    path="$(shell_out "pm path $p" | head -1 | sed 's/^package://')"
    case "$path" in
      /data/app/*) : ;;
      *) log "= stub: $p has no /data/app APK (${path:-none}) — nothing to revert"; continue ;;
    esac
    local local_apk="$stub_dir/$p.apk" sha
    if [ -s "$local_apk" ]; then
      sha="$(sha256sum "$local_apk" | awk '{print $1}')"
      log "= stub: $p already backed up (sha256 $sha) — reusing local copy"
    else
      run_host pull "$path" "$local_apk"
      if [ ! -s "$local_apk" ]; then
        warn "stub: pull failed for $p — NOT reverting it"
        continue
      fi
      sha="$(sha256sum "$local_apk" | awk '{print $1}')"
      printf '%s  %s\n' "$sha" "$p.apk" >> "$stub_dir/SHA256SUMS.txt"
      log "stub: backed up $p (sha256 $sha, $(stat -c %s "$local_apk" 2>/dev/null || echo '?') bytes)"
    fi
    run "pm uninstall $p"
    if printf '%s' "$LAST_OUT" | grep -qi "error\|exception\|failure"; then
      warn "stub: pm uninstall failed for $p (backup kept at $local_apk)"
      journal stub "$p" "data:$path" "unchanged" "sha256=$sha backup=$local_apk FAILED"
      continue
    fi
    # Re-assert disabled-user on the stub that remains.
    run "pm disable-user --user 0 $p"
    journal stub "$p" "data:$path" "system-stub" \
      "sha256=$sha backup=${local_apk#$REPO_ROOT/}"
  done
}

# --- parking (Max, opt-in) --------------------------------------------------
# Auto-detect heavy 3rd-party apps that register a BOOT_COMPLETED receiver
# and park them with `am force-stop` (persistent stopped state until first
# manual launch). The detected launcher, HomeBridge, Settings and the VPN
# filter are never parked. Caller confirms before this runs.
park_boot_apps() {
  local p
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    is_do_not_touch "$p" && continue
    shell_out "dumpsys package $p" | grep -qi 'BOOT_COMPLETED' || continue
    journal_has park "$p" && continue
    if shell_out "dumpsys package $p" | grep -m1 'User 0:' | grep -q 'stopped=true'; then
      log "= $p already parked (force-stopped)"
      continue
    fi
    run "am force-stop $p"
    journal park "$p" "running" "force-stopped" "pre-boot-hygiene"
  done < "$WORK_DIR/pkg_3p"
}

# --- HomeBridge -------------------------------------------------------------
install_homebridge() {
  local apk="$REPO_ROOT/homebridge/dist/homebridge.apk"
  [ -f "$apk" ] || { warn "HomeBridge APK not found: $apk — skipping (rebuild: homebridge/build.sh)"; return 1; }
  local sha vc
  sha="$(sha256sum "$apk" | awk '{print $1}')"
  vc="$(shell_out "dumpsys package $BRIDGE_PKG" | grep -m1 -o 'versionCode=[0-9]*' | cut -d= -f2)"
  if [ "${vc:-0}" = "7" ]; then
    log "= HomeBridge v7 already installed (sha256 $sha)"
  else
    run_host install -r -g "$apk"
    if printf '%s' "$LAST_OUT" | grep -q "Success"; then
      journal install "$BRIDGE_PKG" "absent-or-older" "installed" "sha256=$sha"
      pkg_state "$BRIDGE_PKG" | grep -q enabled || echo "$BRIDGE_PKG" >> "$WORK_DIR/pkg_enabled_now"
    else
      warn "HomeBridge install failed: $LAST_OUT"
      journal install "$BRIDGE_PKG" "absent-or-older" "install-FAILED" "sha256=$sha"
      return 1
    fi
    compile_package "$BRIDGE_PKG" speed
  fi
  # Always re-assert WRITE_SECURE_SETTINGS so bootanim.real_home_ready can be
  # written by the bridge (fresh installs and already-v7 devices alike).
  run "pm grant $BRIDGE_PKG android.permission.WRITE_SECURE_SETTINGS"
  if printf '%s' "$LAST_OUT" | grep -qi "error\|exception\|failure"; then
    warn "could not grant WRITE_SECURE_SETTINGS to $BRIDGE_PKG: $LAST_OUT"
  else
    log "= granted WRITE_SECURE_SETTINGS to $BRIDGE_PKG"
  fi
  # Clear the stopped state so boot broadcasts are delivered after the next
  # reboot. NOTE: this launches the bridge once -> the TV switches to your
  # custom launcher right now.
  if pkg_state "$BRIDGE_PKG" | grep -q enabled; then
    log "(launching HomeBridge once to clear its stopped state — the TV switches to your launcher now)"
    run "am start -n $BRIDGE_COMPONENT"
  fi
}

# --- manifest writer --------------------------------------------------------
write_manifest() {
  python3 - "$JOURNAL" "$MANIFEST" "$TARGET" "${OPT_PROFILE:-safe}" \
            "${DETECTED_LAUNCHER_PKG:-}" "${DETECTED_LAUNCHER_COMPONENT:-}" <<'PY'
import json, os, sys, time

journal, out, target, profile, lpkg, lcomp = sys.argv[1:7]

def ok(note):
    return not (note or "").endswith("FAILED") and "FAILED" not in (note or "")

new = {"settings": [], "packages_disabled": [], "components_disabled": [],
       "appops": [], "dexopt": [], "deviceidle_whitelist": [], "installed": [],
       "parked": [], "stub_reverts": [], "other": []}

with open(journal, encoding="utf-8", errors="replace") as fh:
    for line in fh:
        kind, name, before, after, note = \
            (line.rstrip("\n").split("\t") + ["", "", "", "", ""])[:5]
        if not kind:
            continue
        if kind == "setting":
            ns, _, key = name.partition("/")
            new["settings"].append({"namespace": ns, "key": key, "before": before,
                                     "after": after,
                                     "status": "applied" if ok(note) else "failed"})
        elif kind == "package":
            if after.startswith("disabled"):
                new["packages_disabled"].append({"package": name, "tier": note or "safe",
                                                  "before": before, "after": after})
            elif after != "unchanged":
                new["other"].append({"package": name, "result": after, "note": note})
        elif kind == "component":
            if after.startswith("disabled"):
                new["components_disabled"].append({"component": name, "before": before,
                                                    "after": after})
        elif kind == "appop":
            pkg, _, op = name.partition("|")
            new["appops"].append({"package": pkg, "op": op, "before": before, "after": after})
        elif kind == "dexopt":
            new["dexopt"].append({"package": name, "before": before, "after": after,
                                   "status": "applied" if ok(note) else "failed"})
        elif kind == "deviceidle":
            new["deviceidle_whitelist"].append(name)
        elif kind == "install":
            new["installed"].append({"package": name, "before": before, "after": after,
                                      "note": note})
        elif kind == "park":
            new["parked"].append({"package": name, "result": after, "note": note})
        elif kind == "stub":
            kv = dict((p.split("=", 1) + [""])[:2] for p in note.split() if "=" in p)
            new["stub_reverts"].append({"package": name, "before": before, "after": after,
                                         "sha256": kv.get("sha256", ""),
                                         "backup_path": kv.get("backup", "")})
        else:
            new["other"].append({"kind": kind, "name": name, "before": before,
                                  "after": after, "note": note})

old = {}
if os.path.exists(out):
    try:
        with open(out, encoding="utf-8") as fh:
            old = json.load(fh)
    except Exception:
        old = {}

def merge(old_list, new_list, keyfn):
    merged = {}
    for e in old_list or []:
        merged[keyfn(e)] = dict(e)
    for e in new_list:
        k = keyfn(e)
        if k in merged:  # keep the earliest "before": rollback must reach day-zero state
            prev = merged[k]
            cur = dict(prev)
            cur.update({kk: vv for kk, vv in e.items() if kk != "before"})
            cur["before"] = prev.get("before", e.get("before"))
            merged[k] = cur
        else:
            merged[k] = dict(e)
    return list(merged.values())

runs = old.get("runs", [])
runs = (runs if isinstance(runs, list) else []) + [{
    "profile": profile,
    "applied_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "target": target,
}]

doc = {
    "tool": "firetv-plus apply",
    "schema_version": 2,
    "profile_runs": runs,
    "first_applied_utc": old.get("first_applied_utc")
                          or time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "generated_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "target": target,
    "launcher": {"package": lpkg, "component": lcomp},
    "settings": merge(old.get("settings"), new["settings"],
                      lambda e: (e["namespace"], e["key"])),
    "packages_disabled": merge(old.get("packages_disabled"), new["packages_disabled"],
                                lambda e: e["package"]),
    "components_disabled": merge(old.get("components_disabled"), new["components_disabled"],
                                  lambda e: e["component"]),
    "appops": merge(old.get("appops"), new["appops"],
                    lambda e: (e["package"], e["op"])),
    "dexopt": merge(old.get("dexopt"), new["dexopt"], lambda e: e["package"]),
    "deviceidle_whitelist": sorted(set(old.get("deviceidle_whitelist", []))
                                    | set(new["deviceidle_whitelist"])),
    "installed": merge(old.get("installed"), new["installed"], lambda e: e["package"]),
    "parked": merge(old.get("parked"), new["parked"], lambda e: e["package"]),
    # only successful reverts are rollback steps; failed ones stay in "other" history
    "stub_reverts": merge(old.get("stub_reverts"),
                          [s for s in new["stub_reverts"] if s["after"] == "system-stub"],
                          lambda e: e["package"]),
    "other": (old.get("other") or []) + new["other"],
}
doc["counts"] = {k: len(doc.get(k) or []) for k in
                 ("settings", "packages_disabled", "components_disabled", "appops",
                  "dexopt", "deviceidle_whitelist", "installed", "parked", "stub_reverts")}

tmp = out + ".tmp"
with open(tmp, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=2)
    fh.write("\n")
os.replace(tmp, out)
print("manifest: " + out)
for k, v in doc["counts"].items():
    print("  %-22s %d" % (k, v))
PY
}

# --- main entry -------------------------------------------------------------
apply_profile() {
  local profile="$1"
  OPT_PROFILE="$profile"
  resolve_target

  BACKUP_DIR_CUR="$(backup_dir)"
  mkdir -p "$BACKUP_DIR_CUR/state" "$BACKUP_DIR_CUR/stub_updates" \
           "$BACKUP_DIR_CUR/logs" "$BACKUP_DIR_CUR/.work"
  WORK_DIR="$BACKUP_DIR_CUR/.work"
  JOURNAL="$BACKUP_DIR_CUR/journal.tsv"
  MANIFEST="$BACKUP_DIR_CUR/manifest.json"
  local stamp
  stamp="$(date +%Y%m%d-%H%M%S)"
  APPLY_LOG="$BACKUP_DIR_CUR/logs/apply-${profile}-${stamp}.log"
  : > "$APPLY_LOG"
  exec > >(tee -a "$APPLY_LOG") 2>&1

  hdr "FireTV+ apply — profile: $profile — target: $TARGET"
  log "backup dir: $BACKUP_DIR_CUR"
  log "log: $APPLY_LOG"

  # Working sets (live snapshot of package states).
  shell_out 'pm list packages -e' | sed 's/^package://' | sort -u > "$WORK_DIR/pkg_enabled_now"
  shell_out 'pm list packages -d' | sed 's/^package://' | sort -u > "$WORK_DIR/pkg_disabled_now"
  shell_out 'pm list packages -3' | sed 's/^package://' | sort -u > "$WORK_DIR/pkg_3p"
  local enabled_count
  enabled_count="$(wc -l < "$WORK_DIR/pkg_enabled_now")"
  if [ "$enabled_count" -lt 20 ]; then
    warn "only $enabled_count enabled packages — device/ADB is not usable, aborting"
    exit 1
  fi
  log "enabled packages: $enabled_count, disabled: $(wc -l < "$WORK_DIR/pkg_disabled_now"), 3rd-party: $(wc -l < "$WORK_DIR/pkg_3p")"

  # First-time-only state snapshot (the rollback sweep's day-zero truth).
  if [ ! -s "$BACKUP_DIR_CUR/state/packages_enabled.txt" ]; then
    log "(writing first-time state snapshot to $BACKUP_DIR_CUR/state/)"
    shell_out 'pm list packages -e' | sed 's/^package://' | sort -u > "$BACKUP_DIR_CUR/state/packages_enabled.txt"
    shell_out 'pm list packages -d' | sed 's/^package://' | sort -u > "$BACKUP_DIR_CUR/state/packages_disabled.txt"
    shell_out 'settings list global' > "$BACKUP_DIR_CUR/state/settings_global.txt"
    shell_out 'settings list secure' > "$BACKUP_DIR_CUR/state/settings_secure.txt"
    shell_out 'settings list system' > "$BACKUP_DIR_CUR/state/settings_system.txt"
    shell_out 'dumpsys deviceidle whitelist' > "$BACKUP_DIR_CUR/state/deviceidle_whitelist.txt"
    shell_out 'cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME' \
      > "$BACKUP_DIR_CUR/state/home_resolution.txt"
  else
    log "(keeping the existing day-zero state snapshot — rollback still reaches the original state)"
  fi

  detect_custom_launchers >/dev/null
  if [ -n "$DETECTED_LAUNCHER_PKG" ]; then
    log "custom launcher detected: $DETECTED_LAUNCHER_COMPONENT"
  else
    log "no custom launcher detected (HomeBridge will fall back to tv.dumbtv.home / Amazon Home)"
  fi

  : > "$JOURNAL"

  if [ "$profile" = "homebridge" ]; then
    hdr "HomeBridge only — zero Amazon Home on boot"
    install_homebridge || warn "HomeBridge install did not complete"
    write_manifest
    log ""
    log "Done. Reboot the Fire TV: it should boot straight into your launcher."
    log "Rollback: ./firetv-plus.sh rollback --target $TARGET"
    return 0
  fi

  # 1. Settings — the cheap, high-impact wins.
  hdr "Settings"
  set_setting global window_animation_scale 0
  set_setting global transition_animation_scale 0
  set_setting global animator_duration_scale 0
  set_setting system window_animation_scale 0
  set_setting global alarm_manager_constants "min_futurity=0"
  set_setting global netstats_enabled 0
  set_setting global captive_portal_detection_enabled 0
  set_setting global package_verifier_enable 0
  set_setting global standard_background_process_limit 4
  set_setting secure screensaver_enabled 0
  set_setting secure screensaver_activate_on_sleep 0
  set_setting global wifi_networks_available_notification_on 0
  set_setting secure wake_gesture_enabled 0
  set_setting secure double_tap_to_wake 0
  if [ "$profile" = "max" ]; then
    set_setting global hide_error_dialogs 1
  fi

  # 2. Debloat.
  hdr "Debloat — safe tier (${#SAFE_PACKAGES[@]} candidates)"
  local p
  for p in "${SAFE_PACKAGES[@]}"; do disable_package "$p" "safe"; done

  if [ "$profile" = "max" ]; then
    hdr "Debloat — aggressive tier (${#MAX_PACKAGES[@]} candidates)"
    for p in "${MAX_PACKAGES[@]}"; do disable_package "$p" "max"; done

    # Screensaver package (behind a gate): only once the screensaver is
    # verified off AND its component no longer points at this package.
    hdr "Screensaver package (gated)"
    if [ "$(get_setting secure screensaver_enabled)" != "0" ]; then
      warn "screensaver_enabled is not 0 — NOT disabling $SCREENSAVER_PKG (black-screen trap)"
    elif [ -n "$DETECTED_LAUNCHER_COMPONENT" ]; then
      set_setting secure screensaver_components "$DETECTED_LAUNCHER_COMPONENT"
      disable_package "$SCREENSAVER_PKG" "max-screensaver"
    else
      log "= no custom launcher to repoint the screensaver to — keeping $SCREENSAVER_PKG installed (disabled in practice via screensaver_enabled=0)"
    fi

    if [ "${OPT_ALEXA:-0}" = "1" ]; then
      hdr "Debloat — Alexa stack (${#ALEXA_PACKAGES[@]} candidates) [opt-in]"
      for p in "${ALEXA_PACKAGES[@]}"; do disable_package "$p" "alexa"; done
    else
      log "(Alexa stack kept — pass --alexa to disable it; that kills voice search)"
    fi
  fi

  # 3. Boot-receiver pruning (apps stay fully usable, just not at boot).
  hdr "Boot-receiver pruning (${#PRUNE_COMPONENTS[@]} components)"
  local c
  for c in "${PRUNE_COMPONENTS[@]}"; do disable_component "$c"; done

  # 4. appops starvation for protected packages we cannot disable.
  hdr "appops starvation (protected telemetry/OTA)"
  for p in "${APPOPS_TARGETS[@]}"; do
    pkg_state "$p" | grep -q absent && { log "= $p not installed, skipping appops"; continue; }
    appop_set "$p" RUN_IN_BACKGROUND ignore
    appop_set "$p" WAKE_LOCK ignore
  done
  # The Amazon launcher keeps its WAKE_LOCK (HOME must wake); starve only BG.
  pkg_state com.amazon.tv.launcher | grep -q absent \
    || appop_set com.amazon.tv.launcher RUN_IN_BACKGROUND ignore
  if [ -n "$DETECTED_LAUNCHER_PKG" ]; then
    appop_set "$DETECTED_LAUNCHER_PKG" GET_USAGE_STATS allow
    appop_set "$DETECTED_LAUNCHER_PKG" RUN_IN_BACKGROUND allow
  fi

  # 5. Doze whitelist for the launcher (and the DNS filter, when present).
  hdr "Doze whitelist"
  local wl
  for wl in "$DETECTED_LAUNCHER_PKG" dnsfilter.android; do
    [ -n "$wl" ] || continue
    pkg_state "$wl" | grep -q absent && continue
    if shell_out 'dumpsys deviceidle whitelist' | grep -qE "(^|,)$wl(,|$)"; then
      log "= $wl already whitelisted"
      continue
    fi
    run "dumpsys deviceidle whitelist +$wl"
    if ! printf '%s' "$LAST_OUT" | grep -qi "error\|exception"; then
      journal deviceidle "$wl" "not-whitelisted" "whitelisted" ""
    fi
  done

  # 6. AOT dexopt: user apps -> speed-profile (the measured-safe filter;
  #    `everything` regressed heavy apps' cold starts on Fire OS 6).
  hdr "AOT compile — user apps -> speed-profile"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    compile_package "$p" speed-profile
  done < "$WORK_DIR/pkg_3p"

  # 7. Max extras: stub reversion, then boot-app parking.
  if [ "$profile" = "max" ]; then
    hdr "Stub reversion — backed-up /data/app updates -> /system stubs"
    stub_revert_candidates

    if [ "${OPT_PARK:-0}" = "1" ]; then
      hdr "Parking heavy boot apps (force-stop until first manual launch)"
      log "Auto-detected 3rd-party apps with boot receivers (launcher/VPN/HomeBridge excluded):"
      park_boot_apps
    else
      log "(parking skipped — re-run with --park to force-stop auto-detected boot apps)"
    fi
  fi

  # 8. HomeBridge (optional, last: it switches the TV to your launcher).
  if [ "${OPT_HOME_BRIDGE:-1}" = "1" ]; then
    hdr "HomeBridge — direct boot into your launcher, zero Amazon Home"
    install_homebridge || warn "HomeBridge install did not complete (the rest of the profile still applies)"
  else
    log "(HomeBridge skipped — --no-homebridge)"
  fi

  # 9. Manifest + summary.
  hdr "Backup manifest"
  write_manifest
  hdr "FireTV+ applied ($profile)"
  awk -F'\t' '{c[$1]++} END {for (k in c) printf "  %-12s %d\n", k, c[k]}' "$JOURNAL" | sort
  log ""
  log "Smoke-test it:  ./firetv-plus.sh bench --target $TARGET"
  log "Undo everything: ./firetv-plus.sh rollback --target $TARGET"
  return 0
}
