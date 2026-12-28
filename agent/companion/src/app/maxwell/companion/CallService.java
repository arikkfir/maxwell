package app.maxwell.companion;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import android.telecom.Call;
import android.telecom.InCallService;
import android.telecom.VideoProfile;

import java.util.List;

/**
 * CallService is Maxwell's foothold inside the phone's calls. Android lets only an in-call
 * service act on a call itself, such as sending a keypad key to the line, which the agent
 * cannot do as the shell user, or holding one call for another. Telecom binds this service
 * while the phone has a call, and it then takes requests that the agent broadcasts, from
 * senders that may inject input alone: the shell user may, and no app from a store can.
 */
public final class CallService extends InCallService {
    private static final String ACTION_PRESS_KEY = "app.maxwell.companion.PRESS_KEY";
    private static final String EXTRA_KEY = "key";
    private static final String ACTION_CALLS = "app.maxwell.companion.CALLS";
    private static final String EXTRA_REQUEST = "request";
    private static final String REQUEST_ANSWER = "answer";
    private static final String REQUEST_DECLINE = "decline";
    private static final String REQUEST_SWAP = "swap";
    private static final String REQUEST_MERGE = "merge";
    private static final String SENDER_PERMISSION = "android.permission.INJECT_EVENTS";
    private static final String KEYPAD_KEYS = "0123456789*#";
    private static final int KEY_TONE_MILLIS = 200;
    private static final int RESULT_SENT = 1;
    private static final int RESULT_NO_ACTIVE_CALL = 2;
    private static final int RESULT_CALLS = 1;

    private final Handler handler = new Handler(Looper.getMainLooper());
    private final BroadcastReceiver keyReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            String key = intent.getStringExtra(EXTRA_KEY);
            boolean sent = key != null && key.length() == 1 && KEYPAD_KEYS.contains(key) && sendKey(key.charAt(0));
            setResultCode(sent ? RESULT_SENT : RESULT_NO_ACTIVE_CALL);
        }
    };

    private final BroadcastReceiver callsReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            String request = intent.getStringExtra(EXTRA_REQUEST);
            if (request != null) {
                act(request);
            }
            setResultCode(RESULT_CALLS);
            setResultData(describeCalls());
        }
    };

    @Override
    public void onCreate() {
        super.onCreate();
        registerReceiver(keyReceiver, new IntentFilter(ACTION_PRESS_KEY), SENDER_PERMISSION, null, Context.RECEIVER_EXPORTED);
        registerReceiver(callsReceiver, new IntentFilter(ACTION_CALLS), SENDER_PERMISSION, null, Context.RECEIVER_EXPORTED);
    }

    @Override
    public void onDestroy() {
        unregisterReceiver(callsReceiver);
        unregisterReceiver(keyReceiver);
        super.onDestroy();
    }

    // Which key is never logged: keys spell PINs and account numbers.
    private boolean sendKey(char key) {
        // A conference takes the key itself: the calls merged into it are active too, and ignore one.
        Call activeCall = callInState(Call.STATE_ACTIVE);
        if (activeCall == null) {
            return false;
        }
        activeCall.playDtmfTone(key);
        handler.postDelayed(activeCall::stopDtmfTone, KEY_TONE_MILLIS);
        return true;
    }

    // What the Mac asked for a second call. A request that no call fits does nothing.
    private void act(String request) {
        Call ringingCall = callInState(Call.STATE_RINGING);
        Call activeCall = callInState(Call.STATE_ACTIVE);
        Call heldCall = callInState(Call.STATE_HOLDING);
        if (request.equals(REQUEST_ANSWER) && ringingCall != null) {
            // Telecom holds the active call for the one it answers.
            ringingCall.answer(VideoProfile.STATE_AUDIO_ONLY);
        } else if (request.equals(REQUEST_DECLINE) && ringingCall != null) {
            ringingCall.reject(false, null);
        } else if (request.equals(REQUEST_SWAP) && heldCall != null) {
            // Telecom holds the active call for the one it takes off hold.
            heldCall.unhold();
        } else if (request.equals(REQUEST_MERGE) && activeCall != null) {
            List<Call> conferenceableCalls = activeCall.getConferenceableCalls();
            if (!conferenceableCalls.isEmpty()) {
                activeCall.conference(conferenceableCalls.get(0));
            } else if (activeCall.getDetails().can(Call.Details.CAPABILITY_MERGE_CONFERENCE)) {
                activeCall.mergeConference();
            }
        }
    }

    private Call callInState(int state) {
        for (Call call : getCalls()) {
            if (call.getParent() == null && call.getDetails().getState() == state) {
                return call;
            }
        }
        return null;
    }

    // The phone's calls for the agent, which passes them to the Mac as they are: an entry for each
    // call, `;` between them, each a state letter, `c` for a conference, `m` for a call that can
    // take another into a conference, `:` and the other party's number.
    private String describeCalls() {
        StringBuilder calls = new StringBuilder();
        for (Call call : getCalls()) {
            String state = stateLetter(call.getDetails().getState());
            // A conference's own calls show as the conference.
            if (call.getParent() != null || state.isEmpty()) {
                continue;
            }
            boolean mergeable = !call.getConferenceableCalls().isEmpty()
                    || call.getDetails().can(Call.Details.CAPABILITY_MERGE_CONFERENCE);
            Uri handle = call.getDetails().getHandle();
            String number = handle != null && "tel".equals(handle.getScheme())
                    ? handle.getSchemeSpecificPart().replaceAll("[^0-9+*#]", "") : "";
            calls.append(calls.length() > 0 ? ";" : "").append(state)
                    .append(call.getChildren().isEmpty() ? "" : "c").append(mergeable ? "m" : "")
                    .append(':').append(number);
        }
        return calls.toString();
    }

    private static String stateLetter(int state) {
        switch (state) {
            case Call.STATE_RINGING:
                return "r";
            case Call.STATE_ACTIVE:
                return "a";
            case Call.STATE_HOLDING:
                return "h";
            case Call.STATE_DIALING:
            case Call.STATE_CONNECTING:
                return "d";
            default:
                return "";
        }
    }
}
