package app.maxwell.agent;

import static app.maxwell.agent.ShellEnvironment.describe;
import static app.maxwell.agent.ShellEnvironment.invoke;
import static app.maxwell.agent.ShellEnvironment.log;

import android.content.Context;
import android.net.Uri;
import android.os.Bundle;
import android.telecom.TelecomManager;
import android.telephony.PhoneStateListener;
import android.telephony.TelephonyManager;

import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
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
    private static final String KEYCODE_WAKEUP = "224";
    // In the order of Android's key codes, which count on from that of 0.
    private static final String KEYPAD_KEYS = "0123456789*#";
    private static final int KEYCODE_0 = 7;
    private static final String FOCUS_MARK = "mCurrentFocus=";
    private static final int CALL_SCREEN_TRY_COUNT = 15;
    private static final int CALL_SCREEN_POLL_MILLIS = 100;
    // What a dialler accepts: digits, the keypad's symbols, and the pause and wait marks.
    private static final Pattern DIALABLE_NUMBER = Pattern.compile("\\+?[0-9*#,;]{1,40}");

    private final TelephonyManager telephonyManager;
    private final TelecomManager telecomManager;
    private volatile String ringingNumber = "";
    private boolean emergencyUnknownLogged;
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
            pressKey("the call key", KEYCODE_CALL);
        }
    }

    /**
     * Presses a key of the keypad during a call, for an automated line that says "press 1". Only
     * the phone's own call screen may send a key into a call, so this opens that screen's keypad
     * and types the key there. Which key is never logged: keys spell PINs and account numbers.
     */
    void pressKeypadKey(char key) {
        int keyIndex = KEYPAD_KEYS.indexOf(key);
        if (keyIndex < 0 || state() != STATE_ACTIVE) {
            log("Asked to press a keypad key, but it is no such key or no call is active.");
            return;
        }
        // A sleeping display shows the call screen only once it is awake.
        pressKey("the wake key", KEYCODE_WAKEUP);
        String windowInFront;
        try {
            telecomManager.showInCallScreen(true);
            windowInFront = waitForCallScreenInFront(telecomManager.getDefaultDialerPackage());
        } catch (RuntimeException | IOException e) {
            log("Could not show the call screen (" + describe(e) + "): pressed no key.");
            return;
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return;
        }
        if (windowInFront != null) {
            // Typed anyway, the key would land in that window.
            log("The call screen did not come to the front, " + windowInFront + " is there: pressed no key.");
            return;
        }
        pressKey("a keypad key", String.valueOf(KEYCODE_0 + keyIndex));
        log("Pressed a keypad key on the call screen.");
    }

    // Telecom only starts the call screen, so the key waits until a window of the phone app has the
    // focus. Answers null once it has, or what has the focus instead when the wait ran out.
    private static String waitForCallScreenInFront(String phoneAppPackage) throws IOException, InterruptedException {
        String windowInFront = "no window";
        for (int tryCount = 0; tryCount < CALL_SCREEN_TRY_COUNT; tryCount++) {
            Process dump = new ProcessBuilder("dumpsys", "window", "displays").redirectErrorStream(true).start();
            try (BufferedReader lines = new BufferedReader(new InputStreamReader(dump.getInputStream(), StandardCharsets.UTF_8))) {
                for (String line = lines.readLine(); line != null; line = lines.readLine()) {
                    int focusIndex = line.indexOf(FOCUS_MARK);
                    if (focusIndex >= 0) {
                        windowInFront = line.substring(focusIndex + FOCUS_MARK.length());
                    }
                }
            }
            dump.waitFor();
            if (phoneAppPackage != null && windowInFront.contains(" " + phoneAppPackage + "/")) {
                return null;
            }
            Thread.sleep(CALL_SCREEN_POLL_MILLIS);
        }
        return windowInFront;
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
        pressKey("the end key", KEYCODE_ENDCALL);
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

    private static void pressKey(String keyName, String... keyCodes) {
        List<String> command = new ArrayList<>(List.of("input", "keyevent"));
        command.addAll(List.of(keyCodes));
        try {
            int exitCode = new ProcessBuilder(command).inheritIO().start().waitFor();
            if (exitCode != 0) {
                log("Pressing " + keyName + " failed with exit code " + exitCode + ".");
            }
        } catch (IOException e) {
            log("Could not press " + keyName + ": " + describe(e));
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }
}
