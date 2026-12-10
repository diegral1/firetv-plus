package tv.dumbtv.homebridge;

import android.content.Context;
import android.os.SystemClock;
import android.util.Log;

import java.io.BufferedReader;
import java.io.Closeable;
import java.io.File;
import java.io.FileReader;
import java.io.FileWriter;
import java.io.RandomAccessFile;

/**
 * Boot/HOME trace that survives both failure modes of {@code logcat -b events} on Fire OS 6:
 * the 256 KB {@code events} ring is evicted by the boot-time {@code auditd avc: denied} flood,
 * and the wall clock steps ~150 s when NTP syncs. Every line therefore starts with
 * {@link SystemClock#elapsedRealtime()} (monotonic, never steps) and includes
 * {@code /proc/uptime}.
 *
 * <p>Written to {@code getExternalFilesDir(null)/boot_trace.tsv}
 * ({@code /sdcard/Android/data/tv.dumbtv.homebridge/files/boot_trace.tsv}), which
 * {@code adb shell cat} can read <b>without root or run-as</b>. If the external dir is not
 * available (locked user, no sdcard) it falls back to the internal {@code files/} dir, and the
 * line is <b>always</b> also written to logcat under the dedicated tag {@code HomeBridgeTrace}.
 *
 * <p>Format (tab separated, one header line):
 * <pre>elapsedRealtime_ms  uptime_ms  wall_ms  event  extra</pre>
 */
final class HomeBridgeTrace {

    /** Dedicated logcat tag: {@code adb logcat -s HomeBridgeTrace} needs no permissions. */
    static final String TAG = "HomeBridgeTrace";

    private static final String FILE_NAME = "boot_trace.tsv";
    private static final String HEADER =
            "elapsedRealtime_ms\tuptime_ms\twall_ms\tevent\textra\n";
    private static final Object LOCK = new Object();

    /**
     * True until this process has written once. On the first write we compare the file's last
     * {@code elapsedRealtime_ms} with the current one: a reboot resets that clock, so a value from
     * the future means "previous boot". The file is then truncated, which keeps the harness from
     * mixing HOME presses of different boots.
     */
    private static boolean firstWrite = true;

    private HomeBridgeTrace() {
    }

    static void event(Context context, String event, String extra) {
        final long elapsed = SystemClock.elapsedRealtime();
        final long wall = System.currentTimeMillis();
        final long uptime = readUptimeMs();
        final String line = elapsed + "\t" + uptime + "\t" + wall + "\t" + event
                + "\t" + (extra == null ? "" : extra);

        // Always: host-side `adb logcat -s HomeBridgeTrace` is the zero-dependency path.
        Log.i(TAG, line);

        if (context == null) {
            return;
        }
        synchronized (LOCK) {
            FileWriter writer = null;
            try {
                File dir = null;
                try {
                    dir = context.getExternalFilesDir(null);
                } catch (RuntimeException ignored) {
                    // locked user / storage not mounted yet
                }
                if (dir == null) {
                    dir = context.getFilesDir();
                }
                if (dir == null) {
                    return;
                }
                if (!dir.exists() && !dir.mkdirs()) {
                    return;
                }
                File file = new File(dir, FILE_NAME);
                boolean fresh = !file.exists() || file.length() == 0L;
                if (firstWrite) {
                    firstWrite = false;
                    long lastElapsed = lastElapsedInFile(file);
                    if (lastElapsed > elapsed + 2000L) {
                        // Monotonic clock went backwards -> this is a new boot: start a clean file.
                        fresh = true;
                    }
                }
                writer = new FileWriter(file, !fresh);
                if (fresh) {
                    writer.write(HEADER);
                }
                writer.write(line);
                writer.write("\n");
            } catch (Throwable t) {
                Log.w(TAG, "trace write failed: " + t);
            } finally {
                closeQuietly(writer);
            }
        }
    }

    /** Path used in logs so the harness knows where to look. */
    static String path(Context context) {
        try {
            File dir = context.getExternalFilesDir(null);
            if (dir != null) {
                return new File(dir, FILE_NAME).getAbsolutePath();
            }
        } catch (RuntimeException ignored) {
            // fall through
        }
        try {
            File dir = context.getFilesDir();
            if (dir != null) {
                return new File(dir, FILE_NAME).getAbsolutePath();
            }
        } catch (RuntimeException ignored) {
            // fall through
        }
        return "?/" + FILE_NAME;
    }

    /** Last valid {@code elapsedRealtime_ms} in the file, or -1. Reads at most the final 4 KB. */
    private static long lastElapsedInFile(File file) {
        if (file == null || !file.exists() || file.length() == 0L) {
            return -1L;
        }
        RandomAccessFile raf = null;
        try {
            raf = new RandomAccessFile(file, "r");
            final long length = raf.length();
            final int read = (int) Math.min(4096L, length);
            final long start = length - read;
            final byte[] buffer = new byte[read];
            raf.seek(start);
            raf.readFully(buffer);
            final String text = new String(buffer, "UTF-8");
            final String[] lines = text.split("\n");
            for (int i = lines.length - 1; i >= 0; i--) {
                final String[] parts = lines[i].split("\t");
                if (parts.length >= 4) {
                    try {
                        return Long.parseLong(parts[0].trim());
                    } catch (NumberFormatException ignored) {
                        // header or a torn last line
                    }
                }
            }
        } catch (Throwable ignored) {
            // unreadable file: treat as no previous trace
        } finally {
            closeQuietly(raf);
        }
        return -1L;
    }

    private static long readUptimeMs() {
        BufferedReader reader = null;
        try {
            reader = new BufferedReader(new FileReader("/proc/uptime"));
            String line = reader.readLine();
            if (line != null) {
                int space = line.indexOf(' ');
                if (space > 0) {
                    line = line.substring(0, space);
                }
                return Math.round(Double.parseDouble(line) * 1000.0d);
            }
        } catch (Throwable ignored) {
            // /proc is readable by every uid on this build, but never trust it blindly.
        } finally {
            closeQuietly(reader);
        }
        return -1L;
    }

    private static void closeQuietly(Closeable closeable) {
        if (closeable == null) {
            return;
        }
        try {
            closeable.close();
        } catch (Throwable ignored) {
            // nothing useful to do
        }
    }
}
