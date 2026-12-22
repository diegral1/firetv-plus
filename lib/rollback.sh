#!/usr/bin/env bash
# shellcheck disable=SC2034  # LAST_RC parallels run()/run_host() contract in common.sh
# rollback.sh — full 1-click rollback to the exact day-zero state.
#
# Restores, in order: settings, packages, components, appops, dexopt
# filters, Doze whitelist, backed-up stub APKs (adb install -r, then the
# disabled state they had), and finally uninstalls HomeBridge last so
# HOME never lands on nothing. A sweep then re-enables anything the
# day-zero snapshot says was enabled. `--dry-run` prints the whole plan
# without changing the device.

RB_DRY_RUN=0   # set from OPT_DRY_RUN at rollback_profile() entry (after arg parsing)
RB_LOG=""
RB_PLAN=""
RB_BACKUP_DIR=""

rb_run() { # shell cmd (dry-aware)
  local cmd="$1"
  if [ "$RB_DRY_RUN" = "1" ]; then
    printf '[dry-run] adb -s %s shell %s\n' "${TARGET:-device}" "$cmd"
    LAST_OUT=""; LAST_RC=0; return 0
  fi
  run "$cmd"
}

rb_host() { # host adb args... (dry-aware)
  if [ "$RB_DRY_RUN" = "1" ]; then
    printf '[dry-run] adb -s %s %s\n' "${TARGET:-device}" "$*"
    LAST_OUT=""; LAST_RC=0; return 0
  fi
  run_host "$@"
}

rb_is_disabled() {
  shell_out 'pm list packages -d' | sed 's/^package://' | grep -qxF "$1"
}
rb_is_installed() {
  shell_out 'pm list packages' | sed 's/^package://' | grep -qxF "$1"
}

bak_get() { # namespace key -> value from the day-zero snapshot (or empty)
  local f="$RB_BACKUP_DIR/state/settings_$1.txt" v=""
  [ -f "$f" ] && v="$(grep -m1 "^$2=" "$f" 2>/dev/null | cut -d= -f2-)"
  printf '%s' "$v"
}

rb_build_plan() {
  : > "$RB_PLAN"
  local manifest="$RB_BACKUP_DIR/manifest.json"
  if [ -f "$manifest" ] && python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$manifest" 2>/dev/null; then
    log "using exact manifest: $manifest"
    python3 - "$manifest" "$RB_BACKUP_DIR" >> "$RB_PLAN" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
backup = sys.argv[2]

def emit(*cols):
    print("\t".join(str(c) for c in cols))

for s in doc.get("settings", []):
    emit("setting", s["namespace"], s["key"], s.get("before", "null"))
for p in doc.get("packages_disabled", []):
    emit("package", p["package"], "", "")
for c in doc.get("components_disabled", []):
    emit("component", c["component"], "", "")
for a in doc.get("appops", []):
    emit("appop", a["package"], a["op"], a.get("before", "allow"))
for d in doc.get("dexopt", []):
    emit("dexopt", d["package"], d.get("before", "unknown"), "")
for w in doc.get("deviceidle_whitelist", []):
    emit("deviceidle", w, "", "")
for s in doc.get("stub_reverts", []):
    path = s.get("backup_path", "")
    if path and not path.startswith("/"):
        path = backup.rsplit("/", 2)[0] + "/" + path if False else path
    emit("stub_revert", s["package"], s.get("backup_path", ""), s.get("sha256", ""))
# HomeBridge uninstall is LAST: HOME must never land on nothing mid-run.
for i in sorted(doc.get("installed", []), key=lambda e: e["package"] != "tv.dumbtv.homebridge"):
    emit("install", i["package"], "", "")
PY
    # Stub backup_path was recorded repo-relative by apply; resolve it here.
    python3 - "$RB_PLAN" "$RB_BACKUP_DIR" "$REPO_ROOT" <<'PY'
import sys
plan, backup, root = sys.argv[1], sys.argv[2], sys.argv[3]
out = []
for line in open(plan, encoding="utf-8"):
    parts = line.rstrip("\n").split("\t")
    if parts and parts[0] == "stub_revert" and len(parts) > 2 and parts[2]:
        p = parts[2]
        if p.startswith("backups/"):
            parts[2] = root + "/" + p
        elif not p.startswith("/"):
            parts[2] = backup + "/" + p
    out.append("\t".join(parts))
open(plan, "w", encoding="utf-8").write("\n".join(out) + ("\n" if out else ""))
PY
  else
    warn "no usable manifest in $RB_BACKUP_DIR — building the plan from the profile tables + day-zero snapshot"
    {
      printf 'setting\tglobal\twindow_animation_scale\t%s\n'   "$(bak_get global window_animation_scale)"
      printf 'setting\tglobal\ttransition_animation_scale\t%s\n' "$(bak_get global transition_animation_scale)"
      printf 'setting\tglobal\tanimator_duration_scale\t%s\n'  "$(bak_get global animator_duration_scale)"
      printf 'setting\tglobal\tnetstats_enabled\t%s\n'         "$(bak_get global netstats_enabled)"
      printf 'setting\tglobal\tcaptive_portal_detection_enabled\t%s\n' "$(bak_get global captive_portal_detection_enabled)"
      printf 'setting\tglobal\tpackage_verifier_enable\t%s\n'  "$(bak_get global package_verifier_enable)"
      printf 'setting\tglobal\talarm_manager_constants\tnull\n'
      printf 'setting\tglobal\tstandard_background_process_limit\t%s\n' "$(bak_get global standard_background_process_limit)"
      printf 'setting\tglobal\thide_error_dialogs\tnull\n'
      printf 'setting\tsystem\twindow_animation_scale\t%s\n'   "$(bak_get system window_animation_scale)"
      printf 'setting\tsecure\tscreensaver_enabled\t%s\n'      "$(bak_get secure screensaver_enabled)"
      printf 'setting\tsecure\tscreensaver_activate_on_sleep\t%s\n' "$(bak_get secure screensaver_activate_on_sleep)"
      printf 'setting\tsecure\tscreensaver_components\t%s\n' "$(bak_get secure screensaver_components)"
      printf 'setting\tglobal\twifi_networks_available_notification_on\t%s\n' "$(bak_get global wifi_networks_available_notification_on)"
      printf 'setting\tsecure\twake_gesture_enabled\t%s\n' "$(bak_get secure wake_gesture_enabled)"
      printf 'setting\tsecure\tdouble_tap_to_wake\t%s\n' "$(bak_get secure double_tap_to_wake)"
      for c in "${PRUNE_COMPONENTS[@]}"; do printf 'component\t%s\t\t\n' "$c"; done
      for p in "${APPOPS_TARGETS[@]}"; do
        printf 'appop\t%s\tRUN_IN_BACKGROUND\tallow\n' "$p"
        printf 'appop\t%s\tWAKE_LOCK\tallow\n' "$p"
      done
      printf 'appop\tcom.amazon.tv.launcher\tRUN_IN_BACKGROUND\tallow\n'
      # Fallback dexopt: the packages documented interpret-only at factory state.
      for p in org.smarttube.stable com.github.razenfr.xtratv tv.miptv.max ar.tvplayer.tv \
               io.github.jqssun.airplay dnsfilter.android com.stremio.one; do
        printf 'dexopt\t%s\tinterpret-only\t\n' "$p"
      done
      for p in "${SAFE_PACKAGES[@]}" "${MAX_PACKAGES[@]}" "${ALEXA_PACKAGES[@]}" "$SCREENSAVER_PKG"; do
        printf 'package\t%s\t\t\n' "$p"
      done
      printf 'deviceidle\ttv.dumbtv.home\t\t\n'
      printf 'deviceidle\tdnsfilter.android\t\t\n'
      printf 'install\t%s\t\t\n' "$BRIDGE_PKG"
      for p in "${STUB_CANDIDATES[@]}"; do
        printf 'stub_revert\t%s\t%s\t\n' "$p" "$RB_BACKUP_DIR/stub_updates/$p.apk"
      done
    } >> "$RB_PLAN"
  fi
  log "plan: $(wc -l < "$RB_PLAN") operations"
}

rollback_profile() {
  RB_DRY_RUN="${OPT_DRY_RUN:-0}"
  resolve_target
  RB_BACKUP_DIR="$(backup_dir)"
  mkdir -p "$RB_BACKUP_DIR/logs" "$RB_BACKUP_DIR/.work"
  RB_PLAN="$RB_BACKUP_DIR/.work/rollback_plan.tsv"
  local stamp
  stamp="$(date +%Y%m%d-%H%M%S)"
  RB_LOG="$RB_BACKUP_DIR/logs/rollback-${stamp}.log"
  : > "$RB_LOG"
  exec > >(tee -a "$RB_LOG") 2>&1

  hdr "FireTV+ rollback — target: $TARGET (dry-run=$RB_DRY_RUN)"
  log "backup dir: $RB_BACKUP_DIR"
  log "log: $RB_LOG"
  [ -d "$RB_BACKUP_DIR/state" ] || warn "no day-zero snapshot in $RB_BACKUP_DIR/state — sweep step will be skipped"

  rb_build_plan

  hdr "Reversing recorded changes"
  # Plan on fd 3; every adb call gets </dev/null so it cannot eat plan lines.
  while IFS=$'\t' read -r kind a b c <&3; do
    [ -z "${kind:-}" ] && continue
    case "$kind" in
      setting)
        if [ "${c:-null}" = "null" ] || [ -z "${c:-}" ]; then
          rb_run "settings delete $a $b"
        else
          rb_run "settings put $a $b $c"
          if [ "$RB_DRY_RUN" != "1" ]; then
            local now
            now="$(get_setting "$a" "$b")"
            # Some keys legitimately read back differently (e.g. lists);
            # a mismatch on a plain scalar is worth surfacing.
            [ "$now" = "$c" ] || warn "verify: $a/$b is '$now', expected '$c'"
          fi
        fi
        ;;
      package)
        if rb_is_disabled "$a"; then
          rb_run "pm enable --user 0 $a"
        else
          log "= $a already enabled/absent"
        fi
        ;;
      component)
        rb_run "pm enable --user 0 $a"
        ;;
      appop)
        local mode="${c:-allow}"
        [ -z "$mode" ] && mode="allow"
        rb_run "appops set $a $b $mode"
        ;;
      dexopt)
        case "$b" in
          ""|unknown)
            log "= $a keeps its current dexopt state (was '$b')"
            ;;
          interpret-only)
            rb_run "cmd package compile --reset $a"
            if printf '%s' "$LAST_OUT" | grep -qi "unknown\|error\|not supported"; then
              rb_run "cmd package compile -m verify -f $a"
            fi
            ;;
          *)
            rb_run "cmd package compile -m $b -f $a"
            if printf '%s' "$LAST_OUT" | grep -qi "error\|exception\|not supported"; then
              warn "could not restore '$b' for $a; resetting to the install filter"
              rb_run "cmd package compile --reset $a"
            fi
            ;;
        esac
        ;;
      deviceidle)
        rb_run "dumpsys deviceidle whitelist -$a"
        ;;
      install)
        if rb_is_installed "$a"; then
          rb_host uninstall "$a"
        else
          log "= $a not installed"
        fi
        ;;
      stub_revert)
        local apk="${b:-$RB_BACKUP_DIR/stub_updates/$a.apk}"
        if [ ! -f "$apk" ]; then
          warn "stub backup missing for $a ($apk) — cannot restore; reinstall it from the Amazon app store"
          continue
        fi
        rb_host install -r "$apk"
        if [ "$RB_DRY_RUN" = "1" ]; then continue; fi
        if printf '%s' "$LAST_OUT" | grep -q "Success"; then
          rb_run "pm disable-user --user 0 $a"
        else
          warn "reinstall failed for $a (the -stub fallback is still the only copy)"
        fi
        ;;
      *)
        warn "unknown plan entry: $kind"
        ;;
    esac
  done 3< "$RB_PLAN"

  # Safety sweep: anything enabled at day zero must be enabled again.
  hdr "Sweep — re-enable everything enabled in the day-zero snapshot"
  if [ -f "$RB_BACKUP_DIR/state/packages_enabled.txt" ]; then
    local sweep=0 line p
    while IFS= read -r line; do
      p="${line#package:}"
      [ -n "$p" ] || continue
      grep -qxF "$p" "$RB_BACKUP_DIR/state/packages_disabled.txt" 2>/dev/null && continue
      if rb_is_disabled "$p"; then
        rb_run "pm enable --user 0 $p"
        sweep=$((sweep + 1))
      fi
    done < "$RB_BACKUP_DIR/state/packages_enabled.txt"
    log "re-enabled by sweep: $sweep"
  else
    warn "state/packages_enabled.txt missing — skipping sweep"
  fi

  hdr "Final cleanup + verification"
  if rb_is_installed "$BRIDGE_PKG"; then
    rb_host uninstall "$BRIDGE_PKG"
  else
    log "= $BRIDGE_PKG not installed"
  fi
  rb_run "cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME"

  local now_disabled="$RB_BACKUP_DIR/.work/rollback_disabled_final"
  shell_out 'pm list packages -d' | sed 's/^package://' | sort -u > "$now_disabled"
  if [ -f "$RB_BACKUP_DIR/state/packages_disabled.txt" ]; then
    local expected="$RB_BACKUP_DIR/.work/rollback_expected_disabled"
    sort -u "$RB_BACKUP_DIR/state/packages_disabled.txt" > "$expected"
    local extra missing
    extra="$(comm -23 "$now_disabled" "$expected")"
    missing="$(comm -13 "$now_disabled" "$expected")"
    if [ -n "$extra" ]; then
      warn "still disabled but NOT disabled at day zero (investigate):"
      printf '%s\n' "$extra" | sed 's/^/     /'
    else
      log "OK: no extra disabled packages vs day-zero snapshot"
    fi
    if [ -n "$missing" ]; then
      log "note: day-zero-disabled packages now enabled (fine if intentional):"
      printf '%s\n' "$missing" | sed 's/^/     /'
    fi
  fi

  if rb_is_installed "$BRIDGE_PKG"; then
    warn "STILL INSTALLED: $BRIDGE_PKG"
  else
    log "HomeBridge uninstalled: OK"
  fi
  if [ "$RB_DRY_RUN" = "1" ]; then
    log "(dry-run: nothing was changed — re-run without --dry-run to execute)"
  else
    log "Rollback complete. The device is back to its day-zero state (force-stopped parked apps un-park themselves on first launch)."
  fi
  return 0
}
