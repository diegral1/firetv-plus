package tv.dumbtv.homebridge;

import android.app.Activity;
import android.app.ActivityManager;
import android.content.ActivityNotFoundException;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.os.Bundle;
import android.os.SystemClock;
import android.util.Log;
import android.view.View;

import java.util.List;

/**
 * Invisible HOME trampoline (FireTV+ HomeBridge v5).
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
 * <p>v5 changes vs v4:
 * <ul>
 *   <li>The custom launcher is resolved at runtime (first non-Amazon,
 *       non-self HOME activity) instead of hardcoding one app, with
 *       {@code tv.dumbtv.home/.Home} and then the stock launcher as
 *       fallbacks, so the bridge works with any sideloaded launcher.</li>
 *   <li>{@code goHome()} runs before {@code setContentView()}, so the launch
 *       is not serialized behind window attach.</li>
 *   <li>Starts {@link HomeBridgeGuardService} (one bounded delayed kill
 *       attempt; no receivers, no polling) and writes every step to
 *       {@link HomeBridgeTrace}.</li>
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

    private static final int LAUNCH_FLAGS =
            Intent.FLAG_ACTIVITY_NEW_TASK
            | Intent.FLAG_ACTIVITY_CLEAR_TOP
            | Intent.FLAG_ACTIVITY_SINGLE_TOP
            | Intent.FLAG_ACTIVITY_NO_ANIMATION
            | Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED;

    private boolean started;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        HomeBridgeTrace.event(this, "ACTIVITY_CREATE", "onCreate");
        // Launch first, attach the (empty, transparent) window afterwards.
        goHome();
        setContentView(new View(this));
        getWindow().setBackgroundDrawable(null);
        overridePendingTransition(0, 0);
        HomeBridgeGuardService.start(this, "activity");
        killAmazonLauncher(this);
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        HomeBridgeTrace.event(this, "ACTIVITY_NEW_INTENT",
                intent == null ? "" : String.valueOf(intent.getComponent()));
        goHome();
        overridePendingTransition(0, 0);
    }

    @Override
    protected void onResume() {
        super.onResume();
        HomeBridgeTrace.event(this, "ACTIVITY_RESUME", "");
        // If something (e.g. BACK from the launcher) surfaces this transparent
        // home again, immediately put the custom launcher back in front.
        goHome();
        HomeBridgeGuardService.start(this, "activity_resume");
        killAmazonLauncher(this);
    }

    @Override
    protected void onDestroy() {
        HomeBridgeTrace.event(this, "ACTIVITY_DESTROY", "");
        super.onDestroy();
    }

    private void goHome() {
        ComponentName target = resolveCustomHome(this);
        if (target != null && start(target)) {
            return;
        }
        if (start(DUMBTV_HOME)) {
            return;
        }
        Log.w(TAG, "custom launcher unavailable - falling back to the Amazon launcher");
        HomeBridgeTrace.event(this, "GO_HOME_FALLBACK", "amazon");
        if (!start(AMAZON_HOME)) {
            Log.e(TAG, "Amazon launcher fallback also failed; leaving HOME resolution to the system");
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
