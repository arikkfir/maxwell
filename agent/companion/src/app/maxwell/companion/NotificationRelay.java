package app.maxwell.companion;

import android.app.ActivityOptions;
import android.app.Notification;
import android.app.PendingIntent;
import android.app.RemoteInput;
import android.content.Intent;
import android.os.Build;
import android.os.Bundle;
import android.service.notification.NotificationListenerService;
import android.service.notification.StatusBarNotification;
import android.util.Log;

import org.json.JSONException;
import org.json.JSONObject;

/**
 * NotificationRelay is the companion's notification listener: Android hands it every
 * notification the phone posts and removes, and it queues them for the agent, which waits for
 * them at NotificationsProvider. The agent switches it on as the shell user. It also does to a
 * notification what the Mac asks: reply, press one of its buttons, clear it, or open it.
 */
public final class NotificationRelay extends NotificationListenerService {
    private static final String TAG = "MaxwellNotifications";
    private static volatile NotificationRelay connected;

    @Override
    public void onListenerConnected() {
        connected = this;
        Presence.start(this);
        Log.i(TAG, "Connected: the Mac gets the phone's notifications.");
        snapshot();
    }

    private static final Object SNAPSHOT_LOCK = new Object();

    @Override
    public void onListenerDisconnected() {
        if (connected == this) {
            connected = null;
            Presence.stop();
        }
    }

    @Override
    public void onNotificationPosted(StatusBarNotification notification, RankingMap rankingMap) {
        synchronized (SNAPSHOT_LOCK) {
            JSONObject event = NotificationEvents.posted(this, notification, rankingMap);
            if (event != null) {
                NotificationEvents.add(event);
            }
        }
    }

    @Override
    public void onNotificationRemoved(StatusBarNotification notification, RankingMap rankingMap, int reason) {
        synchronized (SNAPSHOT_LOCK) {
            NotificationEvents.add(NotificationEvents.removed(notification.getKey()));
        }
    }

    /** Queues every notification the phone shows now, then their keys, so that a Mac that connects drops the rest. */
    static void snapshot() {
        // A notification posted meanwhile queues after the keys, so the Mac keeps it.
        synchronized (SNAPSHOT_LOCK) {
            takeSnapshot();
        }
    }

    private static void takeSnapshot() {
        NotificationRelay relay = connected;
        if (relay == null) {
            NotificationEvents.add(NotificationEvents.unavailable());
            return;
        }
        StatusBarNotification[] notifications = relay.getActiveNotifications();
        RankingMap rankingMap = relay.getCurrentRanking();
        java.util.List<String> keys = new java.util.ArrayList<>();
        if (notifications != null) {
            for (StatusBarNotification notification : notifications) {
                JSONObject event = NotificationEvents.posted(relay, notification, rankingMap);
                if (event != null) {
                    NotificationEvents.add(event);
                    keys.add(notification.getKey());
                }
            }
        }
        NotificationEvents.add(NotificationEvents.snapshot(keys));
    }

    /** Does what the Mac asked of one notification, and says whether it could. */
    static boolean act(JSONObject request) throws JSONException {
        NotificationRelay relay = connected;
        if (relay == null) {
            return false;
        }
        String key = request.getString("key");
        String kind = request.getString("act");
        if ("clear".equals(kind)) {
            relay.cancelNotification(key);
            return true;
        }
        StatusBarNotification found = null;
        StatusBarNotification[] notifications = relay.getActiveNotifications(new String[] {key});
        if (notifications != null && notifications.length > 0) {
            found = notifications[0];
        }
        if (found == null) {
            return false;
        }
        Notification notification = found.getNotification();
        try {
            if ("open".equals(kind)) {
                return notification.contentIntent != null && send(relay, notification.contentIntent, null);
            }
            int index = request.getInt("index");
            if (notification.actions == null || index < 0 || index >= notification.actions.length) {
                return false;
            }
            Notification.Action action = notification.actions[index];
            if ("reply".equals(kind)) {
                RemoteInput[] remoteInputs = action.getRemoteInputs();
                if (remoteInputs == null || remoteInputs.length == 0) {
                    return false;
                }
                Intent filledIn = new Intent();
                Bundle results = new Bundle();
                results.putCharSequence(remoteInputs[0].getResultKey(), request.getString("text"));
                RemoteInput.addResultsToIntent(remoteInputs, filledIn, results);
                return send(relay, action.actionIntent, filledIn);
            }
            return send(relay, action.actionIntent, null);
        } catch (PendingIntent.CanceledException | RuntimeException e) {
            Log.w(TAG, "Could not " + kind + " a notification: " + e);
            return false;
        }
    }

    // A notification's own intent, sent as if its button were tapped. Android lets an intent start a
    // screen from the background only when its sender says so, which this listener may.
    private static boolean send(NotificationRelay relay, PendingIntent intent, Intent filledIn) throws PendingIntent.CanceledException {
        if (intent == null) {
            return false;
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            intent.send(relay, 0, filledIn);
            return true;
        }
        ActivityOptions options = ActivityOptions.makeBasic()
                .setPendingIntentBackgroundActivityStartMode(ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOWED);
        intent.send(relay, 0, filledIn, null, null, null, options.toBundle());
        return true;
    }
}
