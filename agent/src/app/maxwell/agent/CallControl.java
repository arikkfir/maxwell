package app.maxwell.agent;

import static app.maxwell.agent.ShellEnvironment.describe;
import static app.maxwell.agent.ShellEnvironment.invoke;
import static app.maxwell.agent.ShellEnvironment.log;

import android.content.Context;
import android.telecom.TelecomManager;
import android.telephony.PhoneStateListener;
import android.telephony.TelephonyManager;

import java.io.IOException;

/**
 * CallControl is what the Mac may do to a call besides carrying its audio: learn that the
 * phone rings and who calls, answer, and end the call. It asks Android's telecom service as
 * the shell user, which holds the permissions an app would have to be granted, and falls back
 * to the keys of a headset where telecom refuses. The agent owns one for its whole run.
 */
final class CallControl {
    static final int STATE_IDLE = 0;
    static final int STATE_RINGING = 1;
    static final int STATE_ACTIVE = 2;

    private static final String KEYCODE_CALL = "5";
    private static final String KEYCODE_ENDCALL = "6";

    private final TelephonyManager telephonyManager;
    private final TelecomManager telecomManager;
    private volatile String ringingNumber = "";
    private boolean emergencyUnknownLogged;

    CallControl(Context context, TelephonyManager telephonyManager) {
        this.telephonyManager = telephonyManager;
        this.telecomManager = ShellEnvironment.telecomManager(context);
        listenForRingingNumber();
    }

    // Only the listener is told who calls. Without it the Mac still learns that the phone rings.
    private void listenForRingingNumber() {
        try {
            PhoneStateListener listener = new PhoneStateListener(Runnable::run) {
                @Override
                public void onCallStateChanged(int state, String phoneNumber) {
                    ringingNumber = state == TelephonyManager.CALL_STATE_RINGING && phoneNumber != null ? phoneNumber : "";
                }
            };
            telephonyManager.listen(listener, PhoneStateListener.LISTEN_CALL_STATE);
        } catch (RuntimeException e) {
            log("Could not listen for the caller's number, calls will show without it: " + describe(e));
        }
    }

    /** The phone's call state as the Mac needs it, or idle when Android will not say. */
    int state() {
        try {
            switch (telephonyManager.getCallState()) {
                case TelephonyManager.CALL_STATE_RINGING:
                    return STATE_RINGING;
                case TelephonyManager.CALL_STATE_OFFHOOK:
                    return STATE_ACTIVE;
                default:
                    return STATE_IDLE;
            }
        } catch (RuntimeException e) {
            log("Could not read the call state (" + describe(e) + "), treating the phone as idle.");
            return STATE_IDLE;
        }
    }

    /** The number of the call that rings now, or empty when there is none or Android withheld it. */
    String ringingNumber() {
        return ringingNumber;
    }

    /** Whether the active call is an emergency call, which the agent must leave on the phone. */
    boolean inEmergencyCall() {
        try {
            return (Boolean) invoke(telecomManager, "isInEmergencyCall", new Class<?>[0]);
        } catch (ReflectiveOperationException | RuntimeException e) {
            // Treating every call as an emergency would take all calls away from the Mac.
            if (!emergencyUnknownLogged) {
                emergencyUnknownLogged = true;
                log("Cannot tell emergency calls apart (" + describe(e) + "): they will be carried like any call.");
            }
            return false;
        }
    }

    void answer() {
        try {
            telecomManager.acceptRingingCall();
            log("Answered the call.");
        } catch (RuntimeException e) {
            log("Telecom refused to answer (" + describe(e) + "), pressing the call key.");
            pressKey(KEYCODE_CALL);
        }
    }

    /** Ends the active call, or declines the one that rings. */
    void end() {
        try {
            if (telecomManager.endCall()) {
                log("Ended the call.");
                return;
            }
            log("Telecom had no call to end, pressing the end key.");
        } catch (RuntimeException e) {
            log("Telecom refused to end the call (" + describe(e) + "), pressing the end key.");
        }
        pressKey(KEYCODE_ENDCALL);
    }

    private static void pressKey(String keyCode) {
        try {
            int exitCode = new ProcessBuilder("input", "keyevent", keyCode).inheritIO().start().waitFor();
            if (exitCode != 0) {
                log("Pressing key " + keyCode + " failed with exit code " + exitCode + ".");
            }
        } catch (IOException e) {
            log("Could not press key " + keyCode + ": " + describe(e));
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }
}
