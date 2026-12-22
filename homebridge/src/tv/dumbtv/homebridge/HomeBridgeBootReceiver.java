package tv.dumbtv.homebridge;

import android.content.BroadcastReceiver;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.os.Build;
import android.os.SystemClock;
import android.os.UserManager;
import android.util.Log;

/**
 * Starts your custom launcher as early as possible after a reboot and arms
 * the guard service.
 *
 * <p>Boot ordering on Fire OS 6: the HOME resolution already starts
 * {@link HomeBridgeActivity} before {@code BOOT_COMPLETED} is delivered, so
 * this receiver is the fallback (and the tracer). The custom launcher is
 * resolved at runtime via {@link HomeBridgeActivity#resolveCustomHome},
 * falling back to {@code tv.dumbtv.home/.Home} and then the stock launcher.
 *
 * <p>v5 removed the old "pre-warm" broadcast: a non-system app cannot send
 * {@code BOOT_COMPLETED} on API 25 ({@code PREWARM_FAILED ... not allowed to
 * send broadcast BOOT_COMPLETED} on every boot), so it was pure trace noise
 * with zero behavioural effect.
 */
public class HomeBridgeBootReceiver extends BroadcastReceiver {

    private static final String TAG = "DumbTVHomeBridge";
    private static final String ACTION_LOCKED_BOOT_COMPLETED =
            "android.intent.action.LOCKED_BOOT_COMPLETED";
    private static final String ACTION_BOOT_COMPLETED = Intent.ACTION_BOOT_COMPLETED;
    private static final String ACTION_USER_UNLOCKED =
            "android.intent.action.USER_UNLOCKED";

    private static final int LAUNCH_FLAGS =
            Intent.FLAG_ACTIVITY_NEW_TASK
            | Intent.FLAG_ACTIVITY_CLEAR_TOP
            | Intent.FLAG_ACTIVITY_SINGLE_TOP
            | Intent.FLAG_ACTIVITY_NO_ANIMATION;

    @Override
    public void onReceive(Context context, Intent intent) {
        if (context == null || intent == null) {
            return;
        }
        final String action = intent.getAction();
        if (!ACTION_BOOT_COMPLETED.equals(action)
                && !ACTION_LOCKED_BOOT_COMPLETED.equals(action)
                && !ACTION_USER_UNLOCKED.equals(action)
                && !Intent.ACTION_MY_PACKAGE_REPLACED.equals(action)) {
            return;
        }

        HomeBridgeTrace.event(context, "RECEIVE_" + shortName(action),
                "unlocked=" + isUserUnlocked(context));

        if (!isUserUnlocked(context)) {
            Log.i(TAG, action + " received while user is locked; HOME resolution will handle it");
            return;
        }

        HomeBridgeGuardService.start(context, "boot_receiver");
        if (ACTION_BOOT_COMPLETED.equals(action)) {
            HomeBridgeGuardService.scheduleLauncherKill(context, 20_000L);
        }

        ComponentName custom = HomeBridgeActivity.resolveCustomHome(context);
        if (custom != null && start(context, custom)) {
            HomeBridgeActivity.signalRealHomeReady(context, 0L);
            return;
        }
        if (start(context, new ComponentName("tv.dumbtv.home", "tv.dumbtv.home.Home"))) {
            HomeBridgeActivity.signalRealHomeReady(context, 0L);
            return;
        }
        Log.w(TAG, "custom launcher unavailable at boot - falling back to the Amazon launcher");
        start(context, new ComponentName("com.amazon.tv.launcher",
                "com.amazon.tv.launcher.ui.HomeActivity_vNext"));
    }

    private static boolean start(Context context, ComponentName component) {
        Intent intent = new Intent(Intent.ACTION_MAIN);
        intent.setComponent(component);
        intent.addFlags(LAUNCH_FLAGS);
        final long begin = SystemClock.elapsedRealtime();
        try {
            context.startActivity(intent);
            HomeBridgeTrace.event(context, "BOOT_START_ACTIVITY",
                    component.flattenToShortString() + " "
                            + (SystemClock.elapsedRealtime() - begin) + "ms");
            return true;
        } catch (RuntimeException e) {
            Log.w(TAG, "cannot start " + component.flattenToShortString() + ": " + e);
            HomeBridgeTrace.event(context, "BOOT_START_ACTIVITY_FAILED",
                    component.flattenToShortString() + " " + e);
            return false;
        }
    }

    private static String shortName(String action) {
        int dot = action.lastIndexOf('.');
        return dot < 0 ? action : action.substring(dot + 1);
    }

    private static boolean isUserUnlocked(Context context) {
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
}
