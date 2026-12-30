package app.maxwell.companion;

import android.app.Notification;
import android.app.NotificationManager;
import android.app.Person;
import android.content.Context;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.Icon;
import android.os.Bundle;
import android.os.Parcelable;
import android.service.notification.NotificationListenerService;
import android.service.notification.StatusBarNotification;
import android.util.Base64;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.TimeUnit;

/**
 * NotificationEvents turns the phone's notifications into the events the Mac reads, as JSON,
 * and queues them until the agent takes them. It leaves out what is status rather than news:
 * ongoing notifications, bundle summaries and the companion's own. The design page
 * docs/maxwell/designs/notifications.mdx lists the fields.
 */
final class NotificationEvents {
    private static final int QUEUED_EVENT_LIMIT = 500;
    private static final int MESSAGE_LIMIT = 5;
    private static final int TEXT_CHARACTER_LIMIT = 4000;
    private static final int ICON_PIXEL_SIZE = 96;
    private static final int PICTURE_PIXEL_SIZE = 640;
    private static final int PICTURE_JPEG_QUALITY = 75;
    // Well below the 1 MB that one binder answer may carry.
    private static final int TAKEN_CHARACTER_LIMIT = 200_000;
    private static final int EVENT_CHARACTER_LIMIT = 150_000;
    // Android shows three buttons, and the Mac as many.
    private static final int ACTION_LIMIT = 6;
    private static final int ACTION_TITLE_CHARACTER_LIMIT = 100;
    private static final List<String> queued = new ArrayList<>();
    private static long session;

    private NotificationEvents() {
    }

    static void add(JSONObject event) {
        synchronized (queued) {
            if (queued.size() >= QUEUED_EVENT_LIMIT) {
                // A Mac that has not asked for so long is gone; it takes a snapshot when it comes back.
                queued.remove(0);
            }
            queued.add(event.toString());
            queued.notifyAll();
        }
    }

    /**
     * Starts a session for a Mac that connects: what was queued for the one before is dropped,
     * and a wait of an older session ends with nothing, so it can't take the new one's events.
     */
    static String startSession() {
        synchronized (queued) {
            queued.clear();
            session++;
            queued.notifyAll();
            return Long.toString(session);
        }
    }

    /**
     * Waits up to timeoutMillis for events of the session, and takes those that fit in one
     * answer; the rest wait for the next call. Answers null once a newer session has started.
     */
    static List<String> take(String sessionName, long timeoutMillis) throws InterruptedException {
        long deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(timeoutMillis);
        List<String> taken = new ArrayList<>();
        synchronized (queued) {
            if (!Long.toString(session).equals(sessionName)) {
                return null;
            }
            while (queued.isEmpty()) {
                long leftMillis = TimeUnit.NANOSECONDS.toMillis(deadline - System.nanoTime());
                if (leftMillis <= 0) {
                    return taken;
                }
                queued.wait(leftMillis);
                if (!Long.toString(session).equals(sessionName)) {
                    return null;
                }
            }
            int characterCount = 0;
            while (!queued.isEmpty() && (taken.isEmpty() || characterCount + queued.get(0).length() <= TAKEN_CHARACTER_LIMIT)) {
                characterCount += queued.get(0).length();
                taken.add(queued.remove(0));
            }
            return taken;
        }
    }

    static JSONObject removed(String key) {
        return event("removed", "key", key);
    }

    static JSONObject snapshot(List<String> keys) {
        return event("snapshot", "keys", new JSONArray(keys));
    }

    /** Says that Android has not connected the listener, so no notification can cross. */
    static JSONObject unavailable() {
        return event("unavailable");
    }

    /** The event for a posted notification, or null for one that is status rather than news. */
    static JSONObject posted(Context context, StatusBarNotification posted, NotificationListenerService.RankingMap rankingMap) {
        Notification notification = posted.getNotification();
        int flags = notification.flags;
        boolean status = (flags & (Notification.FLAG_ONGOING_EVENT | Notification.FLAG_FOREGROUND_SERVICE
                | Notification.FLAG_GROUP_SUMMARY)) != 0
                || notification.extras.containsKey(Notification.EXTRA_MEDIA_SESSION)
                || Notification.CATEGORY_PROGRESS.equals(notification.category)
                || Notification.CATEGORY_TRANSPORT.equals(notification.category)
                || Notification.CATEGORY_NAVIGATION.equals(notification.category)
                || Notification.CATEGORY_STOPWATCH.equals(notification.category)
                || context.getPackageName().equals(posted.getPackageName());
        if (status) {
            return null;
        }
        try {
            Bundle extras = notification.extras;
            JSONObject event = event("posted")
                    .put("key", posted.getKey())
                    .put("package", posted.getPackageName())
                    .put("app", appName(context, posted.getPackageName()))
                    .put("postTime", posted.getPostTime())
                    .putOpt("channel", notification.getChannelId())
                    .putOpt("category", notification.category)
                    .putOpt("title", text(extras.getCharSequence(Notification.EXTRA_TITLE)))
                    .putOpt("text", text(firstOf(extras.getCharSequence(Notification.EXTRA_BIG_TEXT),
                            extras.getCharSequence(Notification.EXTRA_TEXT))))
                    .putOpt("subText", text(extras.getCharSequence(Notification.EXTRA_SUB_TEXT)))
                    .putOpt("conversation", text(extras.getCharSequence(Notification.EXTRA_CONVERSATION_TITLE)))
                    .put("isGroup", extras.getBoolean(Notification.EXTRA_IS_GROUP_CONVERSATION))
                    .putOpt("shortcut", notification.getShortcutId())
                    .put("onlyAlertOnce", (flags & Notification.FLAG_ONLY_ALERT_ONCE) != 0)
                    .put("silent", silent(posted.getKey(), rankingMap))
                    .put("canOpen", notification.contentIntent != null);
            event.putOpt("messages", messages(extras));
            event.putOpt("actions", actions(notification));
            event.putOpt("appIcon", png(appIcon(context, posted.getPackageName())));
            event.putOpt("largeIcon", png(iconDrawable(context, notification.getLargeIcon())));
            Parcelable picture = extras.getParcelable(Notification.EXTRA_PICTURE);
            if (picture instanceof Bitmap) {
                event.putOpt("picture", jpeg((Bitmap) picture));
            }
            // An event must fit in one answer of the provider, so the largest pictures go first.
            for (String name : new String[] {"picture", "largeIcon", "appIcon"}) {
                if (event.toString().length() <= EVENT_CHARACTER_LIMIT) {
                    break;
                }
                event.remove(name);
            }
            return event;
        } catch (JSONException | RuntimeException e) {
            android.util.Log.w("MaxwellNotifications", "Could not read a notification of " + posted.getPackageName() + ": " + e);
            return null;
        }
    }

    private static JSONObject event(String name) {
        return event(name, null, null);
    }

    private static JSONObject event(String name, String key, Object value) {
        try {
            return new JSONObject().put("event", name).putOpt(key, value);
        } catch (JSONException e) {
            throw new IllegalStateException(e);
        }
    }

    // Whether the phone itself makes no sound for it, so that the Mac makes none either.
    private static boolean silent(String key, NotificationListenerService.RankingMap rankingMap) {
        NotificationListenerService.Ranking ranking = new NotificationListenerService.Ranking();
        return rankingMap != null && rankingMap.getRanking(key, ranking)
                && ranking.getImportance() <= NotificationManager.IMPORTANCE_LOW;
    }

    private static JSONArray messages(Bundle extras) throws JSONException {
        Parcelable[] parcels = extras.getParcelableArray(Notification.EXTRA_MESSAGES, Parcelable.class);
        if (parcels == null || parcels.length == 0) {
            return null;
        }
        JSONArray messages = new JSONArray();
        for (int i = Math.max(0, parcels.length - MESSAGE_LIMIT); i < parcels.length; i++) {
            if (!(parcels[i] instanceof Bundle)) {
                continue;
            }
            Bundle message = (Bundle) parcels[i];
            Person sender = message.getParcelable("sender_person", Person.class);
            CharSequence senderName = sender != null ? sender.getName() : message.getCharSequence("sender");
            messages.put(new JSONObject()
                    .putOpt("sender", text(senderName))
                    .putOpt("text", text(message.getCharSequence("text")))
                    .put("time", message.getLong("time")));
        }
        return messages;
    }

    private static JSONArray actions(Notification notification) throws JSONException {
        if (notification.actions == null || notification.actions.length == 0) {
            return null;
        }
        JSONArray actions = new JSONArray();
        for (int index = 0; index < Math.min(notification.actions.length, ACTION_LIMIT); index++) {
            Notification.Action action = notification.actions[index];
            boolean reply = false;
            if (action.getRemoteInputs() != null) {
                for (android.app.RemoteInput remoteInput : action.getRemoteInputs()) {
                    reply = reply || remoteInput.getAllowFreeFormInput();
                }
            }
            actions.put(new JSONObject()
                    .put("index", index)
                    .putOpt("title", text(action.title, ACTION_TITLE_CHARACTER_LIMIT))
                    .put("reply", reply)
                    .put("contextual", action.isContextual()));
        }
        return actions;
    }

    private static String appName(Context context, String packageName) {
        try {
            PackageManager packageManager = context.getPackageManager();
            ApplicationInfo info = packageManager.getApplicationInfo(packageName, 0);
            return packageManager.getApplicationLabel(info).toString();
        } catch (PackageManager.NameNotFoundException e) {
            return packageName;
        }
    }

    // The app's launcher icon: a notification's small icon is one colour only.
    private static Drawable appIcon(Context context, String packageName) {
        try {
            return context.getPackageManager().getApplicationIcon(packageName);
        } catch (PackageManager.NameNotFoundException e) {
            return null;
        }
    }

    private static Drawable iconDrawable(Context context, Icon icon) {
        try {
            return icon == null ? null : icon.loadDrawable(context);
        } catch (RuntimeException e) {
            return null;
        }
    }

    private static String png(Drawable drawable) {
        if (drawable == null) {
            return null;
        }
        Bitmap bitmap = Bitmap.createBitmap(ICON_PIXEL_SIZE, ICON_PIXEL_SIZE, Bitmap.Config.ARGB_8888);
        Canvas canvas = new Canvas(bitmap);
        drawable.setBounds(0, 0, ICON_PIXEL_SIZE, ICON_PIXEL_SIZE);
        drawable.draw(canvas);
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        bitmap.compress(Bitmap.CompressFormat.PNG, 100, bytes);
        return Base64.encodeToString(bytes.toByteArray(), Base64.NO_WRAP);
    }

    private static String jpeg(Bitmap picture) {
        float scale = Math.min(1f, (float) PICTURE_PIXEL_SIZE / Math.max(picture.getWidth(), picture.getHeight()));
        Bitmap scaled = Bitmap.createScaledBitmap(picture, Math.max(1, Math.round(picture.getWidth() * scale)),
                Math.max(1, Math.round(picture.getHeight() * scale)), true);
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        scaled.compress(Bitmap.CompressFormat.JPEG, PICTURE_JPEG_QUALITY, bytes);
        return Base64.encodeToString(bytes.toByteArray(), Base64.NO_WRAP);
    }

    private static CharSequence firstOf(CharSequence first, CharSequence second) {
        return first != null && first.length() > 0 ? first : second;
    }

    private static String text(CharSequence text) {
        return text(text, TEXT_CHARACTER_LIMIT);
    }

    private static String text(CharSequence text, int characterLimit) {
        if (text == null || text.length() == 0) {
            return null;
        }
        String plain = text.toString();
        return plain.length() > characterLimit ? plain.substring(0, characterLimit) : plain;
    }
}
