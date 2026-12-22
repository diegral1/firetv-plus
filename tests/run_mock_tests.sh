#!/usr/bin/env bash
# run_mock_tests.sh - offline end-to-end tests against the mock API-25 adb.
#
# Copies the repo into a throwaway sandbox, prepends tests/mock to PATH
# (so the mock adb shadows any real adb), then verifies:
#   1. apply --profile safe  -> exit 0, manifest sane, day-zero snapshot
#   2. apply --profile safe again -> idempotent (no new package disables)
#   3. apply --profile max --alexa --park -> exit 0, stub APKs pulled+hashed
#   4. apply --profile max again -> idempotent
#   5. rollback --dry-run -> exit 0, device state untouched
#   6. rollback -> device back to the EXACT initial mock state
#      (disabled set, settings, dexopt filters, appops, whitelist,
#       stub APKs restored, HomeBridge uninstalled)
#
# Usage: tests/run_mock_tests.sh        (workdir: $MOCK_WORKDIR or /tmp/opencode/firetv-plus-mock)
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
WORK="${MOCK_WORKDIR:-/tmp/opencode/firetv-plus-mock}"
REPO="$WORK/repo"
TARGET="mock-aftmm:5555"

export PATH="$HERE/mock:$PATH"
export MOCK_ADB_STATE="$WORK/device_state.json"
export MOCK_ADB_LOG="$WORK/adb_calls.log"

fail=0
note_fail() { echo "FAIL $*"; fail=1; }
note_pass() { echo "PASS $*"; }

echo "== FireTV+ mock tests =="
echo "mock adb : $(command -v adb)"
echo "sandbox  : $REPO"
adb version

rm -rf "$WORK"
mkdir -p "$WORK" "$REPO"
# Copy the repo (without VCS/backup junk) into the sandbox.
( cd "$ROOT" && \
  find . -name .git -prune -o -name backups -prune -o -name build -prune -o -name __pycache__ -prune \
    -o -type f -print0 | tar --null -T - -cf - ) | ( cd "$REPO" && tar -xf - )
chmod +x "$REPO/tests/mock/adb" "$REPO/firetv-plus.sh" "$REPO/install.sh" \
         "$REPO/bench/visual_check.sh" "$REPO/homebridge/build.sh" 2>/dev/null || true
[ -f "$REPO/homebridge/dist/homebridge.apk" ] || note_fail "sandbox copy missing homebridge/dist/homebridge.apk"

initial_state() { python3 - "$MOCK_ADB_STATE" "$WORK/initial.json" <<'PY'
import json, sys
st = json.load(open(sys.argv[1], encoding="utf-8"))
json.dump(st, open(sys.argv[2], "w", encoding="utf-8"), indent=1)
PY
}

run_ftv() { # label args...
  local label="$1"; shift
  echo
  echo "== $label =="
  if bash "$REPO/firetv-plus.sh" "$@" > "$WORK/$label.out" 2>&1; then
    note_pass "$label exit 0"
  else
    note_fail "$label exit != 0 (see $WORK/$label.out)"
    tail -n 30 "$WORK/$label.out" | sed 's/^/    /'
  fi
}

backup_glob() { ls -d "$REPO"/backups/*/ 2>/dev/null | head -1; }

# Fresh mock state (delete state file -> mock regenerates the stock device).
rm -f "$MOCK_ADB_STATE" "$MOCK_ADB_LOG"
adb -s "$TARGET" shell true </dev/null >/dev/null 2>&1 || true
initial_state

run_ftv safe1 apply --profile safe --target "$TARGET" --yes
initial_state_check() { :; }
BK="$(backup_glob)"
[ -n "$BK" ] || note_fail "no backups/<device>/ dir created"
echo "backup dir: $BK"
[ -f "$BK/manifest.json" ] && note_pass "manifest.json written" || note_fail "manifest.json missing"
[ -s "$BK/state/packages_enabled.txt" ] && note_pass "day-zero snapshot written" || note_fail "day-zero snapshot missing"

counts_after() { # file -> prints "packages_disabled settings dexopt appops installed"
  python3 - "$1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
c = d["counts"]
print(c["packages_disabled"], c["settings"], c["dexopt"], c["appops"], c["installed"])
PY
}

SAFE_COUNTS="$(counts_after "$BK/manifest.json")"
echo "safe counts (pkgs settings dexopt appops installed): $SAFE_COUNTS"

run_ftv safe2 apply --profile safe --target "$TARGET" --yes
SAFE2_COUNTS="$(counts_after "$BK/manifest.json")"
if [ "$SAFE_COUNTS" = "$SAFE2_COUNTS" ]; then
  note_pass "safe re-apply is idempotent (counts unchanged: $SAFE_COUNTS)"
else
  note_fail "safe re-apply changed counts: '$SAFE_COUNTS' -> '$SAFE2_COUNTS'"
fi

run_ftv max1 apply --profile max --target "$TARGET" --alexa --park --yes
MAX_COUNTS="$(counts_after "$BK/manifest.json")"
echo "max counts: $MAX_COUNTS"
python3 - "$BK/manifest.json" <<'PY' || note_fail "max manifest assertions failed (see above)"
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
disabled = {e["package"] for e in d["packages_disabled"]}
assert "com.amazon.tahoe" in disabled, "max tier missing (com.amazon.tahoe)"
assert "com.amazon.vizzini" in disabled, "alexa opt-in missing (com.amazon.vizzini)"
assert "com.amazon.tv.devicecontrol" not in disabled, "CEC devicecontrol must stay enabled"
assert "com.amazon.tv.launcher" not in disabled, "Amazon launcher must stay enabled"
settings = {(e["namespace"], e["key"]) for e in d["settings"]}
assert ("global", "alarm_manager_constants") in settings, "min_futurity not journaled"
assert ("global", "hide_error_dialogs") in settings, "hide_error_dialogs not journaled"
assert ("global", "wifi_networks_available_notification_on") in settings, "wifi notification setting not journaled"
assert ("secure", "wake_gesture_enabled") in settings, "wake_gesture_enabled not journaled"
assert ("secure", "double_tap_to_wake") in settings, "double_tap_to_wake not journaled"
assert d["counts"]["stub_reverts"] >= 3, d["counts"]
assert d["counts"]["parked"] >= 1, d["counts"]
dex = {e["package"]: e["after"] for e in d["dexopt"]}
assert dex.get("com.stremio.one") == "speed-profile", dex.get("com.stremio.one")
print("PASS max manifest: tier2 + alexa + stubs=%d parked=%d" % (d["counts"]["stub_reverts"], d["counts"]["parked"]))
PY

# Stub backups exist with SHA-256 records, and the recorded hashes match.
python3 - "$BK" <<'PY' || note_fail "stub backup/hash assertions failed"
import hashlib, json, os, sys
bk = sys.argv[1]
d = json.load(open(os.path.join(bk, "manifest.json"), encoding="utf-8"))
sums = {}
sums_path = os.path.join(bk, "stub_updates", "SHA256SUMS.txt")
for line in open(sums_path, encoding="utf-8"):
    parts = line.split()
    if len(parts) == 2:
        sums[parts[1]] = parts[0]
for s in d["stub_reverts"]:
    apk = os.path.join(bk, "stub_updates", s["package"] + ".apk")
    assert os.path.isfile(apk) and os.path.getsize(apk) > 0, apk
    h = hashlib.sha256(open(apk, "rb").read()).hexdigest()
    assert h == s["sha256"], (s["package"], h, s["sha256"])
    assert sums.get(s["package"] + ".apk") == h, ("SHA256SUMS mismatch", s["package"])
print("PASS stub backups: %d APKs pulled, SHA-256 verified" % len(d["stub_reverts"]))
PY

run_ftv max2 apply --profile max --target "$TARGET" --alexa --park --yes
MAX2_COUNTS="$(counts_after "$BK/manifest.json")"
if [ "$MAX_COUNTS" = "$MAX2_COUNTS" ]; then
  note_pass "max re-apply is idempotent (counts unchanged: $MAX_COUNTS)"
else
  note_fail "max re-apply changed counts: '$MAX_COUNTS' -> '$MAX2_COUNTS'"
fi

# Dry-run must not change the mock device at all.
cp "$MOCK_ADB_STATE" "$WORK/before_dryrun.json"
run_ftv rollback_dry rollback --target "$TARGET" --dry-run
if python3 -c "import json,sys; a=json.load(open(sys.argv[1])); b=json.load(open(sys.argv[2])); sys.exit(0 if a==b else 1)" \
     "$WORK/before_dryrun.json" "$MOCK_ADB_STATE"; then
  note_pass "rollback --dry-run left the device untouched"
else
  note_fail "rollback --dry-run MUTATED the mock device"
fi
grep -q '\[dry-run\]' "$WORK/rollback_dry.out" && note_pass "rollback --dry-run printed a plan" \
  || note_fail "rollback --dry-run printed no plan"

run_ftv rollback1 rollback --target "$TARGET"

# The big one: exact restoration of the initial mock state.
python3 - "$WORK/initial.json" "$MOCK_ADB_STATE" <<'PY' || note_fail "exact-restoration assertions failed"
import json, sys
init = json.load(open(sys.argv[1], encoding="utf-8"))
now = json.load(open(sys.argv[2], encoding="utf-8"))

def check(label, cond, detail=""):
    assert cond, "%s %s" % (label, detail)
    print("PASS rollback: %s" % label)

check("disabled package set identical", sorted(now["disabled"]) == sorted(init["disabled"]),
      "(%d now vs %d initial)" % (len(now["disabled"]), len(init["disabled"])))
check("package list identical", sorted(now["packages"]) == sorted(init["packages"]))
check("settings identical", now["settings"] == init["settings"],
      str({k: (now["settings"].get(k), init["settings"].get(k)) for k in init["settings"]
           if now["settings"].get(k) != init["settings"].get(k)}))
check("dexopt filters identical for originally-known packages",
      all(now["filters"].get(k) == v for k, v in init["filters"].items()),
      str({k: (now["filters"].get(k), v) for k, v in init["filters"].items()
           if now["filters"].get(k) != v}))
check("appops back to allow everywhere",
      all(v == "allow" for v in now.get("appops", {}).values()),
      str(now.get("appops", {})))
check("whitelist identical", sorted(now["whitelist"]) == sorted(init["whitelist"]))
check("disabled components cleared", now.get("disabled_components", []) == [],
      str(now.get("disabled_components")))
check("stub APKs restored to /data/app", sorted(now.get("data_apks", [])) == sorted(init["data_apks"]),
      "%s vs %s" % (now.get("data_apks"), init["data_apks"]))
check("HomeBridge uninstalled", "tv.dumbtv.homebridge" not in now["installed"]
      and "tv.dumbtv.homebridge" not in now["packages"])
PY

# Homebridge-only profile round trip (fresh state again).
echo
echo "== homebridge-only profile =="
rm -f "$MOCK_ADB_STATE"
adb -s "$TARGET" shell true </dev/null >/dev/null 2>&1 || true
initial_state
run_ftv hb1 apply --profile homebridge --target "$TARGET" --yes
python3 - "$MOCK_ADB_STATE" <<'PY' || note_fail "homebridge-only install assertion failed"
import json, sys
st = json.load(open(sys.argv[1], encoding="utf-8"))
assert st["installed"].get("tv.dumbtv.homebridge") == 7, st["installed"]
print("PASS homebridge-only: v7 installed")
PY
run_ftv hb_rollback rollback --target "$TARGET"
python3 - "$WORK/initial.json" "$MOCK_ADB_STATE" <<'PY' || note_fail "homebridge-only rollback assertions failed"
import json, sys
init = json.load(open(sys.argv[1], encoding="utf-8"))
now = json.load(open(sys.argv[2], encoding="utf-8"))
assert "tv.dumbtv.homebridge" not in now["installed"], "bridge still installed"
assert sorted(now["disabled"]) == sorted(init["disabled"]), "disabled set changed"
assert now["settings"] == init["settings"], "settings changed"
print("PASS homebridge-only rollback: bridge gone, state untouched otherwise")
PY

# doctor must succeed against the mock (exit 0).
echo
echo "== doctor =="
if bash "$REPO/firetv-plus.sh" doctor --target "$TARGET" > "$WORK/doctor.out" 2>&1; then
  note_pass "doctor exit 0"
  grep -q "AFTMM" "$WORK/doctor.out" && note_pass "doctor printed the device card (AFTMM)" \
    || note_fail "doctor output has no AFTMM device card"
else
  note_fail "doctor exit != 0 (see $WORK/doctor.out)"
  tail -n 20 "$WORK/doctor.out" | sed 's/^/    /'
fi

echo
if [ "$fail" = "0" ]; then
  echo "MOCK TESTS: ALL CHECKS PASSED"
else
  echo "MOCK TESTS: FAILURES (artifacts in $WORK)"
fi
exit "$fail"
