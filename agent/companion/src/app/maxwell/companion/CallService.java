package app.maxwell.companion;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.os.Handler;
import android.os.Looper;
import android.telecom.Call;
import android.telecom.InCallService;

/**
 * CallService is Maxwell's foothold inside the phone's calls. Android lets only an in-call
 * service act on a call itself, such as sending a keypad key to the line, which the agent
 * cannot do as the shell user. Telecom binds this service while the phone has a call, and it
 * then takes requests that the agent broadcasts, from senders that may inject input alone:
 * the shell user may, and no app from a store can.
 */
public final class CallService extends InCallService {
    private static final String ACTION_PRESS_KEY = "app.maxwell.companion.PRESS_KEY";
    private static final String EXTRA_KEY = "key";
    private static final String SENDER_PERMISSION = "android.permission.INJECT_EVENTS";
    private static final String KEYPAD_KEYS = "0123456789*#";
    private static final int KEY_TONE_MILLIS = 200;
    private static final int RESULT_SENT = 1;
    private static final int RESULT_NO_ACTIVE_CALL = 2;

    private final Handler handler = new Handler(Looper.getMainLooper());
    private final BroadcastReceiver keyReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            String key = intent.getStringExtra(EXTRA_KEY);
            boolean sent = key != null && key.length() == 1 && KEYPAD_KEYS.contains(key) && sendKey(key.charAt(0));
            setResultCode(sent ? RESULT_SENT : RESULT_NO_ACTIVE_CALL);
        }
    };

    @Override
    public void onCreate() {
        super.onCreate();
        registerReceiver(keyReceiver, new IntentFilter(ACTION_PRESS_KEY), SENDER_PERMISSION, null, Context.RECEIVER_EXPORTED);
    }

    @Override
    public void onDestroy() {
        unregisterReceiver(keyReceiver);
        super.onDestroy();
    }

    // Which key is never logged: keys spell PINs and account numbers.
    private boolean sendKey(char key) {
        for (Call call : getCalls()) {
            if (call.getDetails().getState() == Call.STATE_ACTIVE) {
                call.playDtmfTone(key);
                handler.postDelayed(call::stopDtmfTone, KEY_TONE_MILLIS);
                return true;
            }
        }
        return false;
    }
}
