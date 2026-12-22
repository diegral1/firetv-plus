#!/usr/bin/env bash
# build.sh - build + sign FireTV+ HomeBridge (tv.dumbtv.homebridge, API 25).
#
# Produces: dist/homebridge.apk (v7, v1/JAR-signed with SHA256withRSA,
# ready for `adb install -r`). v1 signing is mandatory here: Fire OS 6 is
# API 25 and this app targets API 25, so a v1-only signature is accepted.
#
# Toolchain discovery (first hit wins):
#   aapt2       $AAPT2 | ./sdk/aapt2 | $ANDROID_HOME/build-tools/*/aapt2 |
#               ~/.local/android-sdk/build-tools/*/aapt2 | PATH
#   android.jar $ANDROID_JAR | ./sdk/android.jar | <sdk>/platforms/android-25 |
#               newest <sdk>/platforms/android-*/android.jar
#   dexer       $R8_JAR (java -cp ... com.android.tools.r8.D8) | $ANDROID_HOME/
#               build-tools/*/d8 | PATH d8
# Needs a JDK (javac/java/jarsigner/keytool) on PATH. A debug keystore is
# generated next to this script on first run (git-ignored; never commit it).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIST="$HERE/dist"
BUILD="$HERE/build"
PKG="tv.dumbtv.homebridge"
APK_NAME="homebridge.apk"

KEYSTORE="$HERE/debug.keystore"
KS_PASS="android"
KS_ALIAS="androiddebugkey"
KS_DNAME="CN=Android Debug,O=Android,C=US"

die() { echo "ERROR: $*" >&2; exit 1; }

command -v javac >/dev/null     || die "javac not found (install a JDK, e.g. sudo apt install default-jdk / brew install openjdk)"
command -v jarsigner >/dev/null || die "jarsigner not found (part of the JDK)"
command -v keytool >/dev/null   || die "keytool not found (part of the JDK)"
command -v python3 >/dev/null   || die "python3 not found"

SDK_ROOT="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/.local/android-sdk}}"

find_aapt2() {
  if [ -n "${AAPT2:-}" ] && [ -x "${AAPT2}" ]; then echo "$AAPT2"; return; fi
  if [ -x "$HERE/sdk/aapt2" ]; then echo "$HERE/sdk/aapt2"; return; fi
  local c
  for c in $(ls "$SDK_ROOT"/build-tools/*/aapt2 "$HOME/.local/android-sdk"/build-tools/*/aapt2 2>/dev/null | sort -Vr); do
    [ -x "$c" ] && echo "$c" && return
  done
  command -v aapt2 2>/dev/null || true
}

find_android_jar() {
  if [ -n "${ANDROID_JAR:-}" ] && [ -f "${ANDROID_JAR}" ]; then echo "$ANDROID_JAR"; return; fi
  if [ -f "$HERE/sdk/android.jar" ]; then echo "$HERE/sdk/android.jar"; return; fi
  local c
  for c in "$SDK_ROOT"/platforms/android-25/android.jar "$SDK_ROOT"/platforms/android-*/android.jar \
           "$HOME/.local/android-sdk"/platforms/android-25/android.jar \
           "$HOME/.local/android-sdk"/platforms/android-*/android.jar; do
    [ -f "$c" ] && echo "$c" && return
  done
  true
}

find_d8() { # echoes "r8:<jar>" or "d8:<bin>" or empty
  if [ -n "${R8_JAR:-}" ] && [ -f "${R8_JAR}" ]; then echo "r8:$R8_JAR"; return; fi
  if [ -f "$HERE/sdk/r8.jar" ]; then echo "r8:$HERE/sdk/r8.jar"; return; fi
  local c
  for c in "$SDK_ROOT"/build-tools/*/d8 "$HOME/.local/android-sdk"/build-tools/*/d8; do
    [ -x "$c" ] && echo "d8:$c" && return
  done
  if command -v d8 >/dev/null 2>&1; then echo "d8:$(command -v d8)"; return; fi
  true
}

AAPT2="$(find_aapt2)"
ANDROID_JAR="$(find_android_jar)"
DEXER="$(find_d8)"
[ -n "$AAPT2" ]       || die "aapt2 not found (set AAPT2 or install Android SDK build-tools)"
[ -n "$ANDROID_JAR" ] || die "android.jar not found (set ANDROID_JAR or install an Android SDK platform)"
[ -n "$DEXER" ]       || die "no dexer found (set R8_JAR to an r8.jar, or install Android SDK build-tools which ship d8)"
echo "aapt2      : $AAPT2"
echo "android.jar: $ANDROID_JAR"
echo "dexer      : $DEXER"

mkdir -p "$DIST"
rm -rf "$BUILD"
mkdir -p "$BUILD/gen" "$BUILD/classes" "$BUILD/dex"

echo "==> [1/6] aapt2 link (compile manifest, no resources)"
"$AAPT2" link \
  -o "$BUILD/app.unsigned.apk" \
  -I "$ANDROID_JAR" \
  --manifest "$HERE/AndroidManifest.xml" \
  --java "$BUILD/gen" \
  --min-sdk-version 21 \
  --target-sdk-version 25 \
  --version-code 7 \
  --version-name 1.6

echo "==> [2/6] javac"
SOURCES="$(find "$HERE/src" -name '*.java' | sort)"
[ -n "$SOURCES" ] || die "no java sources"
# shellcheck disable=SC2086
javac -source 8 -target 8 -nowarn -bootclasspath "$ANDROID_JAR" \
      -d "$BUILD/classes" $SOURCES 2>&1 | grep -v 'bootstrap class path' || true

echo "==> [3/6] dex -> classes.dex (min-api 21)"
CLASSES="$(find "$BUILD/classes" -name '*.class' | sort | tr '\n' ' ')"
case "$DEXER" in
  r8:*)
    # shellcheck disable=SC2086
    java -cp "${DEXER#r8:}" com.android.tools.r8.D8 \
      --release --min-api 21 --lib "$ANDROID_JAR" \
      --output "$BUILD/dex" $CLASSES
    ;;
  d8:*)
    # shellcheck disable=SC2086
    "${DEXER#d8:}" --release --min-api 21 --lib "$ANDROID_JAR" \
      --output "$BUILD/dex" $CLASSES
    ;;
esac
[ -f "$BUILD/dex/classes.dex" ] || die "dexer produced no classes.dex"

echo "==> [4/6] package classes.dex into the APK"
python3 - "$BUILD/app.unsigned.apk" "$BUILD/dex/classes.dex" <<'PY'
import shutil, sys, zipfile
apk, dex = sys.argv[1], sys.argv[2]
tmp = apk + ".tmp"
with zipfile.ZipFile(apk) as src, zipfile.ZipFile(tmp, "w", zipfile.ZIP_DEFLATED) as dst:
    for item in src.infolist():
        dst.writestr(item, src.read(item.filename))
    dst.write(dex, "classes.dex")
shutil.move(tmp, apk)
PY

echo "==> [5/6] debug keystore (JKS, v1 signing)"
if [ ! -f "$KEYSTORE" ]; then
  keytool -genkeypair -v \
    -keystore "$KEYSTORE" -storetype JKS -storepass "$KS_PASS" -keypass "$KS_PASS" \
    -alias "$KS_ALIAS" -keyalg RSA -keysize 2048 -sigalg SHA256withRSA \
    -validity 10000 -dname "$KS_DNAME" >/dev/null 2>&1
  echo "    created $KEYSTORE (git-ignored; keep it private)"
else
  echo "    reusing $KEYSTORE"
fi

echo "==> [6/6] jarsigner (v1 / JAR signature only)"
jarsigner -keystore "$KEYSTORE" -storepass "$KS_PASS" -keypass "$KS_PASS" \
          -sigalg SHA256withRSA -digestalg SHA-256 -sigfile CERT \
          -signedjar "$DIST/$APK_NAME" "$BUILD/app.unsigned.apk" "$KS_ALIAS" >/dev/null

VERIFY_OUT="$(jarsigner -verify "$DIST/$APK_NAME" 2>&1 || true)"
printf '%s\n' "$VERIFY_OUT" | grep -q "jar verified" \
  || die "jarsigner verification failed: $VERIFY_OUT"
printf '%s\n' "$VERIFY_OUT" | grep -qi "unsigned entries" \
  && die "APK has unsigned entries" || true

echo "==> verification dumps"
"$AAPT2" dump badging "$DIST/$APK_NAME" > "$BUILD/badging.txt"
"$AAPT2" dump xmltree --file AndroidManifest.xml "$DIST/$APK_NAME" > "$BUILD/manifest_xmltree.txt"
grep -q "priority(0x0101001c)=999" "$BUILD/manifest_xmltree.txt" \
  || die "HOME filter priority is not 999"
grep -q "fireos.intent.category.MAIN_HOME" "$BUILD/manifest_xmltree.txt" \
  || die "fireos.intent.category.MAIN_HOME missing"
grep -q "android.permission.KILL_BACKGROUND_PROCESSES" "$BUILD/manifest_xmltree.txt" \
  || die "KILL_BACKGROUND_PROCESSES permission missing"
grep -q "android.permission.WRITE_SECURE_SETTINGS" "$BUILD/manifest_xmltree.txt" \
  || die "WRITE_SECURE_SETTINGS permission missing"
grep -q "android.intent.action.USER_UNLOCKED" "$BUILD/manifest_xmltree.txt" \
  || die "USER_UNLOCKED receiver action missing"
grep -q "HomeBridgeGuardService" "$BUILD/manifest_xmltree.txt" \
  || die "HomeBridgeGuardService is not declared"
grep -q "HomeBridgeApp" "$BUILD/manifest_xmltree.txt" \
  || die "HomeBridgeApp is not declared as android:name"
grep -q "versionCode(0x0101021b)=7" "$BUILD/manifest_xmltree.txt" \
  || die "versionCode is not 7"
grep -q "$PKG" "$BUILD/badging.txt" \
  || die "unexpected package name in APK"
grep -q "directBootAware" "$BUILD/manifest_xmltree.txt" \
  || die "directBootAware missing"

rm -rf "$BUILD/gen" "$BUILD/classes" "$BUILD/dex" "$BUILD/app.unsigned.apk"
echo
echo "OK  $DIST/$APK_NAME"
ls -l "$DIST/$APK_NAME"
sha256sum "$DIST/$APK_NAME" || true
