package tv.dumbtv.homebridge;

import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;

/**
 * Minimal resident helper (v5).
 *
 * <p>Measurement proved these dead on Fire OS 6.7.1.1, so they are gone:
 * <ul>
 *   <li>The dynamically registered {@code ACTION_CLOSE_SYSTEM_DIALOGS} ({@code reason=homekey})
 *       receiver. It <b>never fired</b> — not one {@code HOMEKEY_RECEIVED} line exists in
 *       {@code boot_trace.tsv} after any press. Fire OS' key policy does not deliver that
 *       broadcast to sideloaded apps, so the redirect it was supposed to perform is done by
 *       DumbTV's own accessibility service.</li>
 *   <li>The {@code UsageStatsManager} foreground check and the 400 ms retry that only existed to
 *       serve that receiver.</li>
 *   <li>{@code ACTION_SCREEN_ON} / {@code ACTION_USER_PRESENT} tracing (no behaviour).</li>
 * </ul>
 *
 * <p>What is left is one bounded {@link android.app.ActivityManager#killBackgroundProcesses}
 * attempt at boot +20 s (armed by {@link HomeBridgeBootReceiver}), scheduled on the main looper.
 * No polling, no receivers, no wakelock, no job, no timers loop.
 *
 * <p>Note: {@code com.amazon.tv.launcher} is on Fire OS' <b>protected package</b> list, so
 * {@code killBackgroundProcesses()} / {@code am kill} / {@code am force-stop} are all refused by
 * the platform. The call is kept because it is a no-op with zero cost and would start working if
 * Amazon ever unprotects the launcher; it is <i>not</i> what keeps HOME clean.
 */
public class HomeBridgeGuardService extends Service {

    private static final String TAG = "DumbTVHomeBridge";

    static final String ACTION_ENSURE = "tv.dumbtv.homebridge.action.ENSURE";
    static final String ACTION_ARM_KILL = "tv.dumbtv.homebridge.action.ARM_KILL";
    static final String EXTRA_DELAY_MS = "delay_ms";
    static final String EXTRA_WHY = "why";

    private Handler handler;

    private final Runnable scheduledKill = new Runnable() {
        @Override
        public void run() {
            HomeBridgeTrace.event(HomeBridgeGuardService.this, "KILL_LAUNCHER_SCHEDULED", "boot");
            HomeBridgeActivity.killAmazonLauncher(HomeBridgeGuardService.this);
        }
    };

    @Override
    public void onCreate() {
        super.onCreate();
        handler = new Handler(Looper.getMainLooper());
        HomeBridgeTrace.event(this, "GUARD_CREATED", HomeBridgeTrace.path(this));
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent != null) {
            final String action = intent.getAction();
            if (ACTION_ARM_KILL.equals(action)) {
                long delay = Math.max(0L, intent.getLongExtra(EXTRA_DELAY_MS, 20_000L));
                handler.removeCallbacks(scheduledKill);
                handler.postDelayed(scheduledKill, delay);
                HomeBridgeTrace.event(this, "KILL_LAUNCHER_ARMED", delay + "ms");
            } else {
                HomeBridgeTrace.event(this, "GUARD_STARTED",
                        "why=" + intent.getStringExtra(EXTRA_WHY));
            }
        }
        return START_STICKY;
    }

    @Override
    public void onDestroy() {
        HomeBridgeTrace.event(this, "GUARD_DESTROYED", "");
        if (handler != null) {
            handler.removeCallbacksAndMessages(null);
        }
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    // ---------------------------------------------------------------------------------------
    // static helpers used by HomeBridgeActivity / HomeBridgeBootReceiver
    // ---------------------------------------------------------------------------------------

    static void start(Context context, String why) {
        if (context == null) {
            return;
        }
        try {
            Intent intent = new Intent(context, HomeBridgeGuardService.class);
            intent.setAction(ACTION_ENSURE);
            intent.putExtra(EXTRA_WHY, why);
            context.startService(intent);
        } catch (RuntimeException e) {
            HomeBridgeTrace.event(context, "GUARD_START_FAILED", why + " " + e);
        }
    }

    static void scheduleLauncherKill(Context context, long delayMs) {
        if (context == null) {
            return;
        }
        try {
            Intent intent = new Intent(context, HomeBridgeGuardService.class);
            intent.setAction(ACTION_ARM_KILL);
            intent.putExtra(EXTRA_DELAY_MS, delayMs);
            context.startService(intent);
        } catch (RuntimeException e) {
            HomeBridgeTrace.event(context, "KILL_ARM_FAILED", String.valueOf(e));
        }
    }
}
