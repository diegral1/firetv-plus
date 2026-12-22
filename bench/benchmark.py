#!/usr/bin/env python3
"""
Fire TV (AFTMM / Fire OS 6.7.1.1 / API 25) launcher + performance benchmark.

Read-only with respect to device settings and packages: this script only
measures.  The state-changing operations it performs are the ones the
benchmark itself needs (reboot, force-stop before a cold start, key events,
`dumpsys gfxinfo <pkg> reset`, and a small helper script in
/data/local/tmp used to wake the TV while ADB-over-Wi-Fi is down).
It never writes settings, never enables/disables packages and never changes
the default launcher.

Usage:
    python3 bench/benchmark.py --target <ip>:5555 \
        --out benchmark.json --label baseline

Sections
  1. Cold reboot benchmark      (N full reboots, 0.25 s boot timeline)
  2. Boot forensics             (event-log boot stages, pre-ADB milestones)
  3. Steady-state snapshot      (~60 s after the last reboot)
  4. Sleep / wake               (3 trials, on-device timing)
  5. HOME button latency        (3 trials x 3 source apps, async key inject)
  6. App launch times           (cold + warm, 3 trials, `am start -W`)
  7. UI navigation & fluidity   (gfxinfo reset + deterministic DPAD sequence)

All host times use time.monotonic().  Every raw boot timeline sample is kept
in the JSON so milestones can be re-derived.
"""

import argparse
import concurrent.futures
import json
import os
import platform
import re
import socket
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import datetime

# --------------------------------------------------------------------------
# constants
# --------------------------------------------------------------------------

LAUNCHER_PKG = "com.amazon.tv.launcher"
DUMBTV_PKG = "tv.dumbtv.home"
DUMBTV_HOME = "tv.dumbtv.home/.Home"
SETTINGS_PKG = "com.amazon.tv.settings.v2"
SETTINGS_ACT = "com.amazon.tv.settings.v2/.tv.device.DeviceActivity"
SMARTTUBE_PKG = "org.smarttube.stable"
STREMIO_PKG = "com.stremio.one"
DOWNLOADER_PKG = "com.esaba.downloader"

# Round 2: the app-side trace is the only instrumentation immune to BOTH the 256 KB `events`
# ring eviction (auditd flood) and the ~150 s NTP clock step during boot.
BRIDGE_PKG = "tv.dumbtv.homebridge"
BOOT_TRACE_PATH = f"/sdcard/Android/data/{BRIDGE_PKG}/files/boot_trace.tsv"

FALLBACK_ACTIVITIES = {
    SMARTTUBE_PKG: "org.smarttube.stable/"
                    "com.liskovsoft.smartyoutubetv2.tv.ui.main.SplashActivity",
    STREMIO_PKG: "com.stremio.one/com.stremio.tv.MainActivity",
    DOWNLOADER_PKG: "com.esaba.downloader/.ui.main.MainActivity",
}

MAX_BOOT_SAMPLE_S = 135.0
ADB_RECONNECT_TIMEOUT_S = 300.0
ADB_FALLBACK_AFTER_S = 40.0

FOCUS_RE = re.compile(
    r"mCurrentFocus=Window\{[0-9a-fA-F]+ u0 ([^/}\s]+)(?:/([^}\s]+))?\}")
FOCUSED_ACT_RE = re.compile(
    r"mFocusedActivity: ActivityRecord\{[0-9a-fA-F]+ u0 ([^/}\s]+)/(\S+?) t\d+")
WAKE_RE = re.compile(r"mWakefulness=(\w+)")
BOOT_EVENT_RE = re.compile(
    r"^\s*([\d.]+)\s+\d+\s+\d+\s+[IVW]\s+"
    r"(boot_progress_\w+|sf_stop_bootanim|wm_boot_animation_done):\s*(\d+)")
SF_FRAME_DUR_BOOTANIM_RE = re.compile(
    r"sf_frame_dur:\s*\[\s*BootAnimation\s*,\s*([-\d,\s]+)\]")
EVENT_LINE_RE = re.compile(
    r"^\s*([\d.]+)\s+\d+\s+\d+\s+[IVW]\s+(\S+):\s*(.*)$")

WAKE_SCRIPT = r"""#!/system/bin/sh
LOG=/data/local/tmp/dumbtv_wake.log
rm -f $LOG
sleep 5
U0=$(cut -d' ' -f1 /proc/uptime)
echo "T0|$U0" >> $LOG
input keyevent 224 &
i=0
while [ $i -lt 70 ]; do
  U=$(cut -d' ' -f1 /proc/uptime)
  W=$(dumpsys power | grep -m1 mWakefulness)
  F=$(dumpsys window | grep -m1 mCurrentFocus)
  echo "$U|$W|$F" >> $LOG
  i=$((i+1))
  sleep 0.1
done
echo "T1|$(cut -d' ' -f1 /proc/uptime)" >> $LOG
"""


def iso_now():
    return datetime.datetime.now().astimezone().isoformat(timespec="seconds")


def log(msg):
    print(f"[{datetime.datetime.now().strftime('%H:%M:%S')}] {msg}", flush=True)


def median(values):
    vals = [v for v in values if isinstance(v, (int, float))]
    return round(statistics.median(vals), 2) if vals else None


# --------------------------------------------------------------------------
# adb wrapper (with transport auto-reconnect)
# --------------------------------------------------------------------------

class Adb:
    def __init__(self, serial, verbose=True):
        self.serial = serial
        self.verbose = verbose

    def run(self, args, timeout=10.0, _retry=True):
        cmd = ["adb"]
        if self.serial:
            cmd += ["-s", self.serial]
        cmd += args
        try:
            p = subprocess.run(cmd, capture_output=True, text=True,
                               timeout=timeout)
            rc, out, err = p.returncode, p.stdout, p.stderr
        except subprocess.TimeoutExpired:
            rc, out, err = 124, "", "timeout"
        except FileNotFoundError:
            raise SystemExit("adb not found in PATH")

        if (rc != 0 and _retry and ":" in self.serial
                and self._transport_error(out + err)):
            self.host(["connect", self.serial], timeout=6)
            time.sleep(0.2)
            return self.run(args, timeout=timeout, _retry=False)
        return rc, out, err

    def shell(self, command, timeout=10.0):
        return self.run(["shell", command], timeout=timeout)

    def host(self, args, timeout=10.0):
        cmd = ["adb"] + args
        try:
            p = subprocess.run(cmd, capture_output=True, text=True,
                               timeout=timeout)
            return p.returncode, p.stdout, p.stderr
        except subprocess.TimeoutExpired:
            return 124, "", "timeout"

    @staticmethod
    def _transport_error(text):
        t = (text or "").lower()
        return any(s in t for s in (
            "device not found", "device offline", "device still",
            "error: closed", "cannot connect", "no devices/emulators"))

    def state(self):
        rc, out, _ = self.run(["get-state"], timeout=5, _retry=False)
        return out.strip() if rc == 0 else "offline"

    def alive(self):
        rc, out, _ = self.shell("echo __ok__", timeout=4)
        return rc == 0 and "__ok__" in out

    def connect(self, target=None, timeout=5.0):
        tgt = target or self.serial
        rc, out, err = self.host(["connect", tgt], timeout=timeout)
        text = (out + err).lower()
        return rc == 0 and "connected to" in text and "failed" not in text

    def ensure(self, attempts=3):
        for _ in range(attempts):
            if self.alive():
                return True
            if ":" in self.serial:
                self.connect()
            time.sleep(0.3)
        return self.alive()


# --------------------------------------------------------------------------
# parsers
# --------------------------------------------------------------------------

def parse_focus(text):
    m = FOCUS_RE.search(text or "")
    if not m:
        return None, None
    return m.group(1), m.group(2)


def parse_focused_activity(text):
    m = FOCUSED_ACT_RE.search(text or "")
    if not m:
        return None, None
    return m.group(1), m.group(2)


def parse_kv(text):
    out = {}
    for line in (text or "").splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    return out


def parse_am_start(text):
    res = {"status": None, "activity": None, "total_time_ms": None,
           "wait_time_ms": None, "this_time_ms": None, "raw": (text or "").strip()}
    for line in (text or "").splitlines():
        line = line.strip()
        if line.startswith("Status:"):
            res["status"] = line.split(":", 1)[1].strip()
        elif line.startswith("Activity:"):
            res["activity"] = line.split(":", 1)[1].strip()
        elif line.startswith("TotalTime:"):
            m = re.search(r"(\d+)", line)
            res["total_time_ms"] = int(m.group(1)) if m else None
        elif line.startswith("WaitTime:"):
            m = re.search(r"(\d+)", line)
            res["wait_time_ms"] = int(m.group(1)) if m else None
        elif line.startswith("ThisTime:"):
            m = re.search(r"(\d+)", line)
            res["this_time_ms"] = int(m.group(1)) if m else None
    return res


def parse_gfxinfo(text):
    out = {"total_frames": None, "janky_frames": None, "janky_percent": None,
           "p50_ms": None, "p90_ms": None, "p95_ms": None, "p99_ms": None,
           "missed_vsync": None, "slow_ui_thread": None,
           "high_input_latency": None, "slow_bitmap_uploads": None,
           "slow_issue_draw_commands": None}
    if not text:
        return out
    patterns = {
        "total_frames": r"Total frames rendered:\s*(\d+)",
        "janky_frames": r"Janky frames:\s*(\d+)",
        "janky_percent": r"Janky frames:\s*\d+\s*\(([\d.]+)%\)",
        "p50_ms": r"50th percentile:\s*(\d+)ms",
        "p90_ms": r"90th percentile:\s*(\d+)ms",
        "p95_ms": r"95th percentile:\s*(\d+)ms",
        "p99_ms": r"99th percentile:\s*(\d+)ms",
        "missed_vsync": r"Number Missed Vsync:\s*(\d+)",
        "slow_ui_thread": r"Number Slow UI thread:\s*(\d+)",
        "high_input_latency": r"Number High input latency:\s*(\d+)",
        "slow_bitmap_uploads": r"Number Slow bitmap uploads:\s*(\d+)",
        "slow_issue_draw_commands": r"Number Slow issue draw commands:\s*(\d+)",
    }
    for key, pat in patterns.items():
        m = re.search(pat, text)
        if m:
            out[key] = float(m.group(1)) if key == "janky_percent" else int(m.group(1))
    return out


# --------------------------------------------------------------------------
# boot timeline sampler
# --------------------------------------------------------------------------

PROBE_CMD = (
    "echo B=$(getprop sys.boot_completed); "
    "echo U=$(cut -d' ' -f1 /proc/uptime); "
    "echo L=$(cut -d' ' -f1 /proc/loadavg); "
    "dumpsys window | grep -m1 mCurrentFocus; "
    "dumpsys activity activities | grep -m1 mFocusedActivity"
)


def sample_boot(adb, t0, timeout=9.0):
    started = time.monotonic()
    rc, out, err = adb.shell(PROBE_CMD, timeout=timeout)
    ended = time.monotonic()
    rec = {
        "t": round(ended - t0, 3),
        "boot_completed": None,
        "uptime_s": None,
        "load1": None,
        "focus_pkg": None,
        "focus_activity": None,
        "resumed_pkg": None,
        "resumed_activity": None,
        "latency_ms": round((ended - started) * 1000),
        "error": None,
    }
    if rc != 0:
        rec["error"] = (err or out or f"rc={rc}").strip()[:160]
        return rec
    kv = parse_kv(out)
    for key, field, cast in (("B", "boot_completed", int),
                             ("U", "uptime_s", float),
                             ("L", "load1", float)):
        try:
            rec[field] = cast(kv.get(key, ""))
        except ValueError:
            pass
    rec["focus_pkg"], rec["focus_activity"] = parse_focus(out)
    rec["resumed_pkg"], rec["resumed_activity"] = parse_focused_activity(out)
    return rec


def verify_ui(adb):
    rc, out, _ = adb.shell("dumpsys window | grep -m1 mCurrentFocus", timeout=7)
    pkg, _ = parse_focus(out)
    return rc == 0 and pkg == DUMBTV_PKG


# --------------------------------------------------------------------------
# boot forensics (recovers the pre-ADB part of the boot)
# --------------------------------------------------------------------------

def capture_boot_logs(adb):
    """Grab the still-fresh event/main buffers right after adb comes back."""
    rc, ev, _ = adb.shell("logcat -b events -d -v epoch", timeout=25)
    events = []
    if rc == 0:
        for line in ev.splitlines():
            if ("boot_progress" in line or "sf_stop_bootanim" in line
                    or "wm_boot_animation_done" in line
                    or ("sf_frame_dur" in line and "BootAnimation" in line)
                    or ("am_proc_start" in line
                        and ("launcher" in line or "dumbtv" in line))):
                events.append(line.strip())
    rc, mn, _ = adb.shell("logcat -d -v epoch", timeout=30)
    marks = []
    if rc == 0:
        for line in mn.splitlines():
            if ("Displayed com.amazon.tv.launcher" in line
                    or "Displayed tv.dumbtv.home" in line
                    or ("ActivityManager: Start proc" in line
                        and ("launcher" in line or "dumbtv" in line))):
                marks.append(line.strip())
    # Fire OS 6's FireTvWmsCallback logs why it stopped BootAnimation in the
    # system buffer: "real home sent signal" vs "timer elapsed ...".
    rc, sy, _ = adb.shell(
        "logcat -b system -d -v epoch | grep FireTvWmsCallback", timeout=25)
    callbacks = []
    if rc == 0:
        for line in sy.splitlines():
            if "FireTvWmsCallback" in line:
                callbacks.append(line.strip())
    return {"boot_events": events[-60:], "display_marks": marks[-30:],
            "wms_callback": callbacks[-10:]}


def capture_boot_trace(adb):
    """Pull the HomeBridge v3 trace file (readable by `adb shell cat`, no root/run-as).

    Falls back to `adb pull` if `cat` is unavailable. Returns the raw text + parsed rows.
    """
    text = ""
    rc, out, _ = adb.shell(f"cat {BOOT_TRACE_PATH}", timeout=8)
    if rc == 0 and "elapsedRealtime_ms" in (out or ""):
        text = out
    else:
        tmp = tempfile.NamedTemporaryFile(suffix=".tsv", delete=False)
        tmp.close()
        try:
            adb.run(["pull", BOOT_TRACE_PATH, tmp.name], timeout=10)
            if os.path.exists(tmp.name) and os.path.getsize(tmp.name) > 0:
                with open(tmp.name, encoding="utf-8", errors="replace") as fh:
                    text = fh.read()
        except OSError:
            text = ""
        finally:
            try:
                os.unlink(tmp.name)
            except OSError:
                pass
    return {"path": BOOT_TRACE_PATH, "text": text,
            "rows": parse_boot_trace(text)}


def parse_boot_trace(text):
    """Parse `elapsedRealtime_ms\tuptime_ms\twall_ms\tevent\textra` rows."""
    rows = []
    for line in (text or "").splitlines():
        parts = line.split("\t")
        if len(parts) < 4:
            continue
        try:
            elapsed, uptime, wall = int(parts[0]), int(parts[1]), int(parts[2])
        except ValueError:
            continue        # header
        rows.append({
            "elapsed_ms": elapsed,
            "uptime_ms": uptime,
            "wall_ms": wall,
            "event": parts[3].strip(),
            "extra": parts[4].strip() if len(parts) > 4 else "",
        })
    return rows


def derive_trace_forensics(rows):
    """Boot/HOME milestones from the app trace (monotonic, no NTP, no ring overflow)."""
    out = {
        "available": bool(rows),
        "event_count": len(rows or []),
        "homebridge_resume_uptime_s": None,
        "homebridge_create_uptime_s": None,
        "start_activity_ms": None,
        "first_event_uptime_s": None,
        "homekey_count": 0,
        "redirect_count": 0,
        "retry_count": 0,
        "kill_launcher_count": 0,
        "homekey_redirect_latency_ms": [],
        "events": (rows or [])[-400:],
        "notes": [],
    }
    if not rows:
        out["notes"].append("no boot_trace.tsv (HomeBridge v3 not installed, or trace disabled)")
        return out

    out["first_event_uptime_s"] = round(rows[0]["uptime_ms"] / 1000.0, 3)
    for row in rows:
        event, extra = row["event"], row["extra"]
        if event == "ACTIVITY_RESUME" and out["homebridge_resume_uptime_s"] is None:
            out["homebridge_resume_uptime_s"] = round(row["uptime_ms"] / 1000.0, 3)
        elif event == "ACTIVITY_CREATE" and out["homebridge_create_uptime_s"] is None:
            out["homebridge_create_uptime_s"] = round(row["uptime_ms"] / 1000.0, 3)
        elif event in ("START_ACTIVITY_END", "BOOT_START_ACTIVITY") \
                and out["start_activity_ms"] is None:
            # BOOT_START_ACTIVITY carries "<component> <n>ms" (the cold-JVM start cost);
            # START_ACTIVITY_END is the in-process variant. Both are valid.
            m = re.search(r"(\d+)ms", extra)
            if m:
                out["start_activity_ms"] = int(m.group(1))
        elif event == "HOMEKEY_RECEIVED":
            out["homekey_count"] += 1
        elif event == "REDIRECT_SENT":
            out["redirect_count"] += 1
        elif event in ("REDIRECT_RETRY", "REDIRECT_DEBOUNCED"):
            out["retry_count"] += 1
        elif event == "KILL_LAUNCHER":
            out["kill_launcher_count"] += 1

    # homekey -> redirect latency on the device's own monotonic clock
    pending = None
    for row in rows:
        if row["event"] == "HOMEKEY_RECEIVED":
            pending = row["elapsed_ms"]
        elif row["event"] == "REDIRECT_SENT" and pending is not None:
            out["homekey_redirect_latency_ms"].append(row["elapsed_ms"] - pending)
            pending = None
    return out


def launcher_create_count(adb):
    """`am_create_activity` count for the Amazon launcher from the event log (§6.2 truth)."""
    rc, out, _ = adb.shell(
        "logcat -b events -d -v epoch | "
        "grep -c 'am_create_activity.*com.amazon.tv.launcher'", timeout=15)
    m = re.search(r"(\d+)\s*$", out or "")
    return int(m.group(1)) if m else None


def derive_boot_forensics(samples, logs):
    forensics = {
        "boot_instant_offset_s": None,
        "stages": {},
        "proc_start_estimates_s": {},
        "t_boot_completed_derived_s": None,
        "t_screen_on_derived_s": None,
        "t_ams_ready_derived_s": None,
        "launcher_proc_start_s": None,
        "amazon_visible_from_screen_on_s": None,
        "amazon_visible_from_launcher_proc_s": None,
        "dumbtv_after_screen_on_s": None,
        "wm_boot_animation_done_uptime_s": None,
        "wm_boot_animation_done_t_s": None,
        "t_logo_gone_derived_s": None,
        "bootanim_frame_count": None,
        "bootanim_stop_reason": None,
        "sf_frame_dur_bootanim": [],
        "wms_callback_lines": [],
        "raw_boot_events": (logs or {}).get("boot_events", []),
        "raw_display_marks": (logs or {}).get("display_marks", []),
        "notes": [],
    }
    offsets = [s["t"] - s["uptime_s"] for s in samples
               if s.get("uptime_s") is not None]
    raw_events = (logs or {}).get("boot_events", [])
    if offsets:
        off = statistics.median(offsets)
        forensics["boot_instant_offset_s"] = round(off, 3)
        start_epoch = start_uptime = None
        for line in raw_events:
            m = BOOT_EVENT_RE.match(line)
            if not m:
                continue
            name, uptime_ms = m.group(2), int(m.group(3))
            uptime_s = round(uptime_ms / 1000.0, 3)
            forensics["stages"][name] = {
                "uptime_s": uptime_s,
                "t_s": round(off + uptime_s, 3),
            }
            if name == "boot_progress_start":
                start_epoch = float(m.group(1))
                start_uptime = uptime_s

        # am_proc_start lines are logged with wall clock, which is skewed
        # before NTP; the delta from boot_progress_start is still valid.
        if start_epoch is not None:
            for line in raw_events:
                m = EVENT_LINE_RE.match(line)
                if not m or m.group(2) != "am_proc_start":
                    continue
                epoch = float(m.group(1))
                delta = epoch - start_epoch
                if delta < 0 or delta > 60:
                    continue
                payload = m.group(3)
                inner = payload.strip("[]")
                parts = [p.strip() for p in inner.split(",")]
                if len(parts) < 5:
                    continue
                pkg = parts[3]
                t_est = round(off + start_uptime + delta, 3)
                forensics["proc_start_estimates_s"][pkg] = t_est

        if "boot_progress_enable_screen" in forensics["stages"]:
            forensics["t_screen_on_derived_s"] = forensics["stages"][
                "boot_progress_enable_screen"]["t_s"]
            forensics["t_boot_completed_derived_s"] = forensics[
                "t_screen_on_derived_s"]
        if "boot_progress_ams_ready" in forensics["stages"]:
            forensics["t_ams_ready_derived_s"] = forensics["stages"][
                "boot_progress_ams_ready"]["t_s"]
        wm_done = forensics["stages"].get("wm_boot_animation_done")
        if wm_done:
            forensics["wm_boot_animation_done_uptime_s"] = wm_done["uptime_s"]
            forensics["wm_boot_animation_done_t_s"] = wm_done["t_s"]
            forensics["t_logo_gone_derived_s"] = wm_done["t_s"]
        forensics["launcher_proc_start_s"] = forensics[
            "proc_start_estimates_s"].get(LAUNCHER_PKG)
    else:
        forensics["notes"].append("No /proc/uptime samples; cannot anchor stages.")

    # BootAnimation frame count from SurfaceFlinger's sf_frame_dur event
    # (window, then 7 frame-duration histogram buckets; frame count is the sum).
    frame_lines = []
    frame_count = None
    for line in raw_events:
        m = SF_FRAME_DUR_BOOTANIM_RE.search(line)
        if not m:
            continue
        frame_lines.append(line.strip())
        buckets = [int(v) for v in re.findall(r"-?\d+", m.group(1))]
        if buckets:
            frame_count = sum(buckets)
    forensics["sf_frame_dur_bootanim"] = frame_lines
    forensics["bootanim_frame_count"] = frame_count

    # FireTvWmsCallback stop reason from logcat -b system.
    wms_lines = list((logs or {}).get("wms_callback") or [])
    forensics["wms_callback_lines"] = wms_lines
    stop_reason = None
    for line in wms_lines:
        low = line.lower()
        if "real home sent signal" in low:
            stop_reason = "real_home_signal"
        elif "timer elapsed" in low:
            stop_reason = "timer_elapsed"
        elif "stopping boot animation" in low:
            stop_reason = "unknown"
    forensics["bootanim_stop_reason"] = stop_reason

    if forensics["t_screen_on_derived_s"] is not None:
        amazon_last = next((s["t"] for s in reversed(samples)
                            if LAUNCHER_PKG in (s.get("focus_pkg"),
                                                s.get("resumed_pkg"))), None)
        if amazon_last is not None:
            forensics["amazon_visible_from_screen_on_s"] = round(
                amazon_last - forensics["t_screen_on_derived_s"], 2)
            if forensics["launcher_proc_start_s"] is not None:
                forensics["amazon_visible_from_launcher_proc_s"] = round(
                    amazon_last - forensics["launcher_proc_start_s"], 2)
        dumb = next((s["t"] for s in samples
                     if s.get("focus_pkg") == DUMBTV_PKG), None)
        if dumb is not None:
            forensics["dumbtv_after_screen_on_s"] = round(
                dumb - forensics["t_screen_on_derived_s"], 2)
    return forensics


def derive_reboot_metrics(samples, t0):
    m = {
        "t_adb_ready": samples[0]["t"] if samples else None,
        "t_boot_completed": None,
        "first_window_pkg": None,
        "first_window_component": None,
        "t_first_window": None,
        "amazon_home_seen": False,
        "amazon_home_first_s": None,
        "amazon_home_last_s": None,
        "amazon_home_duration_s": None,
        "amazon_home_samples": 0,
        "t_dumbtv_focused": None,
        "t_launcher_usable": None,
        "t_cpu_settled": None,
        "load_at_boot_plus_60": None,
        "load_at_boot_plus_90": None,
        "samples": len(samples),
        "notes": [],
    }
    amazon = []
    for s in samples:
        if s.get("boot_completed") == 1 and m["t_boot_completed"] is None:
            m["t_boot_completed"] = s["t"]

        focus, resumed = s.get("focus_pkg"), s.get("resumed_pkg")
        if focus and m["first_window_pkg"] is None:
            m["first_window_pkg"] = focus
            m["first_window_component"] = s.get("focus_activity")
            m["t_first_window"] = s["t"]
        if LAUNCHER_PKG in (focus, resumed):
            m["amazon_home_seen"] = True
            m["amazon_home_samples"] += 1
            amazon.append(s["t"])
            if m["amazon_home_first_s"] is None:
                m["amazon_home_first_s"] = s["t"]
            m["amazon_home_last_s"] = s["t"]
        if focus == DUMBTV_PKG and m["t_dumbtv_focused"] is None:
            m["t_dumbtv_focused"] = s["t"]
        if (m["t_cpu_settled"] is None and s.get("load1") is not None
                and s["load1"] < 1.5 and s.get("boot_completed") == 1):
            m["t_cpu_settled"] = s["t"]

    if amazon:
        m["amazon_home_duration_s"] = round(amazon[-1] - amazon[0], 3)

    if m["t_boot_completed"] is not None:
        for offset, key in ((60, "load_at_boot_plus_60"),
                            (90, "load_at_boot_plus_90")):
            target = m["t_boot_completed"] + offset
            best = min((s for s in samples if s.get("load1") is not None),
                       key=lambda s: abs(s["t"] - target), default=None)
            if best is not None and abs(best["t"] - target) <= 6:
                m[key] = {"at_s": best["t"], "load1": best["load1"]}

    if m["t_boot_completed"] is None:
        m["notes"].append(
            "sys.boot_completed never reached 1 during the sampling window.")
    if m["t_dumbtv_focused"] is None:
        m["notes"].append(
            "tv.dumbtv.home was never observed as mCurrentFocus (null).")
    m["notes"].append(
        "sys.boot_completed was already 1 at t_adb_ready; the event-log "
        "forensics recover the pre-ADB milestones.")
    return m


# --------------------------------------------------------------------------
# reboot procedure
# --------------------------------------------------------------------------

def scan_lan(host, port=5555, timeout=0.25, workers=64):
    prefix = host.rsplit(".", 1)[0]

    def probe(i):
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.settimeout(timeout)
        try:
            return f"{prefix}.{i}:{port}" if s.connect_ex(
                (f"{prefix}.{i}", port)) == 0 else None
        finally:
            s.close()

    found = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        for res in ex.map(probe, range(1, 255)):
            if res:
                found.append(res)
    return found


def _tcp_open(host, port, timeout=0.3):
    """Tight TCP probe: only ask `adb connect` when :5555 is actually listening."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    try:
        return sock.connect_ex((host, port)) == 0
    except OSError:
        return False
    finally:
        sock.close()


def reconnect(adb, target, t0, allow_scan=True):
    # Round 2 (§6.1): do NOT wait 40 s for the dying transport before trying to connect. That
    # floor is why t_adb_ready was always >= 41 s. Three seconds max, then disconnect and probe.
    deadline = time.monotonic() + 3.0
    while time.monotonic() < deadline and adb.state() == "device":
        time.sleep(0.2)

    if ":" in target:
        adb.host(["disconnect", target], timeout=5)

    def split(tgt):
        host, _, port_s = tgt.partition(":")
        try:
            port = int(port_s or 5555)
        except ValueError:
            port = 5555
        return host, port

    candidates = [target]
    scanned = False
    last_err = ""
    while time.monotonic() - t0 < ADB_RECONNECT_TIMEOUT_S:
        elapsed = time.monotonic() - t0
        if allow_scan and not scanned and elapsed >= ADB_FALLBACK_AFTER_S:
            scanned = True
            log(f"  no adb at +{elapsed:.1f}s, scanning LAN for :5555 ...")
            try:
                found = scan_lan(target.split(":")[0])
            except Exception as exc:  # noqa: BLE001
                found = []
                log(f"  LAN scan failed: {exc}")
            for host_port in found:
                if host_port not in candidates:
                    candidates.append(host_port)
            log(f"  LAN scan candidates: {candidates}")

        drop = []
        for tgt in list(candidates):
            if ":" not in tgt:
                # USB transport: no TCP probe and no `adb connect`; just poll liveness.
                if adb.alive():
                    return tgt, time.monotonic() - t0
                last_err = f"{tgt} not alive"
                continue
            host, port = split(tgt)
            if not _tcp_open(host, port):
                last_err = f"{tgt} :{port} closed"
                continue
            if adb.connect(tgt):
                adb.serial = tgt
                if adb.alive():
                    rc, out, _ = adb.shell("getprop ro.product.model", timeout=4)
                    if rc == 0 and "AFTMM" in out:
                        return tgt, time.monotonic() - t0
                    last_err = f"{tgt} is not AFTMM ({out.strip()})"
                    if tgt != target:
                        adb.host(["disconnect", tgt], timeout=4)
                        drop.append(tgt)
                else:
                    # `adb connect` can print "connected to" while the transport
                    # is still offline (typical right after a reboot). Drop the
                    # stale transport before the next attempt, otherwise the
                    # retry keeps hitting the same offline socket.
                    last_err = f"{tgt} connected but offline"
                    adb.host(["disconnect", tgt], timeout=4)
            else:
                last_err = f"connect {tgt} failed"
        for tgt in drop:
            if tgt in candidates:
                candidates.remove(tgt)
        time.sleep(0.15)

    raise RuntimeError(
        f"device did not come back within {ADB_RECONNECT_TIMEOUT_S}s "
        f"(last: {last_err})")


def cold_reboot_trial(adb, target, index, allow_scan=True):
    log(f"REBOOT {index}: issuing `adb reboot` ...")
    t0 = time.monotonic()
    adb.run(["reboot"], timeout=40)
    new_target, t_ready = reconnect(adb, target, t0, allow_scan=allow_scan)
    log(f"REBOOT {index}: adb ready at +{t_ready:.2f}s on {new_target}")
    return t0, t_ready, new_target


def run_boot_sampling(adb, t0, t_ready, do_verify=True):
    samples = []
    logs_holder = {}
    t_launcher_usable = None
    settle_deadline = None

    # Round 2 (§6.2/§6.3): both forensic captures start BEFORE the first 0.25 s sample.
    #   * logcat -b events: grab it while the ring still holds the pre-ADB milestones
    #   * boot_trace.tsv: monotonic + uptime, immune to ring eviction and to the NTP step
    def _grab_logs():
        try:
            logs_holder["logs"] = capture_boot_logs(adb)
        except Exception as exc:  # noqa: BLE001
            logs_holder["error"] = str(exc)

    def _grab_trace():
        try:
            logs_holder["trace"] = capture_boot_trace(adb)
        except Exception as exc:  # noqa: BLE001
            logs_holder["trace_error"] = str(exc)

    log(f"  forensics capture started at +{t_ready:.2f}s (events + boot_trace.tsv)")
    threading.Thread(target=_grab_logs, daemon=True).start()
    threading.Thread(target=_grab_trace, daemon=True).start()

    while True:
        t = time.monotonic() - t0
        if t > MAX_BOOT_SAMPLE_S:
            break
        rec = sample_boot(adb, t0)
        samples.append(rec)

        boot_t = next((s["t"] for s in samples
                       if s.get("boot_completed") == 1), None)
        dumb_t = next((s["t"] for s in samples
                       if s.get("focus_pkg") == DUMBTV_PKG), None)

        if (do_verify and t_launcher_usable is None and boot_t is not None
                and dumb_t is not None and rec.get("focus_pkg") == DUMBTV_PKG):
            if verify_ui(adb):
                t_launcher_usable = time.monotonic() - t0
                log(f"  launcher usable at +{t_launcher_usable:.2f}s")

        if boot_t is not None and dumb_t is not None:
            if settle_deadline is None:
                settle_deadline = max(boot_t + 60.0, dumb_t + 30.0)
            if t >= settle_deadline:
                break

        spent = time.monotonic() - t0 - t
        time.sleep(max(0.0, 0.25 - spent))

    # give the two background captures a chance to finish
    for _ in range(120):
        logs_done = "logs" in logs_holder or "error" in logs_holder
        trace_done = "trace" in logs_holder or "trace_error" in logs_holder
        if logs_done and trace_done:
            break
        time.sleep(0.5)

    # Re-read the boot logs at the end of the sampling window: the boot
    # animation can finish (wm_boot_animation_done / sf_frame_dur) and
    # FireTvWmsCallback can log its stop reason AFTER adb first reconnects
    # (e.g. the stock 60 s timer path). Merge by exact line.
    logs = logs_holder.get("logs")
    late_logs_error = None
    try:
        late_logs = capture_boot_logs(adb)
        if logs:
            for key in ("boot_events", "display_marks", "wms_callback"):
                merged = list(logs.get(key) or [])
                seen = set(merged)
                for line in late_logs.get(key) or []:
                    if line not in seen:
                        merged.append(line)
                        seen.add(line)
                logs[key] = merged
        else:
            logs = late_logs
            logs_holder["logs"] = logs
    except Exception as exc:  # noqa: BLE001
        late_logs_error = str(exc)

    metrics = derive_reboot_metrics(samples, t0)
    if logs:
        metrics["boot_forensics"] = derive_boot_forensics(samples, logs)
        log(f"  boot forensics: {len(logs['boot_events'])} boot events, "
            f"{len(logs['display_marks'])} display marks")
        bf = metrics["boot_forensics"]
        log(f"  boot forensics: wm_boot_animation_done="
            f"{bf.get('wm_boot_animation_done_uptime_s')}s "
            f"logo_gone~{bf.get('t_logo_gone_derived_s')}s "
            f"bootanim_frames={bf.get('bootanim_frame_count')} "
            f"stop_reason={bf.get('bootanim_stop_reason')}")
    elif "error" in logs_holder:
        metrics.setdefault("notes", []).append(
            f"logcat capture failed: {logs_holder['error']}")
    if late_logs_error:
        metrics.setdefault("notes", []).append(
            f"late boot log re-read failed: {late_logs_error}")

    trace = logs_holder.get("trace")
    trace_rows = list((trace or {}).get("rows") or [])
    # The early capture can predate the HOME handoff (adbd is often up before boot completes), so
    # read the file once more at the end of the window and merge. The trace is appended by the app;
    # elapsedRealtime_ms makes the merge order deterministic.
    try:
        late = capture_boot_trace(adb)
        seen = {(r["elapsed_ms"], r["event"], r["extra"]) for r in trace_rows}
        added = 0
        for row in late["rows"]:
            key = (row["elapsed_ms"], row["event"], row["extra"])
            if key not in seen:
                trace_rows.append(row)
                seen.add(key)
                added += 1
        trace_rows.sort(key=lambda r: (r["elapsed_ms"], r["event"]))
        if added:
            log(f"  boot trace: +{added} events from the late re-read")
    except Exception as exc:  # noqa: BLE001
        metrics.setdefault("notes", []).append(f"late boot trace re-read failed: {exc}")

    if trace or trace_rows:
        derived = derive_trace_forensics(trace_rows)
        metrics["boot_trace"] = derived
        if derived["available"]:
            log(f"  boot trace: {derived['event_count']} events, "
                f"bridge resume @ {derived['homebridge_resume_uptime_s']}s uptime, "
                f"startActivity={derived['start_activity_ms']}ms, "
                f"homekeys={derived['homekey_count']}")
        else:
            log(f"  boot trace: unavailable ({BOOT_TRACE_PATH})")
    elif "trace_error" in logs_holder:
        metrics.setdefault("notes", []).append(
            f"boot trace capture failed: {logs_holder['trace_error']}")
    if t_launcher_usable is not None:
        metrics["t_launcher_usable"] = round(t_launcher_usable, 3)
    elif metrics["t_dumbtv_focused"] is not None:
        bt = metrics["t_boot_completed"]
        if bt is not None and metrics["t_dumbtv_focused"] >= bt:
            metrics["t_launcher_usable"] = metrics["t_dumbtv_focused"]
            metrics["notes"].append(
                "t_launcher_usable fell back to t_dumbtv_focused.")
    return samples, metrics


def settle_extension(adb, t0, metrics, target_s=90.0):
    bt = metrics.get("t_boot_completed")
    if bt is None:
        return
    deadline = bt + target_s
    if time.monotonic() - t0 >= deadline:
        return
    log(f"  settle probe until +{deadline:.1f}s ...")
    while time.monotonic() - t0 < deadline:
        rc, out, _ = adb.shell("cat /proc/loadavg", timeout=5)
        if rc == 0:
            try:
                load1 = float(out.split()[0])
            except (ValueError, IndexError):
                load1 = None
            t = time.monotonic() - t0
            if load1 is not None:
                if metrics["t_cpu_settled"] is None and load1 < 1.5:
                    metrics["t_cpu_settled"] = round(t, 3)
                for offset, key in ((60, "load_at_boot_plus_60"),
                                    (90, "load_at_boot_plus_90")):
                    if abs(t - (bt + offset)) <= 2.5:
                        metrics[key] = {"at_s": round(t, 3), "load1": load1}
        time.sleep(2.0)


# --------------------------------------------------------------------------
# steady state
# --------------------------------------------------------------------------

def steady_state(adb):
    log("steady-state snapshot ...")
    snap = {"taken_at": iso_now()}

    rc, out, _ = adb.shell("cat /proc/meminfo", timeout=8)
    mem = {}
    for line in out.splitlines():
        if ":" in line:
            k, v = line.split(":", 1)
            m = re.match(r"\s*(\d+)\s*kB", v)
            if m:
                mem[k.strip()] = int(m.group(1))
    total = mem.get("MemTotal")
    free = mem.get("MemFree")
    avail = mem.get("MemAvailable")
    buffers = mem.get("Buffers", 0)
    cached = mem.get("Cached", 0)
    swap_total = mem.get("SwapTotal", 0)
    swap_free = mem.get("SwapFree", 0)
    snap["mem_total_mb"] = round(total / 1024, 1) if total else None
    snap["mem_free_mb"] = round(free / 1024, 1) if free else None
    snap["mem_available_mb"] = round(avail / 1024, 1) if avail else None
    snap["mem_free_plus_buffers_cached_mb"] = round(
        (free + buffers + cached) / 1024, 1) if free is not None else None
    snap["swap_total_mb"] = round(swap_total / 1024, 1)
    snap["swap_used_mb"] = round((swap_total - swap_free) / 1024, 1)
    snap["mem_used_mb"] = round((total - free - buffers - cached) / 1024, 1) \
        if total else None

    rc, out, _ = adb.shell("cat /proc/loadavg", timeout=5)
    parts = out.split()
    if len(parts) >= 3:
        snap["loadavg_1m"] = float(parts[0])
        snap["loadavg_5m"] = float(parts[1])
        snap["loadavg_15m"] = float(parts[2])
        snap["proc_runnable_total"] = parts[3] if len(parts) > 3 else None

    rc, out, _ = adb.shell("ps | wc -l", timeout=6)
    try:
        snap["process_count"] = max(0, int(out.strip()) - 1)
    except ValueError:
        snap["process_count"] = None

    rc, out, _ = adb.shell("ps | grep -c '^u0_'", timeout=6)
    try:
        snap["app_process_count"] = int(out.strip())
    except ValueError:
        snap["app_process_count"] = None

    rc, out, _ = adb.shell(
        'dumpsys activity services | grep -c "ServiceRecord{"', timeout=10)
    try:
        snap["running_services_count"] = int(out.strip())
    except ValueError:
        snap["running_services_count"] = None

    rc, out, _ = adb.shell(
        'dumpsys jobscheduler | grep -c "^  JOB #"', timeout=10)
    try:
        snap["jobscheduler_jobs_count"] = int(out.strip())
    except ValueError:
        snap["jobscheduler_jobs_count"] = None

    rc, out, _ = adb.shell("pm list packages -e | wc -l", timeout=10)
    try:
        snap["enabled_packages_count"] = int(out.strip())
    except ValueError:
        snap["enabled_packages_count"] = None

    rc, out, _ = adb.shell("pm list packages -d | wc -l", timeout=10)
    try:
        snap["disabled_packages_count"] = int(out.strip())
    except ValueError:
        snap["disabled_packages_count"] = None

    rc, out, _ = adb.shell("pm list packages | wc -l", timeout=10)
    try:
        snap["total_packages_count"] = int(out.strip())
    except ValueError:
        snap["total_packages_count"] = None

    rc, out, _ = adb.shell(
        "cmd package query-receivers --brief -a "
        "android.intent.action.BOOT_COMPLETED", timeout=10)
    comps = re.findall(r"^\s+([A-Za-z0-9_.]+)/(\S+)$", out, re.M)
    snap["boot_receiver_components_count"] = len(comps)
    snap["boot_receivers_count"] = len({p for p, _ in comps})
    return snap


# --------------------------------------------------------------------------
# key events / focus helpers
# --------------------------------------------------------------------------

def key(adb, code, timeout=8):
    return adb.shell(f"input keyevent {code}", timeout=timeout)


def calibrate_input(adb, n=5):
    """Measure the `input` tool startup+inject cost (KEYCODE_UNKNOWN is inert)."""
    vals = []
    for _ in range(n):
        rc, out, _ = adb.shell(
            "u1=$(cut -d' ' -f1 /proc/uptime); input keyevent 0; "
            "u2=$(cut -d' ' -f1 /proc/uptime); echo $u1 $u2", timeout=10)
        parts = out.split()
        if len(parts) == 2:
            try:
                vals.append((float(parts[1]) - float(parts[0])) * 1000)
            except ValueError:
                pass
    return round(median(vals), 1) if vals else None


def key_async(adb, code, timeout=8):
    """Inject a key without blocking the polling loop (input startup ~0.1-1 s)."""
    th = threading.Thread(
        target=lambda: adb.shell(f"input keyevent {code}", timeout=timeout),
        daemon=True)
    th.start()
    return th


def focus_now(adb):
    rc, out, _ = adb.shell("dumpsys window | grep -m1 mCurrentFocus", timeout=6)
    return parse_focus(out)[0]


def wait_focus(adb, pkg, timeout=8.0, interval=0.1):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if focus_now(adb) == pkg:
            return True
        time.sleep(interval)
    return False


def go_home(adb, timeout=8.0):
    key(adb, "KEYCODE_HOME")
    return wait_focus(adb, DUMBTV_PKG, timeout=timeout)


def wake_and_home(adb, attempts=3):
    """Make sure the TV is awake and dumbtv home is focused."""
    for _ in range(attempts):
        key(adb, "KEYCODE_WAKEUP")
        time.sleep(0.3)
        if focus_now(adb) == DUMBTV_PKG:
            return True
        key(adb, "KEYCODE_HOME")
        time.sleep(0.8)
        if focus_now(adb) == DUMBTV_PKG:
            return True
        # dismiss a keyguard/doze overlay that can swallow the HOME key
        key(adb, "KEYCODE_BACK")
        time.sleep(0.5)
    return focus_now(adb) == DUMBTV_PKG


# --------------------------------------------------------------------------
# benchmarks
# --------------------------------------------------------------------------

def run_wake_script(adb):
    """Push + launch the detached on-device wake/focus logger."""
    path = "/data/local/tmp/dumbtv_wake.sh"
    tmp = tempfile.NamedTemporaryFile("w", suffix=".sh", delete=False)
    tmp.write(WAKE_SCRIPT)
    tmp.close()
    try:
        rc, out, err = adb.run(["push", tmp.name, path], timeout=10)
        if "1 file pushed" not in out and rc != 0:
            log(f"  wake script push failed: {out} {err}")
        adb.shell(f"chmod 755 {path}; rm -f /data/local/tmp/dumbtv_wake.log",
                  timeout=6)
        rc, out, _ = adb.shell(
            f"nohup {path} >/dev/null 2>&1 & echo __WAKE_STARTED__", timeout=6)
        return "__WAKE_STARTED__" in out
    finally:
        os.unlink(tmp.name)


def read_wake_log(adb):
    rc, out, _ = adb.shell("cat /data/local/tmp/dumbtv_wake.log", timeout=8)
    return out if rc == 0 else ""


def parse_wake_log(text):
    t0 = None
    samples = []
    for line in (text or "").splitlines():
        parts = line.split("|")
        if len(parts) < 2:
            continue
        if parts[0] == "T0":
            try:
                t0 = float(parts[1])
            except ValueError:
                pass
            continue
        if parts[0] == "T1":
            continue
        if len(parts) != 3:
            continue
        try:
            uptime = float(parts[0])
        except ValueError:
            continue
        m = WAKE_RE.search(parts[1])
        pkg, act = parse_focus(parts[2])
        samples.append({
            "uptime_s": uptime,
            "wakefulness": m.group(1) if m else None,
            "focus_pkg": pkg,
            "focus_activity": act,
        })
    out = {"t0_uptime_s": t0, "samples": samples,
           "wake_to_dumbtv_ms": None, "first_awake_ms": None,
           "amazon_home_seen_on_wake": False,
           "first_focus_pkg": None}
    if samples and out["first_focus_pkg"] is None:
        out["first_focus_pkg"] = samples[0]["focus_pkg"]
    if t0 is None:
        return out
    for s in samples:
        ms = round((s["uptime_s"] - t0) * 1000)
        if s["wakefulness"] == "Awake" and out["first_awake_ms"] is None:
            out["first_awake_ms"] = ms
        if s["focus_pkg"] == LAUNCHER_PKG:
            out["amazon_home_seen_on_wake"] = True
        if (s["wakefulness"] == "Awake" and s["focus_pkg"] == DUMBTV_PKG
                and out["wake_to_dumbtv_ms"] is None):
            out["wake_to_dumbtv_ms"] = ms
            break
    return out


def bench_sleep_wake(adb, trials=3, input_startup_ms=None):
    log(f"sleep/wake benchmark ({trials} trials, on-device logger) ...")
    results = []
    for i in range(1, trials + 1):
        pre_ok = wake_and_home(adb)
        if not pre_ok:
            log("  pre-sleep: dumbtv not focused, retrying after 3 s")
            time.sleep(3.0)
            pre_ok = wake_and_home(adb)
        pre_focus = focus_now(adb)
        if not pre_ok:
            log(f"  WARN: pre-sleep focus is {pre_focus}, not {DUMBTV_PKG}")
        started = run_wake_script(adb)
        if not started:
            log("  WARN: on-device wake script did not start")
        t_sleep = time.monotonic()
        key(adb, "KEYCODE_SLEEP")
        time.sleep(1.0)
        rc, out, _ = adb.shell("dumpsys power | grep -m1 mWakefulness", timeout=6)
        m = WAKE_RE.search(out or "")
        asleep_1s = m.group(1) if m else None
        # script wakes at +5 s and logs for ~7 s; give it room
        time.sleep(13.0)

        t_reconnect = time.monotonic()
        reconnected = False
        for _ in range(40):
            if adb.ensure(attempts=1):
                reconnected = True
                break
            time.sleep(0.5)
        t_back_ms = round((time.monotonic() - t_reconnect) * 1000)

        text = read_wake_log(adb) if reconnected else ""
        parsed = parse_wake_log(text)
        raw_wake = parsed["wake_to_dumbtv_ms"]
        adj_wake = (max(0, raw_wake - input_startup_ms)
                    if raw_wake is not None and input_startup_ms else raw_wake)
        entry = {
            "trial": i,
            "wake_script_started": started,
            "pre_sleep_ok": pre_ok,
            "pre_sleep_focus": pre_focus,
            "adb_reconnected_after_sleep": reconnected,
            "adb_reconnect_ms": t_back_ms,
            "asleep_after_1s": asleep_1s,
            **{k: parsed[k] for k in (
                "t0_uptime_s", "wake_to_dumbtv_ms", "first_awake_ms",
                "amazon_home_seen_on_wake", "first_focus_pkg")},
            "wake_to_dumbtv_adjusted_ms": adj_wake,
            "samples": parsed["samples"],
        }
        results.append(entry)
        log(f"  wake trial {i}: {entry['wake_to_dumbtv_ms']} ms, "
            f"awake @ {entry['first_awake_ms']} ms, "
            f"amazon flash={entry['amazon_home_seen_on_wake']}, "
            f"adb_back={t_back_ms} ms")
        # leave the TV awake and on dumbtv
        wake_and_home(adb)

    return {
        "trials": results,
        "input_startup_ms": input_startup_ms,
        "wake_to_dumbtv_ms": [r["wake_to_dumbtv_ms"] for r in results],
        "median_wake_to_dumbtv_ms": median(
            [r["wake_to_dumbtv_ms"] for r in results]),
        "median_wake_to_dumbtv_adjusted_ms": median(
            [r["wake_to_dumbtv_adjusted_ms"] for r in results]),
        "median_first_awake_ms": median(
            [r["first_awake_ms"] for r in results]),
        "amazon_flash_count": sum(
            1 for r in results if r["amazon_home_seen_on_wake"]),
    }


def bench_home_latency(adb, apps, trials=3, poll_s=8.0, input_startup_ms=None):
    log(f"HOME latency benchmark ({len(apps)} apps x {trials}) ...")
    out = {}
    for pkg, comp in apps:
        trials_out = []
        for i in range(1, trials + 1):
            wake_and_home(adb)
            adb.shell(f"am start -n {comp}", timeout=20)
            if not wait_focus(adb, pkg, timeout=8):
                log(f"  WARN: {pkg} did not gain focus before HOME trial")
            time.sleep(2.0)

            t0 = time.monotonic()
            launcher_creates_before = launcher_create_count(adb)
            key_async(adb, "KEYCODE_HOME")
            latency = None
            amazon_seen = False
            amazon_first = None
            samples = []
            deadline = t0 + poll_s
            while time.monotonic() < deadline:
                t = time.monotonic() - t0
                p = focus_now(adb)
                samples.append({"t_ms": round(t * 1000), "focus_pkg": p})
                if p == LAUNCHER_PKG:
                    if amazon_first is None:
                        amazon_first = round(t * 1000)
                    amazon_seen = True
                if p == DUMBTV_PKG and latency is None:
                    latency = round(t * 1000)
                    break
                time.sleep(0.03)
            launcher_creates_after = launcher_create_count(adb)
            creates_delta = None
            if (launcher_creates_before is not None
                    and launcher_creates_after is not None):
                # `logcat -b events` is the truth; the focus poll has a >=150 ms blind spot.
                creates_delta = max(0, launcher_creates_after - launcher_creates_before)
            trials_out.append({
                "trial": i,
                "home_latency_ms": latency,
                "home_latency_adjusted_ms": (
                    max(0, latency - input_startup_ms)
                    if latency is not None and input_startup_ms else latency),
                "amazon_home_seen_on_home": amazon_seen,
                "amazon_home_first_ms": amazon_first,
                "amazon_create_activity_delta": creates_delta,
                "sample_count": len(samples),
                "samples": samples[:80],
            })
            log(f"  {pkg} trial {i}: {latency} ms, amazon flash={amazon_seen} "
                f"creates={creates_delta} ({len(samples)} samples)")
        out[pkg] = {
            "component": comp,
            "trials": trials_out,
            "home_latency_ms": [t["home_latency_ms"] for t in trials_out],
            "home_latency_adjusted_ms": [
                t["home_latency_adjusted_ms"] for t in trials_out],
            "median_home_latency_ms": median(
                [t["home_latency_ms"] for t in trials_out]),
            "median_home_latency_adjusted_ms": median(
                [t["home_latency_adjusted_ms"] for t in trials_out]),
            "amazon_flash_count": sum(
                1 for t in trials_out if t["amazon_home_seen_on_home"]),
            "amazon_create_activity_total": (
                sum(t["amazon_create_activity_delta"] for t in trials_out
                    if isinstance(t.get("amazon_create_activity_delta"), int))
                if any(isinstance(t.get("amazon_create_activity_delta"), int)
                       for t in trials_out) else None),
        }
    return out


def resolve_activity(adb, pkg, category="android.intent.category.LEANBACK_LAUNCHER"):
    rc, out, _ = adb.shell(
        "cmd package resolve-activity --brief -a "
        f"android.intent.action.MAIN -c {category} {pkg}", timeout=10)
    for line in reversed((out or "").splitlines()):
        line = line.strip()
        if "/" in line and " " not in line and "." in line:
            return line
    return FALLBACK_ACTIVITIES.get(pkg)


def bench_app_launch(adb, apps, trials=3):
    log(f"app launch benchmark ({len(apps)} apps x {trials}) ...")
    out = {}
    for label, pkg, comp in apps:
        trials_out = []
        for i in range(1, trials + 1):
            adb.shell(f"am force-stop {pkg}", timeout=8)
            time.sleep(0.6)
            t0 = time.monotonic()
            rc, text, err = adb.shell(f"am start -W -n {comp}", timeout=40)
            wall_cold = round((time.monotonic() - t0) * 1000)
            cold = parse_am_start(text)
            cold.update({"wall_ms": wall_cold, "rc": rc})
            if rc != 0:
                cold["error"] = (err or text).strip()[:200]

            time.sleep(2.5)
            if pkg == DUMBTV_PKG:
                st_comp = resolve_activity(adb, SMARTTUBE_PKG)
                if st_comp:
                    adb.shell(f"am start -n {st_comp}", timeout=20)
                    time.sleep(1.5)
            t1 = time.monotonic()
            rc, text, err = adb.shell(f"am start -W -n {comp}", timeout=40)
            wall_warm = round((time.monotonic() - t1) * 1000)
            warm = parse_am_start(text)
            warm.update({"wall_ms": wall_warm, "rc": rc})
            if rc != 0:
                warm["error"] = (err or text).strip()[:200]

            trials_out.append({"trial": i, "cold": cold, "warm": warm})
            log(f"  {label} trial {i}: cold TotalTime={cold['total_time_ms']}ms "
                f"wall={wall_cold}ms / warm TotalTime={warm['total_time_ms']}ms "
                f"wall={wall_warm}ms")

        out[label] = {
            "package": pkg,
            "component": comp,
            "trials": trials_out,
            "cold_total_time_ms": [t["cold"]["total_time_ms"] for t in trials_out],
            "cold_wall_ms": [t["cold"]["wall_ms"] for t in trials_out],
            "warm_total_time_ms": [t["warm"]["total_time_ms"] for t in trials_out],
            "warm_wall_ms": [t["warm"]["wall_ms"] for t in trials_out],
            "median_cold_total_time_ms": median(
                [t["cold"]["total_time_ms"] for t in trials_out]),
            "median_cold_wall_ms": median(
                [t["cold"]["wall_ms"] for t in trials_out]),
            "median_warm_total_time_ms": median(
                [t["warm"]["total_time_ms"] for t in trials_out]),
            "median_warm_wall_ms": median(
                [t["warm"]["wall_ms"] for t in trials_out]),
        }
    bad = {k: v for k, v in out.items()
           if any((t["cold"]["total_time_ms"] or 0) > 60000
                  for t in v["trials"])}
    if bad:
        out["_note"] = ("Some `am start -W` TotalTime values exceed 60 s and "
                        "are not credible (Fire OS reports the splash/previous "
                        "session); wall_ms is the reliable metric. Affected: "
                        + ", ".join(bad))
    return out


DPAD_SEQUENCE = ["KEYCODE_DPAD_RIGHT", "KEYCODE_DPAD_DOWN",
                 "KEYCODE_DPAD_LEFT", "KEYCODE_DPAD_UP"]
DPAD_CODES = {"KEYCODE_DPAD_RIGHT": "22", "KEYCODE_DPAD_DOWN": "20",
              "KEYCODE_DPAD_LEFT": "21", "KEYCODE_DPAD_UP": "19"}

# one `input` invocation (one JVM start) with all 12 key codes, instead of
# 12 invocations; each invocation costs ~1.1 s on this Fire OS build.
DPAD_SCRIPT = ("input keyevent "
               + " ".join(DPAD_CODES[k] for _ in range(3) for k in DPAD_SEQUENCE)
               + "; true")


def bench_ui_fluidity(adb, settings_comp):
    log("UI navigation & fluidity benchmark ...")
    adb.shell(f"dumpsys gfxinfo {DUMBTV_PKG} reset", timeout=8)
    t0 = time.monotonic()
    steps = []

    st = resolve_activity(adb, SMARTTUBE_PKG)
    if st:
        adb.shell(f"am start -n {st}", timeout=20)
        wait_focus(adb, SMARTTUBE_PKG, timeout=8)
        steps.append({"step": "launch_smarttube", "t_ms": round(
            (time.monotonic() - t0) * 1000)})
        time.sleep(1.0)

    key(adb, "KEYCODE_HOME")
    wait_focus(adb, DUMBTV_PKG, timeout=8)
    steps.append({"step": "home_after_smarttube", "t_ms": round(
        (time.monotonic() - t0) * 1000)})
    time.sleep(0.5)

    adb.shell(DPAD_SCRIPT, timeout=90)
    steps.append({"step": "dpad_12_round1", "t_ms": round(
        (time.monotonic() - t0) * 1000)})
    time.sleep(0.4)

    adb.shell(f"am start -n {settings_comp}", timeout=20)
    wait_focus(adb, SETTINGS_PKG, timeout=8)
    steps.append({"step": "launch_settings", "t_ms": round(
        (time.monotonic() - t0) * 1000)})
    time.sleep(1.0)

    key(adb, "KEYCODE_HOME")
    wait_focus(adb, DUMBTV_PKG, timeout=8)
    steps.append({"step": "home_after_settings", "t_ms": round(
        (time.monotonic() - t0) * 1000)})
    time.sleep(0.5)

    adb.shell(DPAD_SCRIPT, timeout=90)
    steps.append({"step": "dpad_12_round2", "t_ms": round(
        (time.monotonic() - t0) * 1000)})

    total_ms = round((time.monotonic() - t0) * 1000)
    rc, gfx, _ = adb.shell(f"dumpsys gfxinfo {DUMBTV_PKG}", timeout=10)
    parsed = parse_gfxinfo(gfx)
    log(f"  sequence {total_ms} ms, frames={parsed['total_frames']} "
        f"jank={parsed['janky_percent']}% p90={parsed['p90_ms']}ms")
    return {
        "total_sequence_ms": total_ms,
        "steps": steps,
        "dpad_commands": 24,
        "gfxinfo": parsed,
        "gfxinfo_raw_head": "\n".join((gfx or "").splitlines()[:18]),
    }


# --------------------------------------------------------------------------
# device info
# --------------------------------------------------------------------------

def device_info(adb):
    props = {}
    for prop in ("ro.product.model", "ro.product.device",
                 "ro.build.version.release", "ro.build.version.sdk",
                 "ro.build.display.id", "ro.build.fingerprint",
                 "ro.serialno", "ro.product.cpu.abi", "ro.hardware"):
        rc, out, _ = adb.shell(f"getprop {prop}", timeout=5)
        props[prop] = out.strip()
    rc, out, _ = adb.shell("wm size; wm density", timeout=5)
    props["display"] = out.strip().replace("\n", " | ")
    rc, out, _ = adb.shell(
        "settings get global window_animation_scale; "
        "settings get global transition_animation_scale; "
        "settings get global animator_duration_scale; "
        "settings get system screen_off_timeout", timeout=6)
    props["animation_and_timeout"] = out.strip().splitlines()
    rc, out, _ = adb.shell("cat /proc/cpuinfo | grep -m1 Hardware", timeout=5)
    props["cpuinfo_hardware"] = out.strip()
    rc, out, _ = adb.shell(
        "cmd package resolve-activity --brief --components -a "
        "android.intent.action.MAIN -c android.intent.category.HOME", timeout=8)
    props["resolved_home"] = out.strip().splitlines()[-1] if out.strip() else None
    return props


# --------------------------------------------------------------------------
# main
# --------------------------------------------------------------------------

def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--target", default=None,
                    help="adb target, e.g. <ip>:5555 (or set ADB_TARGET)")
    ap.add_argument("--out", default="benchmark.json")
    ap.add_argument("--label", default="benchmark")
    ap.add_argument("--reboots", type=int, default=2)
    ap.add_argument("--trials", type=int, default=3)
    ap.add_argument("--skip-reboot", action="store_true",
                    help="measure the current boot only (no reboot)")
    ap.add_argument("--no-lan-scan", action="store_true")
    ap.add_argument("--no-restore-reboot", action="store_true",
                    help="do not reboot at the end to restore Keeper")
    args = ap.parse_args()
    if not args.target:
        args.target = os.environ.get("ADB_TARGET") or None
    if not args.target:
        ap.error("--target <ip>:5555 is required (or set ADB_TARGET)")

    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)

    adb = Adb(args.target)
    log(f"connecting to {args.target} ...")
    if not adb.ensure():
        raise SystemExit(f"cannot reach {args.target} via adb")

    log("calibrating `input keyevent` startup cost ...")
    input_startup_ms = calibrate_input(adb)
    log(f"  input keyevent startup+inject ≈ {input_startup_ms} ms")

    result = {
        "schema": 2,
        "label": args.label,
        "generated_at": iso_now(),
        "target": adb.serial,
        "input_calibration_ms": input_startup_ms,
        "host": {
            "platform": platform.platform(),
            "python": platform.python_version(),
            "adb": (subprocess.run(["adb", "version"], capture_output=True,
                                   text=True).stdout.splitlines() or [""])[0],
        },
        "device": device_info(adb),
        "reboots": [],
        "steady_state": None,
        "sleep_wake": None,
        "home_latency": None,
        "app_launch": None,
        "ui_fluidity": None,
    }

    def save():
        tmp = args.out + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(result, fh, indent=2, ensure_ascii=False)
        os.replace(tmp, args.out)
        log(f"saved {args.out}")

    boot_meta = []
    if not args.skip_reboot:
        for i in range(1, args.reboots + 1):
            t0, t_ready, _ = cold_reboot_trial(
                adb, args.target if i == 1 else adb.serial, i,
                allow_scan=not args.no_lan_scan)
            samples, metrics = run_boot_sampling(adb, t0, t_ready)

            if i == args.reboots and metrics.get("t_boot_completed"):
                target_t = metrics["t_boot_completed"] + 60.0
                wait = (t0 + target_t) - time.monotonic()
                if wait > 0:
                    log(f"  waiting {wait:.1f}s for boot+60 snapshot ...")
                    time.sleep(wait)
                result["steady_state"] = steady_state(adb)
                save()

            settle_extension(adb, t0, metrics, target_s=90.0)
            metrics["reboot_index"] = i
            metrics["target_after_boot"] = adb.serial
            result["reboots"].append({"metrics": metrics, "timeline": samples})
            boot_meta.append(metrics)
            save()
            f = metrics.get("boot_forensics", {})
            log(f"REBOOT {i}: adb={metrics['t_adb_ready']}s "
                f"boot_observed={metrics['t_boot_completed']}s "
                f"screen_on~={f.get('t_screen_on_derived_s')}s "
                f"amazon={metrics['amazon_home_first_s']}.."
                f"{metrics['amazon_home_last_s']}s "
                f"({metrics['amazon_home_duration_s']}s sampled, "
                f"~{f.get('amazon_visible_from_screen_on_s')}s from screen-on) "
                f"dumbtv={metrics['t_dumbtv_focused']}s "
                f"trace_resume={(metrics.get('boot_trace') or {}).get('homebridge_resume_uptime_s')}s")
    else:
        log("skip-reboot: sampling current boot ...")
        t0 = time.monotonic() - 200.0
        samples = []
        for _ in range(4):
            samples.append(sample_boot(adb, t0))
            time.sleep(0.25)
        metrics = derive_reboot_metrics(samples, t0)
        metrics["reboot_index"] = 0
        metrics["notes"].append("skip-reboot: milestones are not meaningful.")
        try:
            trace = capture_boot_trace(adb)
            metrics["boot_trace"] = derive_trace_forensics(trace["rows"])
        except Exception as exc:  # noqa: BLE001
            metrics["notes"].append(f"boot trace capture failed: {exc}")
        result["reboots"].append({"metrics": metrics, "timeline": samples})
        result["steady_state"] = steady_state(adb)
        save()

    result["sleep_wake"] = bench_sleep_wake(
        adb, trials=args.trials, input_startup_ms=input_startup_ms)
    save()

    apps = [
        (SMARTTUBE_PKG, resolve_activity(adb, SMARTTUBE_PKG)),
        (STREMIO_PKG, resolve_activity(adb, STREMIO_PKG)),
        (SETTINGS_PKG, SETTINGS_ACT),
    ]
    apps = [(p, c) for p, c in apps if c]
    result["home_latency"] = bench_home_latency(
        adb, apps, trials=args.trials, input_startup_ms=input_startup_ms)
    save()

    result["ui_fluidity"] = bench_ui_fluidity(adb, SETTINGS_ACT)
    save()

    launch_apps = [
        ("dumbtv_home", DUMBTV_PKG, DUMBTV_HOME),
        ("smarttube", SMARTTUBE_PKG, resolve_activity(adb, SMARTTUBE_PKG)),
        ("stremio", STREMIO_PKG, resolve_activity(adb, STREMIO_PKG)),
        ("downloader", DOWNLOADER_PKG, resolve_activity(adb, DOWNLOADER_PKG)),
        ("settings", SETTINGS_PKG, SETTINGS_ACT),
    ]
    launch_apps = [t for t in launch_apps if t[2]]
    result["app_launch"] = bench_app_launch(adb, launch_apps, trials=args.trials)
    save()

    forensics = [m.get("boot_forensics", {}) for m in boot_meta]
    result["summary"] = {
        "reboot_trials": len(result["reboots"]),
        "reboot_metrics": boot_meta,
        "median_t_adb_ready_s": median([m["t_adb_ready"] for m in boot_meta]),
        "median_t_boot_completed_observed_s": median(
            [m["t_boot_completed"] for m in boot_meta]),
        "median_t_boot_completed_derived_s": median(
            [f.get("t_boot_completed_derived_s") for f in forensics]),
        "median_t_screen_on_derived_s": median(
            [f.get("t_screen_on_derived_s") for f in forensics]),
        "median_wm_boot_animation_done_uptime_s": median(
            [f.get("wm_boot_animation_done_uptime_s") for f in forensics]),
        "median_t_logo_gone_derived_s": median(
            [f.get("t_logo_gone_derived_s") for f in forensics]),
        "median_amazon_home_duration_sampled_s": median(
            [m["amazon_home_duration_s"] for m in boot_meta]),
        "median_amazon_visible_from_screen_on_s": median(
            [f.get("amazon_visible_from_screen_on_s") for f in forensics]),
        "median_amazon_visible_from_launcher_proc_s": median(
            [f.get("amazon_visible_from_launcher_proc_s") for f in forensics]),
        "median_launcher_proc_start_s": median(
            [f.get("launcher_proc_start_s") for f in forensics]),
        "median_t_dumbtv_focused_s": median(
            [m["t_dumbtv_focused"] for m in boot_meta]),
        "median_t_dumbtv_after_screen_on_s": median(
            [f.get("dumbtv_after_screen_on_s") for f in forensics]),
        "median_t_launcher_usable_s": median(
            [m["t_launcher_usable"] for m in boot_meta]),
        # Round 2 additions (new keys only; every key above stays backward-compatible).
        "median_trace_homebridge_resume_s": median(
            [(m.get("boot_trace") or {}).get("homebridge_resume_uptime_s")
             for m in boot_meta]),
        "median_trace_start_activity_ms": median(
            [(m.get("boot_trace") or {}).get("start_activity_ms")
             for m in boot_meta]),
        "median_trace_homekey_redirect_ms": median(
            [v for m in boot_meta
             for v in ((m.get("boot_trace") or {}).get("homekey_redirect_latency_ms") or [])]),
        "median_trace_event_count": median(
            [(m.get("boot_trace") or {}).get("event_count") for m in boot_meta]),
        "home_latency_amazon_create_activities": {
            pkg: v.get("amazon_create_activity_total")
            for pkg, v in (result["home_latency"] or {}).items()},
        "steady_state": result["steady_state"],
        "sleep_wake_median_ms": (
            result["sleep_wake"] or {}).get("median_wake_to_dumbtv_ms"),
        "sleep_wake_median_adjusted_ms": (
            result["sleep_wake"] or {}).get("median_wake_to_dumbtv_adjusted_ms"),
        "home_latency_medians_ms": {
            pkg: v["median_home_latency_ms"]
            for pkg, v in (result["home_latency"] or {}).items()},
        "home_latency_medians_adjusted_ms": {
            pkg: v["median_home_latency_adjusted_ms"]
            for pkg, v in (result["home_latency"] or {}).items()},
        "app_launch_medians": {
            k: {"cold_total_time_ms": v["median_cold_total_time_ms"],
                "warm_total_time_ms": v["median_warm_total_time_ms"],
                "cold_wall_ms": v["median_cold_wall_ms"],
                "warm_wall_ms": v["median_warm_wall_ms"]}
            for k, v in (result["app_launch"] or {}).items()
            if not k.startswith("_")},
        "ui_sequence_ms": (result["ui_fluidity"] or {}).get("total_sequence_ms"),
        "ui_gfxinfo": (result["ui_fluidity"] or {}).get("gfxinfo"),
    }
    save()

    if not args.skip_reboot and not args.no_restore_reboot:
        log("restore reboot: bringing the TV back to a clean dumbtv home ...")
        t0 = time.monotonic()
        adb.run(["reboot"], timeout=40)
        # wait until the transport really drops (adb reboot can return early)
        while time.monotonic() - t0 < 60 and adb.state() == "device":
            time.sleep(0.5)
        time.sleep(2.0)
        try:
            _, t_ready = reconnect(adb, adb.serial, t0,
                                   allow_scan=not args.no_lan_scan)
            log(f"  restore: adb at +{t_ready:.1f}s")
            deadline = time.monotonic() + 120
            while time.monotonic() < deadline:
                if focus_now(adb) == DUMBTV_PKG:
                    break
                time.sleep(1.0)
            log(f"  restore: focus={focus_now(adb)}")
        except Exception as exc:  # noqa: BLE001
            log(f"  restore reboot did not complete cleanly: {exc}")

    log(f"DONE -> {args.out}")
    print(json.dumps(result["summary"], indent=2, default=str))


if __name__ == "__main__":
    main()
