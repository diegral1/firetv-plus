# HomeBridge (`tv.dumbtv.homebridge`)

Tiny (~10 KB), resource-free, `directBootAware` HOME trampoline for Fire OS 6
(API 25). At boot AMS starts this transparent activity as home — before the
protected Amazon launcher ever creates a window — and it immediately launches
your custom launcher (resolved at runtime: the first non-Amazon HOME activity;
fallbacks: `tv.dumbtv.home/.Home`, then the stock launcher).

Components:

- `HomeBridgeApp` — direct-boot `Application`; signals
  `bootanim.real_home_ready=1` immediately at process start (v7) to catch the
  earlier BootAnimation `part01` loop boundary.
- `HomeBridgeActivity` — transparent HOME activity (priority 999, never
  finishes; launches the custom launcher before attaching its window).
- `HomeBridgeBootReceiver` — `LOCKED_BOOT_COMPLETED` / `BOOT_COMPLETED` /
  `MY_PACKAGE_REPLACED` fallback launcher + boot-trace writer.
- `HomeBridgeGuardService` — one bounded delayed `killBackgroundProcesses()`
  attempt at boot+20 s (a no-op against the protected Amazon launcher on
  Fire OS 6; kept free-of-cost in case that ever changes). No receivers, no
  polling, no wakelock.
- `HomeBridgeTrace` — monotonic boot/HOME trace to
  `/sdcard/Android/data/tv.dumbtv.homebridge/files/boot_trace.tsv`
  (readable via plain `adb shell cat`, no root).

Deliberately removed after measurement proved them dead on Fire OS 6: the
`ACTION_CLOSE_SYSTEM_DIALOGS`/homekey receiver (never delivered to sideloaded
apps) and the pre-warm `BOOT_COMPLETED` broadcast (non-system apps cannot send
it on API 25).

## Build

Uses only the JDK + Android SDK build-tools (auto-discovered) and produces a
v1/JAR-signed `dist/homebridge.apk` (v7 / 1.6) for `adb install -r`:

```bash
./build.sh
adb install -r dist/homebridge.apk
```

`build.sh` generates `debug.keystore` on first run — it is git-ignored; never
commit a signing key.
