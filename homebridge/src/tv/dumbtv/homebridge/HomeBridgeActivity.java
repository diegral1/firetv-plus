package tv.dumbtv.homebridge;

import android.app.Activity;
import android.app.ActivityManager;
import android.content.ActivityNotFoundException;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.os.UserManager;
import android.provider.Settings;
import android.util.Log;
import android.view.View;

import java.util.List;

/**
 * Invisible HOME trampoline (FireTV+ HomeBridge v7).
 *
 * <p>Boot flow: a real, fully transparent window that never finishes, so
 * ActivityManager sees a resumed home activity, while your custom launcher
 * is started on top. On Fire OS 6 the Amazon launcher ({@code priority=950})
 * always wins HOME resolution on a press — it is a protected package that
 * cannot be killed/disabled and Fire OS clamps third-party HOME filters to
 * priority 0 — but at boot this activity is what AMS starts as home, which
 * is why the boot path shows zero Amazon frames. A later HOME press may
 * flash the warm Amazon task for ~100 ms; that is an OS pin, not fixable
 * without root (see the project README).
 *
 * <p>v7 changes vs v6:
 * <ul>
 *   <li>Signals {@code bootanim.real_home_ready=1} immediately from
 *       {@link HomeBridgeApp#onCreate()} (and idempotently from this
 *       activity), before the user unlocks, to catch the earlier
 *       BootAnimation {@code part01} loop boundary.</li>
 *   <li>Drops the pre-unlock guard-service IPC and launcher-kill from the
 *       create/resume critical path (the boot receiver still arms the guard
 *       once BOOT_COMPLETED arrives).</li>
 *   <li>Polls for CE storage unlock every 20 ms (max 250 attempts = 5 s)
 *       instead of every 50 ms so the custom launcher starts within 20 ms
 *       of unlock.</li>
 * </ul>
 *
 * <p>v6 changes vs v5:
 * <ul>
 *   <li>Waits (50 ms retry, max 5 s) for the direct-boot user to unlock
 *       before starting the launcher, instead of launching into a locked
 *       user or falling back to Amazon Home.</li>
 *   <li>Signals Fire OS' FireTvWmsCallback via {@code Settings.Secure}
 *       {@code bootanim.real_home_ready=1} immediately after the custom
 *       launcher starts, so BootAnimation's fade-out overlaps DumbTV's first
 *       frame draw instead of hanging for 60 s waiting for Amazon Home.</li>
 * </ul>
 *
 * <p>Safety: if no custom launcher resolves/starts it falls back to the
 * stock Fire TV launcher, so HOME can never end up on a black screen
 * because of this package.
 */
public class HomeBridgeActivity extends Activity {

    private static final String TAG = "DumbTVHomeBridge";

    /** First fallback target. */
    private static final ComponentName DUMBTV_HOME =
            new ComponentName("tv.dumbtv.home", "tv.dumbtv.home.Home");

    /** Last-resort target: the stock Fire TV launcher. */
    private static final ComponentName AMAZON_HOME =
            new ComponentName("com.amazon.tv.launcher",
                    "com.amazon.tv.launcher.ui.HomeActivity_vNext");

    private static final String AMAZON_LAUNCHER_PKG = "com.amazon.tv.launcher";

    private static final String KEY_REAL_HOME_READY = "bootanim.real_home_ready";
    private static final long REAL_HOME_READY_DELAY_MS = 0L;
    private static final long UNLOCK_RETRY_MS = 20L;
    private static final int UNLOCK_MAX_ATTEMPTS = 250;

    private static final int LAUNCH_FLAGS =
            Intent.FLAG_ACTIVITY_NEW_TASK
            | Intent.FLAG_ACTIVITY_CLEAR_TOP
            | Intent.FLAG_ACTIVITY_SINGLE_TOP
            | Intent.FLAG_ACTIVITY_NO_ANIMATION
            | Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED;

    private static final Object READY_LOCK = new Object();
    private static boolean realHomeReadySignaled;
    private static boolean realHomeReadyScheduled;

    private boolean started;
    private Handler unlockHandler;
    private int unlockAttempts;

    private final Runnable unlockRetry = new Runnable() {
        @Override
        public void run() {
            if (started) {
                return;
            }
            if (isUserUnlocked(HomeBridgeActivity.this)) {
                HomeBridgeTrace.event(HomeBridgeActivity.this, "USER_UNLOCKED_LAUNCH",
                        "attempt=" + unlockAttempts);
                launchHome();
                return;
            }
            unlockAttempts++;
            if (unlockAttempts >= UNLOCK_MAX_ATTEMPTS) {
                HomeBridgeTrace.event(HomeBridgeActivity.this, "USER_UNLOCK_TIMEOUT",
                        "attempts=" + unlockAttempts);
                return;
            }
            if (unlockHandler != null) {
                unlockHandler.postDelayed(this, UNLOCK_RETRY_MS);
            }
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        signalRealHomeReady(this, 0L);
        HomeBridgeTrace.event(this, "ACTIVITY_CREATE", "onCreate");
        // Launch first, attach the (empty, transparent) window afterwards,
        // but only once the direct-boot user is unlocked.
        if (isUserUnlocked(this)) {
            launchHome();
        } else {
            HomeBridgeTrace.event(this, "ACTIVITY_WAIT_USER_UNLOCK", "onCreate");
            scheduleGoHomeWhenUnlocked();
        }
        setContentView(new View(this));
        getWindow().setBackgroundDrawable(null);
        overridePendingTransition(0, 0);
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        HomeBridgeTrace.event(this, "ACTIVITY_NEW_INTENT",
                intent == null ? "" : String.valueOf(intent.getComponent()));
        if (isUserUnlocked(this)) {
            launchHome();
        } else {
            scheduleGoHomeWhenUnlocked();
        }
        overridePendingTransition(0, 0);
    }

    @Override
    protected void onResume() {
        super.onResume();
        HomeBridgeTrace.event(this, "ACTIVITY_RESUME", "");
        // If something (e.g. BACK from the launcher) surfaces this transparent
        // home again, immediately put the custom launcher back in front.
        if (isUserUnlocked(this)) {
            launchHome();
            HomeBridgeGuardService.start(this, "activity_resume");
            killAmazonLauncher(this);
        } else {
            scheduleGoHomeWhenUnlocked();
        }
    }

    @Override
    protected void onDestroy() {
        stopUnlockRetry();
        HomeBridgeTrace.event(this, "ACTIVITY_DESTROY", "");
        super.onDestroy();
    }

    private void launchHome() {
        stopUnlockRetry();
        if (goHome()) {
            signalRealHomeReady(this, REAL_HOME_READY_DELAY_MS);
        }
    }

    private void scheduleGoHomeWhenUnlocked() {
        if (unlockHandler == null) {
            unlockHandler = new Handler(Looper.getMainLooper());
        }
        unlockAttempts = 0;
        unlockHandler.removeCallbacks(unlockRetry);
        unlockHandler.postDelayed(unlockRetry, UNLOCK_RETRY_MS);
    }

    private void stopUnlockRetry() {
        if (unlockHandler != null) {
            unlockHandler.removeCallbacks(unlockRetry);
        }
        unlockAttempts = 0;
    }

    private boolean goHome() {
        ComponentName target = resolveCustomHome(this);
        if (target != null && start(target)) {
            return true;
        }
        if (start(DUMBTV_HOME)) {
            return true;
        }
        Log.w(TAG, "custom launcher unavailable - falling back to the Amazon launcher");
        HomeBridgeTrace.event(this, "GO_HOME_FALLBACK", "amazon");
        if (!start(AMAZON_HOME)) {
            Log.e(TAG, "Amazon launcher fallback also failed; leaving HOME resolution to the system");
        }
        return false;
    }

    static boolean isUserUnlocked(Context context) {
        if (context == null) {
            return false;
        }
        if (Build.VERSION.SDK_INT < 24) {
            return true;
        }
        try {
            UserManager um = (UserManager) context.getSystemService("user");
            return um == null || um.isUserUnlocked();
        } catch (RuntimeException e) {
            return true;
        }
    }

    /**
     * Tells Fire OS' FireTvWmsCallback that the real home has started by writing
     * {@code bootanim.real_home_ready=1}. Idempotent: only one signal is ever
     * scheduled/written per process; a failed write re-arms the signal.
     */
    static void signalRealHomeReady(Context context, long delayMs) {
        if (context == null) {
            return;
        }
        final Context app = context.getApplicationContext() != null
                ? context.getApplicationContext() : context;
        synchronized (READY_LOCK) {
            if (realHomeReadySignaled || realHomeReadyScheduled) {
                HomeBridgeTrace.event(app, "SIGNAL_REAL_HOME_READY", "already=1");
                return;
            }
            realHomeReadyScheduled = true;
        }
        Runnable signal = new Runnable() {
            @Override
            public void run() {
                try {
                    boolean written = Settings.Secure.putInt(
                            app.getContentResolver(), KEY_REAL_HOME_READY, 1);
                    if (!written) {
                        throw new IllegalStateException("Settings.Secure.putInt returned false");
                    }
                    synchronized (READY_LOCK) {
                        realHomeReadySignaled = true;
                    }
                    HomeBridgeTrace.event(app, "SIGNAL_REAL_HOME_READY", "ok");
                } catch (SecurityException e) {
                    synchronized (READY_LOCK) {
                        realHomeReadyScheduled = false;
                    }
                    Log.w(TAG, "bootanim.real_home_ready denied: " + e);
                    HomeBridgeTrace.event(app, "SIGNAL_REAL_HOME_READY", "error " + e);
                } catch (RuntimeException e) {
                    synchronized (READY_LOCK) {
                        realHomeReadyScheduled = false;
                    }
                    Log.w(TAG, "bootanim.real_home_ready failed: " + e);
                    HomeBridgeTrace.event(app, "SIGNAL_REAL_HOME_READY", "error " + e);
                }
            }
        };
        if (delayMs <= 0L) {
            signal.run();
        } else {
            new Handler(Looper.getMainLooper()).postDelayed(signal, delayMs);
        }
    }

    /**
     * First HOME activity that is neither the stock launcher, the fire-home
     * starter, the settings fallback home, nor this bridge — i.e. the user's
     * custom launcher. Returns null when there is none.
     */
    static ComponentName resolveCustomHome(Context context) {
        try {
            PackageManager pm = context.getPackageManager();
            Intent home = new Intent(Intent.ACTION_MAIN);
            home.addCategory(Intent.CATEGORY_HOME);
            List<ResolveInfo> found = pm.queryIntentActivities(home, 0);
            if (found == null) {
                return null;
            }
            for (ResolveInfo info : found) {
                if (info.activityInfo == null) {
                    continue;
                }
                String pkg = info.activityInfo.packageName;
                if (AMAZON_LAUNCHER_PKG.equals(pkg)
                        || "com.amazon.firehomestarter".equals(pkg)
                        || "com.amazon.tv.settings.v2".equals(pkg)
                        || "tv.dumbtv.homebridge".equals(pkg)) {
                    continue;
                }
                return new ComponentName(pkg, info.activityInfo.name);
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "custom HOME resolution failed: " + e);
        }
        return null;
    }

    private boolean start(ComponentName component) {
        Intent intent = new Intent(Intent.ACTION_MAIN);
        intent.setComponent(component);
        intent.addFlags(LAUNCH_FLAGS);
        final long begin = SystemClock.elapsedRealtime();
        HomeBridgeTrace.event(this, "START_ACTIVITY_BEGIN",
                component.flattenToShortString());
        try {
            startActivity(intent);
            started = true;
            HomeBridgeTrace.event(this, "START_ACTIVITY_END",
                    (SystemClock.elapsedRealtime() - begin) + "ms");
            return true;
        } catch (ActivityNotFoundException e) {
            Log.w(TAG, "not found: " + component.flattenToShortString());
        } catch (SecurityException e) {
            Log.w(TAG, "not allowed: " + component.flattenToShortString() + " (" + e + ")");
        } catch (RuntimeException e) {
            Log.w(TAG, "failed: " + component.flattenToShortString() + " (" + e + ")");
        }
        HomeBridgeTrace.event(this, "START_ACTIVITY_FAILED", component.flattenToShortString());
        return false;
    }

    /**
     * {@code killBackgroundProcesses} kills the package down to
     * {@code SERVICE_ADJ (500)}. Auto-granted normal permission. Note:
     * {@code com.amazon.tv.launcher} is a protected package on Fire OS 6, so
     * this is in practice a no-op there — kept because it is free and would
     * start working if Amazon ever unprotects the launcher.
     */
    static void killAmazonLauncher(Context context) {
        if (context == null) {
            return;
        }
        try {
            ActivityManager am = (ActivityManager) context.getSystemService(ACTIVITY_SERVICE);
            if (am != null) {
                am.killBackgroundProcesses(AMAZON_LAUNCHER_PKG);
                HomeBridgeTrace.event(context, "KILL_LAUNCHER", AMAZON_LAUNCHER_PKG);
            }
        } catch (SecurityException e) {
            HomeBridgeTrace.event(context, "KILL_LAUNCHER_DENIED", String.valueOf(e));
        } catch (RuntimeException e) {
            HomeBridgeTrace.event(context, "KILL_LAUNCHER_FAILED", String.valueOf(e));
        }
    }
}
