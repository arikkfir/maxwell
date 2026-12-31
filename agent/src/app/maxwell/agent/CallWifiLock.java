package app.maxwell.agent;

import static app.maxwell.agent.ShellEnvironment.describe;
import static app.maxwell.agent.ShellEnvironment.log;

import android.app.ActivityManager;
import android.content.Context;
import android.net.wifi.WifiManager;

/**
 * CallWifiLock asks Android to keep the phone's Wi-Fi out of power save, in which the router
 * holds the Mac's packets back for up to a second. The agent holds it while a call is on the Mac.
 * Android drops it by itself if the agent dies.
 */
final class CallWifiLock {
    private CallWifiLock() {
    }

    /** The lock, held, or null when Android refused it: the call then goes on without it. */
    // Android made this mode for voice calls with the screen off. Newer versions may turn it into
    // the low-latency mode, which works then only for some callers, the shell user among them.
    @SuppressWarnings("deprecation")
    static WifiManager.WifiLock acquire(Context context) {
        try {
            WifiManager.WifiLock wifiLock = context.getSystemService(WifiManager.class)
                    .createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "maxwell-call");
            wifiLock.setReferenceCounted(false);
            wifiLock.acquire();
            log("Asked Android to keep the Wi-Fi awake for the call. The agent's importance is " + importance(context)
                    + ": above " + ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND_SERVICE + " Android may ignore it.");
            return wifiLock;
        } catch (RuntimeException e) {
            log("Android refused to keep the Wi-Fi awake for the call: " + describe(e));
            return null;
        }
    }

    // Hidden from apps, and open to the shell user.
    private static String importance(Context context) {
        try {
            return String.valueOf(ActivityManager.class.getMethod("getUidImportance", int.class)
                    .invoke(context.getSystemService(ActivityManager.class), ShellEnvironment.SHELL_UID));
        } catch (ReflectiveOperationException | RuntimeException e) {
            return "unknown (" + describe(e) + ")";
        }
    }
}
