# FireTV+

**Boot your Fire TV straight into your own launcher — fast, debloated, and fully reversible. No root.**

FireTV+ tames Fire OS (tested on Fire TV Stick 4K 1st Gen `AFTMM`, Fire OS 6.7.1.1 / Android 7.1.2 API 25): it kills the Amazon-home detour at boot with a tiny `directBootAware` bridge app, turns animations off, removes the 5-second boot-alarm clamp, debloats telemetry/ads/bloat, AOT-compiles your apps, and backs up **everything** first so one command restores the exact original state.

## Quick start

One command (clones/updates to `~/.firetv-plus`, then launches the wizard):

```bash
curl -fsSL https://raw.githubusercontent.com/diegraldev/firetv-plus/main/install.sh | bash
```

Or manually:

```bash
git clone https://github.com/diegraldev/firetv-plus.git
cd firetv-plus
./firetv-plus.sh
```

You need `adb` (Android platform-tools) and `python3`. If `adb` is missing the wizard prints the one-liner for your OS (`apt`/`dnf`/`pacman` on Linux, `brew install android-platform-tools` on macOS, `winget install Google.PlatformTools` on Windows). On the TV enable **Settings → My Fire TV → Developer Options → ADB debugging = ON** (and tick “Always allow from this computer” when prompted).

The wizard auto-detects your Fire TV (connected devices first, then a fast parallel LAN scan on port 5555, verified by `ro.product.model`), shows a device card (model, Fire OS, API, RAM, free `/data`, custom launchers), and offers a menu. Everything is also scriptable:

```bash
./firetv-plus.sh apply --profile safe --target <ip>          # recommended boost
./firetv-plus.sh apply --profile max  --target <ip> --alexa --park
./firetv-plus.sh apply --profile homebridge --target <ip>    # bridge only
./firetv-plus.sh bench --target <ip>                         # smoke test (+ quick bench)
./firetv-plus.sh bench --target <ip> --visual                # + screenshot verification
./firetv-plus.sh bench --target <ip> --full                  # full benchmark (reboots TV!)
./firetv-plus.sh rollback --target <ip> --dry-run            # preview the undo
./firetv-plus.sh rollback --target <ip>                      # exact undo
./firetv-plus.sh doctor                                      # environment check
```

## What it does

| Profile | What happens |
|---|---|
| **Safe Boost** (recommended) | Animations → 0, `alarm_manager_constants min_futurity=0`, safe telemetry/ads/OTA debloat, appops starvation for protected packages that can’t be disabled, boot-receiver pruning, AOT `speed-profile` on your apps, optional HomeBridge. Alexa, Appstore, Wi-Fi, Bluetooth remote, HDMI-CEC, DRM, WebView, Settings and all your apps stay intact. |
| **Max Performance** | Everything in Safe, plus aggressive debloat, gated screensaver removal, backed-up `/data/app` stub reversion (each disabled Amazon update APK is pulled to `backups/<device>/stub_updates/` with SHA-256 **before** it is reverted to its tiny `/system` stub), optional parking of heavy boot-receiver apps (auto-detected, they still launch normally), and optional Alexa removal (**explicit opt-in only** — it kills voice search). |
| **HomeBridge only** | Installs `homebridge/dist/homebridge.apk` (~10 KB, `directBootAware`, v1-signed for API 25) so Fire OS boots directly into your custom launcher with zero Amazon Home frames. The launcher is resolved at runtime (any sideloaded HOME app), not hardcoded. |
| **Benchmark & smoke** | Functional smoke test (Wi-Fi, Settings incl. Network panel, app launches, rapid HOME presses, 0 `FATAL EXCEPTION`), optional screenshot verification, optional quick/full `bench/benchmark.py` runs. |
| **1-click rollback** | Restores the exact day-zero state from `backups/<device>/`: settings, packages, components, appops, dexopt filters, whitelist, stub APKs (`adb install -r`), and uninstalls HomeBridge **last**. `--dry-run` previews it. |

Re-running any profile is idempotent, and a first-time-only snapshot (`backups/<device>/state/`) plus a merged `manifest.json` record every change with its original value.

## Real measured results

Fire TV Stick 4K 1st Gen (`AFTMM`), Fire OS 6.7.1.1, API 25, no root — baseline vs final, medians over repeated cold boots:

| Metric | Before | After | Change |
|---|---:|---:|---|
| Amazon Home visible on boot | 12.82 s | **0.00 s** | eliminated |
| Post-logo → your launcher’s first frame | 13.45 s | **~1.8 s** | **~7.4× faster** |
| Cold boot to usable launcher | 48.18 s | 42.29 s | −5.9 s |
| Fire TV logo duration | 16.87 s | 15.75 s | −1.12 s |
| Settings navigation sequence | 38.75 s | 11.69 s | **3.32× faster** |
| HOME latency from SmartTube | 1,138 ms | 405 ms | 2.81× faster |
| Stremio cold start (TotalTime) | 4,852 ms | 3,127 ms | 1.55× faster |
| CPU load at boot +60 s | 12.79 | 5.86 | 2.18× less |
| Swap in use at boot +60 s | 18.5 MB | 0 MB | eliminated |
| App processes / enabled packages | 54 / 200 | 36 / 134 | −33 % / −66 pkgs |
| Free space on `/data` | 1.77 GB | 2.33 GB | +555 MB freed |

Full methodology lives in `bench/` (`benchmark.py`, `visual_check.sh`, `check_screenshots.py`).

## How HomeBridge works (the boot trick)

At boot, Android picks a `directBootAware` HOME activity before user storage unlocks. FireTV+’s bridge (`tv.dumbtv.homebridge`) is a lightweight `directBootAware` HOME activity (priority `0` > `FallbackHome`’s `-1000`, while Amazon’s launcher is not direct-boot-aware), so AMS starts **it** instead of the Amazon launcher — which therefore never creates a window on the boot path. The bridge waits for unlock and immediately launches your custom launcher on top (resolved at runtime; DumbTV and stock fallbacks included), so there is no black gap. A boot receiver (`priority=999`) re-launches the custom launcher on `BOOT_COMPLETED` as a belt-and-suspenders fallback, and a boot trace (`/sdcard/Android/data/tv.dumbtv.homebridge/files/boot_trace.tsv`) records every milestone for debugging.

The Amazon launcher itself is never disabled or killed — Fire OS marks it
protected and refuses. HomeBridge simply removes it from the boot path.

### Troubleshooting

- **`unauthorized` in `adb devices`** — accept the “Always allow from this
  computer” prompt on the TV screen, then re-run.
- **Device not found by the scan** — the TV must be on the same subnet with
  ADB debugging on; or pass `--target <ip>` directly (port 5555 assumed).
- **HOME still flashes Amazon** — known OS pin (~102 ms, see below); the
  boot path is flash-free.
- **“adb not found”** — `doctor` prints the exact install one-liner for
  your OS; the interactive wizard does too.

## Honest limitations

- **Non-root cold-boot floor.** Without root/unlocked bootloader, ~24 s of logo is bootloader + kernel + `/system` scan on a read-only dm-verity image. FireTV+ optimizes everything controllable after the logo; it cannot make a cold boot ~9 s.
- **Residual ~102 ms HOME flash.** On Fire OS 6 the Amazon launcher is a protected package pinned at priority 950 and third-party HOME filters are clamped to 0, so pressing HOME may flash Amazon for ~100 ms before your custom launcher’s home redirect (e.g. UsageStats/Keeper) wins. Measured 9/9 presses, median 102 ms — an OS pin, not fixable without root. The **boot** path has zero Amazon frames.
- **Want instant-on?** Keep the stick on wall power (not the TV’s USB) and it wakes from sleep straight into your launcher in ~18 ms, skipping the logo entirely.

## Safety & rollback

- No root, no bootloader changes. A hard-coded protected-package list (core OS, Wi-Fi, Bluetooth, HDMI-CEC, DRM, WebView, Settings, OTA plumbing…) is refused by every profile; absent packages are skipped.
- Before touching anything: day-zero snapshot + manifest under `backups/<device>/` (git-ignored). Stub APKs are pulled and SHA-256-verified before reversion.
- Undo anytime: `./firetv-plus.sh rollback --target <ip>` (preview with `--dry-run`). Parked apps un-park themselves on first launch; everything else reverses exactly, HomeBridge last.
- Offline tests: `tests/run_mock_tests.sh` runs apply/idempotency/rollback against a stateful mock API-25 `adb` — no device needed.

## Repository layout

```
firetv-plus.sh            universal entrypoint (interactive + CLI)
install.sh                curl | bash installer -> ~/.firetv-plus
lib/                      common / discover / profiles / apply / rollback / smoke
homebridge/               bridge source (Java), manifest, build.sh, dist/homebridge.apk
bench/                    benchmark.py, visual_check.sh, check_screenshots.py
tests/                    mock adb + run_mock_tests.sh (offline end-to-end proof)
.github/workflows/ci.yml  bash -n, shellcheck, py_compile, mock tests
```

Rebuild HomeBridge with `homebridge/build.sh` (needs a JDK + Android SDK build-tools; it discovers them, generates a git-ignored debug key.) The prebuilt APK in `dist/` is v1/JAR-signed (SHA256withRSA) for API 25.

## License & disclaimer

MIT — see [LICENSE](LICENSE). FireTV+ is an independent community tool, not affiliated with Amazon. Fire TV, Fire OS and Alexa are trademarks of Amazon.com, Inc. Use at your own risk; backups are taken before every change, but you are responsible for your device.
