package app.maxwell.agent;

import static app.maxwell.agent.ShellEnvironment.describe;

import android.content.Context;
import android.hardware.display.DisplayManager;
import android.view.Display;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.TimeUnit;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * PhoneReport says what the phone is like during a call, for the log: its Wi-Fi's signal, speed
 * and losses, and whether its screen is on, since both decide how well a call's sound travels to
 * the Mac. The agent logs one every few seconds of a call.
 */
final class PhoneReport {
    private static final int ANSWER_TIMEOUT_SECONDS = 2;
    // What is worth reading of the command's answer. The network's name and addresses are left out.
    private static final Pattern WIFI_FIELD = Pattern.compile(
            "(RSSI|Tx Link speed|Rx Link speed|Frequency|successfulTxPackets|retriedTxPackets|lostTxPackets|successfulRxPackets): *(-?[0-9.]+ ?[A-Za-z]*)");

    private PhoneReport() {
    }

    /** Whether the screen is lit. A phone that lies face down in a call darkens it and stays awake. */
    static String screen(Context context) {
        Display display = context.getSystemService(DisplayManager.class).getDisplay(Display.DEFAULT_DISPLAY);
        if (display == null) {
            return "screen unknown";
        }
        return display.getState() == Display.STATE_ON ? "screen lit" : "screen dark (state " + display.getState() + ")";
    }

    static String wifi() throws InterruptedException {
        try {
            Process process = new ProcessBuilder("cmd", "wifi", "status").redirectErrorStream(true).start();
            // The answer is a few lines, which fit in the pipe while nobody reads it.
            if (!process.waitFor(ANSWER_TIMEOUT_SECONDS, TimeUnit.SECONDS)) {
                process.destroyForcibly();
                return "unknown (no answer)";
            }
            String answer = new String(process.getInputStream().readAllBytes(), StandardCharsets.UTF_8);
            StringBuilder fields = new StringBuilder();
            Matcher matcher = WIFI_FIELD.matcher(answer);
            while (matcher.find()) {
                fields.append(fields.length() > 0 ? ", " : "").append(matcher.group(1)).append(' ').append(matcher.group(2).trim());
            }
            return fields.length() > 0 ? fields.toString() : "not connected";
        } catch (IOException e) {
            return "unknown (" + describe(e) + ")";
        }
    }
}
