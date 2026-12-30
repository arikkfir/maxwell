package app.maxwell.agent;

import static app.maxwell.agent.ShellEnvironment.describe;
import static app.maxwell.agent.ShellEnvironment.log;

import android.content.AttributionSource;
import android.os.Binder;
import android.os.Bundle;
import android.os.IBinder;

import java.io.DataOutputStream;
import java.io.IOException;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;

/**
 * Notifications carries the phone's notifications to the Mac and the Mac's requests back.
 * The companion app's listener holds them, since Android hands notifications only to an app,
 * and its provider is where the agent waits for them: Android lets the shell user call an
 * app's provider but connect to none of its sockets. The agent calls it in its own process,
 * as the shell's content command does, rather than starting that command for each wait.
 */
final class Notifications {
    private static final String AUTHORITY = "app.maxwell.companion.notifications";
    private static final String LISTENER = "app.maxwell.companion/.NotificationRelay";
    private static final String PACKAGE_NAME = "app.maxwell.companion";
    private static final int USER_ID = 0;
    // After a failed call: the companion may be installing, or Android may not have connected its listener yet.
    private static final int ACT_ATTEMPT_COUNT = 3;
    private static final int RETRY_MILLIS = 3000;

    private final IBinder token = new Binder();
    private Object provider;
    private Method callMethod;

    /** Lets the companion's listener read notifications, sign-in codes included, and tell where the owner is. */
    static void allow() throws InterruptedException {
        Companion.allow("read notifications", "cmd", "notification", "allow_listener", LISTENER);
        Companion.allow("read sign-in codes", "appops", "set", PACKAGE_NAME, "RECEIVE_SENSITIVE_NOTIFICATIONS", "allow");
        Companion.allow("count steps", "pm", "grant", PACKAGE_NAME, "android.permission.ACTIVITY_RECOGNITION");
        Companion.allow("send its Bluetooth signal", "pm", "grant", PACKAGE_NAME, "android.permission.BLUETOOTH_ADVERTISE");
    }

    /**
     * Sends the Mac the phone's notifications as they come, after all it shows now, until
     * reader ends. Each event is a line of JSON, which crosses in chunks.
     */
    void share(DataOutputStream output, Thread reader) {
        String session = null;
        boolean failureLogged = false;
        try {
            while (reader.isAlive()) {
                try {
                    if (session == null) {
                        Bundle started = call("snapshot", null);
                        session = started == null ? null : started.getString("session");
                        if (session == null) {
                            throw new IllegalStateException("the companion named no session");
                        }
                        log("The companion sends the Mac the phone's notifications.");
                    }
                    Bundle answer = call("wait", session);
                    if (answer != null && answer.getBoolean("superseded")) {
                        // Another connection's snapshot came after this one's: this one starts again.
                        session = null;
                        Thread.sleep(RETRY_MILLIS);
                        continue;
                    }
                    String[] events = answer == null ? null : answer.getStringArray("events");
                    if (events != null) {
                        for (String event : events) {
                            Wire.writeChunked(output, Wire.TYPE_NOTIFICATION_EVENT, event.getBytes(StandardCharsets.UTF_8));
                        }
                    }
                    failureLogged = false;
                } catch (ReflectiveOperationException | RuntimeException e) {
                    // Events may have been lost with the call, so the Mac starts again from a snapshot.
                    session = null;
                    forgetProvider();
                    if (!failureLogged) {
                        failureLogged = true;
                        log("Could not reach the companion's notifications, trying again: " + describe(e));
                    }
                    Thread.sleep(RETRY_MILLIS);
                }
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (IOException e) {
            log("Sending the Mac the phone's notifications ended: " + describe(e));
        }
    }

    private synchronized void forgetProvider() {
        provider = null;
    }

    /** Does what the Mac asked of a notification, a line of JSON, and says whether the companion could. */
    boolean act(String request) {
        // The companion may be starting, after an install or after Android stopped it. Only finding it is
        // tried again: a call that reached it may have replied already, and a reply must not go twice.
        for (int attempt = 1; ; attempt++) {
            Object[] found;
            try {
                found = provider();
            } catch (ReflectiveOperationException | RuntimeException e) {
                forgetProvider();
                if (attempt == ACT_ATTEMPT_COUNT) {
                    log("Could not reach the companion with the Mac's request: " + describe(e));
                    return false;
                }
                try {
                    Thread.sleep(RETRY_MILLIS);
                } catch (InterruptedException interrupted) {
                    Thread.currentThread().interrupt();
                    return false;
                }
                continue;
            }
            try {
                Bundle answer = call(found, "act", request);
                return answer != null && answer.getBoolean("done");
            } catch (ReflectiveOperationException | RuntimeException e) {
                forgetProvider();
                log("Could not pass the Mac's request to the companion: " + describe(e));
                return false;
            }
        }
    }

    // The provider, as the content command gets it: from the activity manager, for a caller that is no app.
    // Not under the lock while it waits, so that a request of the Mac's goes through meanwhile.
    private Bundle call(String method, String arg) throws ReflectiveOperationException {
        return call(provider(), method, arg);
    }

    private Bundle call(Object[] found, String method, String arg) throws ReflectiveOperationException {
        AttributionSource caller = new AttributionSource.Builder(ShellEnvironment.SHELL_UID)
                .setPackageName(ShellEnvironment.SHELL_PACKAGE).build();
        return (Bundle) ((Method) found[1]).invoke(found[0], caller, AUTHORITY, method, arg, null);
    }

    private synchronized Object[] provider() throws ReflectiveOperationException {
        if (provider == null) {
            Object activityManager = Class.forName("android.app.ActivityManager").getMethod("getService").invoke(null);
            // Looked up on the interfaces: the objects are of AIDL's proxy classes, which aren't public.
            Method getProvider = Class.forName("android.app.IActivityManager").getMethod("getContentProviderExternal",
                    String.class, int.class, IBinder.class, String.class);
            getProvider.setAccessible(true);
            Object holder = getProvider.invoke(activityManager, AUTHORITY, USER_ID, token, "maxwell");
            if (holder == null) {
                throw new IllegalStateException("the phone has no provider " + AUTHORITY);
            }
            Field providerField = holder.getClass().getField("provider");
            providerField.setAccessible(true);
            provider = providerField.get(holder);
            callMethod = Class.forName("android.content.IContentProvider").getMethod("call", AttributionSource.class,
                    String.class, String.class, String.class, Bundle.class);
            callMethod.setAccessible(true);
        }
        return new Object[] {provider, callMethod};
    }
}
