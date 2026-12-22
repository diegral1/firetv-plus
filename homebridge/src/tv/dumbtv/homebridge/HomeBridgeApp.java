package tv.dumbtv.homebridge;

import android.app.Application;

/**
 * Direct-boot Application for HomeBridge v7.
 *
 * <p>Runs before {@code HomeBridgeActivity.onCreate()} and signals
 * {@code bootanim.real_home_ready=1} immediately, chasing the earlier
 * {@code part01} loop boundary of Fire OS' BootAnimation instead of missing
 * it while waiting for USER_UNLOCKED.
 */
public class HomeBridgeApp extends Application {

    @Override
    public void onCreate() {
        super.onCreate();
        HomeBridgeActivity.signalRealHomeReady(this, 0L);
    }
}
