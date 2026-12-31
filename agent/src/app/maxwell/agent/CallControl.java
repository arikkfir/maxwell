package app.maxwell.agent;

import static app.maxwell.agent.ShellEnvironment.describe;
import static app.maxwell.agent.ShellEnvironment.invoke;
import static app.maxwell.agent.ShellEnvironment.log;

import android.content.Context;
import android.net.Uri;
import android.os.Bundle;
import android.telecom.TelecomManager;
import android.telephony.PhoneStateListener;
import android.telephony.SubscriptionManager;
import android.telephony.TelephonyManager;

import java.io.IOException;
import java.util.regex.Pattern;

/**
 * CallControl is what the Mac may do to a call besides carrying its audio: learn that the
 * phone rings and who calls, answer, end the call, and dial a number. It asks Android's telecom service as
 * the shell user, which holds the permissions an app would have to be granted, and falls back
 * to the keys of a headset where telecom refuses. The agent owns one for its whole run.
 */
final class CallControl {
    static final int STATE_IDLE = 0;
    static final int STATE_RINGING = 1;
    static final int STATE_ACTIVE = 2;

    private static final String KEYCODE_CALL = "5";
    private static final String KEYCODE_ENDCALL = "6";
    private static final String KEYPAD_KEYS = "0123456789*#";
    // What a dialler accepts: digits, the keypad's symbols, and the pause and wait marks.
    private static final Pattern DIALABLE_NUMBER = Pattern.compile("\\+?[0-9*#,;]{1,40}");

    private final TelephonyManager telephonyManager;
    private final TelecomManager telecomManager;
    private volatile String ringingNumber = "";
    private boolean emergencyUnknownLogged;
    private boolean networkStateUnknownLogged;
    // Held here because the framework keeps only a weak hold on a listener.
    private PhoneStateListener ringingNumberListener;

    CallControl(Context context, TelephonyManager telephonyManager) {
        this.telephonyManager = telephonyManager;
        this.telecomManager = ShellEnvironment.telecomManager(context);
        listenForRingingNumber();
    }

    // Only the listener is told who calls. Without it the Mac still learns that the phone rings.
    private void listenForRingingNumber() {
        try {
            ringingNumberListener = new PhoneStateListener(Runnable::run) {
                @Override
                public void onCallStateChanged(int state, String phoneNumber) {
                    ringingNumber = state == TelephonyManager.CALL_STATE_RINGING && phoneNumber != null ? phoneNumber : "";
                }
            };
            telephonyManager.listen(ringingNumberListener, PhoneStateListener.LISTEN_CALL_STATE);
        } catch (RuntimeException e) {
            log("Could not listen for the caller's number, calls will show without it: " + describe(e));
        }
    }

    /**
     * The call state of the phone network as the Mac needs it, or idle when Android will not say.
     * A call that an app carries itself, such as WhatsApp's, leaves it idle: Maxwell carries no
     * such call, and the app rings for it on its own.
     */
    int state() {
        try {
            switch (networkCallState()) {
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

    // The phone's overall call state counts apps' calls too, so each SIM is asked for its own.
    private int networkCallState() {
        try {
            int callState = TelephonyManager.CALL_STATE_IDLE;
            for (int slotIndex = 0; slotIndex < telephonyManager.getActiveModemCount(); slotIndex++) {
                int subscriptionID = SubscriptionManager.getSubscriptionId(slotIndex);
                if (subscriptionID == SubscriptionManager.INVALID_SUBSCRIPTION_ID) {
                    continue;
                }
                int subscriptionCallState = telephonyManager.createForSubscriptionId(subscriptionID).getCallStateForSubscription();
                if (subscriptionCallState == TelephonyManager.CALL_STATE_RINGING) {
                    return subscriptionCallState;
                }
                if (subscriptionCallState != TelephonyManager.CALL_STATE_IDLE) {
                    callState = subscriptionCallState;
                }
            }
            return callState;
        } catch (RuntimeException e) {
            if (!networkStateUnknownLogged) {
                networkStateUnknownLogged = true;
                log("Cannot ask each SIM for its call state (" + describe(e) + "): an app's call will count as a phone call.");
            }
            return telephonyManager.getCallState();
        }
    }

    /** Which SIM has the call, and over which kind of network its voice goes, for the log. */
    String describeCallNetwork() {
        StringBuilder networks = new StringBuilder();
        try {
            for (int slotIndex = 0; slotIndex < telephonyManager.getActiveModemCount(); slotIndex++) {
                int subscriptionID = SubscriptionManager.getSubscriptionId(slotIndex);
                if (subscriptionID == SubscriptionManager.INVALID_SUBSCRIPTION_ID) {
                    continue;
                }
                TelephonyManager subscription = telephonyManager.createForSubscriptionId(subscriptionID);
                if (subscription.getCallStateForSubscription() == TelephonyManager.CALL_STATE_IDLE) {
                    continue;
                }
                int networkType = subscription.getVoiceNetworkType();
                networks.append(networks.length() > 0 ? "; " : "").append("SIM ").append(slotIndex + 1).append(" (")
                        .append(subscription.getSimOperatorName()).append("), ")
                        .append(networkType == TelephonyManager.NETWORK_TYPE_IWLAN ? "Wi-Fi calling" : "mobile network type " + networkType);
            }
        } catch (RuntimeException e) {
            return "unknown (" + describe(e) + ")";
        }
        return networks.length() > 0 ? networks.toString() : "none";
    }

    /** The number of the call that rings now, or empty when there is none or Android withheld it. */
    String ringingNumber() {
        return ringingNumber;
    }

    /** Whether the active call is an emergency call, which the agent must leave on the phone. Unknown counts as yes. */
    boolean inEmergencyCall() {
        try {
            return (Boolean) invoke(telecomManager, "isInEmergencyCall", new Class<?>[0]);
        } catch (ReflectiveOperationException | RuntimeException e) {
            if (!emergencyUnknownLogged) {
                emergencyUnknownLogged = true;
                log("Cannot tell emergency calls apart (" + describe(e) + "): every call's audio stays on the phone.");
            }
            return true;
        }
    }

    /** Answers the call that rings. A request that arrives after the ringing stopped does nothing. */
    void answer() {
        if (state() != STATE_RINGING) {
            log("Asked to answer, but the phone is not ringing.");
            return;
        }
        try {
            telecomManager.acceptRingingCall();
            log("Asked telecom to answer the call.");
        } catch (RuntimeException e) {
            log("Telecom refused to answer (" + describe(e) + "), pressing the call key.");
            pressKey(KEYCODE_CALL);
        }
    }

    /**
     * Sends a key of the keypad into the active call, for an automated line that says "press 1".
     * Only an in-call service may do that, so the companion app does it. Which key is never
     * logged: keys spell PINs and account numbers.
     */
    void pressKeypadKey(char key) {
        if (KEYPAD_KEYS.indexOf(key) < 0 || state() != STATE_ACTIVE) {
            log("Asked to press a keypad key, but it is no such key or no call is active.");
            return;
        }
        try {
            log(Companion.sendKey(key) ? "The companion app sent a keypad key into the call."
                    : "The companion app sent no key: it has no active call, or telecom did not bind it.");
        } catch (IOException e) {
            log("Could not reach the companion app (" + describe(e) + "): sent no key.");
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    /**
     * Stops the phone's ring and vibration for the call that rings now, which goes on ringing in
     * silence. The Mac asks for it while it rings itself with its owner at hand. Nothing else on
     * the phone changes: the next call rings as usual.
     */
    void silenceRinger() {
        if (state() != STATE_RINGING) {
            log("Asked to silence the ringer, but the phone is not ringing.");
            return;
        }
        try {
            telecomManager.silenceRinger();
            log("Asked telecom to silence the ringer.");
        } catch (RuntimeException e) {
            log("Telecom refused to silence the ringer: " + describe(e));
        }
    }

    /** Ends the active call, or declines the one that rings. */
    void end() {
        if (state() == STATE_IDLE) {
            log("Asked to end a call, but the phone has none.");
            return;
        }
        try {
            if (telecomManager.endCall()) {
                log("Ended the call.");
                return;
            }
            log("Telecom ended no call, pressing the end key.");
        } catch (RuntimeException e) {
            log("Telecom refused to end the call (" + describe(e) + "), pressing the end key.");
        }
        pressKey(KEYCODE_ENDCALL);
    }

    /** Calls a number the owner confirmed on the Mac. Does nothing during a call, or for text that is no number. */
    void dial(String number) {
        String dialableNumber = number.replaceAll("[\\s().-]", "");
        if (!DIALABLE_NUMBER.matcher(dialableNumber).matches()) {
            log("Asked to dial something that is not a phone number.");
            return;
        }
        if (state() != STATE_IDLE) {
            log("Asked to dial, but the phone already has a call.");
            return;
        }
        try {
            telecomManager.placeCall(Uri.fromParts("tel", dialableNumber, null), new Bundle());
            log("Asked telecom to place a call.");
        } catch (RuntimeException e) {
            log("Telecom refused to place the call: " + describe(e));
        }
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
