package app.maxwell.companion;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.database.Cursor;
import android.net.Uri;
import android.os.Bundle;
import android.util.Log;

import org.json.JSONException;
import org.json.JSONObject;

import java.util.List;

/**
 * NotificationsProvider is where the agent reaches the companion's notifications. Android
 * lets the shell user connect to no socket of an app, but it lets it call an app's provider,
 * so the agent calls wait, which answers the queued events or nothing after a while, and act.
 * Only a caller that may inject input reaches it, which the shell user may and no app from a
 * store can.
 */
public final class NotificationsProvider extends ContentProvider {
    static final String METHOD_WAIT = "wait";
    static final String METHOD_SNAPSHOT = "snapshot";
    static final String METHOD_ACT = "act";
    static final String KEY_EVENTS = "events";
    static final String KEY_DONE = "done";
    static final String KEY_SESSION = "session";
    static final String KEY_SUPERSEDED = "superseded";
    private static final long WAIT_MILLIS = 20_000;

    @Override
    public boolean onCreate() {
        return true;
    }

    @Override
    public Bundle call(String method, String arg, Bundle extras) {
        Bundle answer = new Bundle();
        try {
            if (METHOD_WAIT.equals(method)) {
                List<String> events = NotificationEvents.take(arg, WAIT_MILLIS);
                if (events == null) {
                    answer.putBoolean(KEY_SUPERSEDED, true);
                } else {
                    answer.putStringArray(KEY_EVENTS, events.toArray(new String[0]));
                }
            } else if (METHOD_SNAPSHOT.equals(method)) {
                answer.putString(KEY_SESSION, NotificationEvents.startSession());
                NotificationRelay.snapshot();
                Presence.resend();
            } else if (METHOD_ACT.equals(method) && arg != null) {
                answer.putBoolean(KEY_DONE, NotificationRelay.act(new JSONObject(arg)));
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (JSONException | RuntimeException e) {
            Log.w("MaxwellNotifications", "The agent's " + method + " failed: " + e);
        }
        return answer;
    }

    @Override
    public Cursor query(Uri uri, String[] projection, String selection, String[] selectionArgs, String sortOrder) {
        return null;
    }

    @Override
    public String getType(Uri uri) {
        return null;
    }

    @Override
    public Uri insert(Uri uri, ContentValues values) {
        return null;
    }

    @Override
    public int delete(Uri uri, String selection, String[] selectionArgs) {
        return 0;
    }

    @Override
    public int update(Uri uri, ContentValues values, String selection, String[] selectionArgs) {
        return 0;
    }
}
