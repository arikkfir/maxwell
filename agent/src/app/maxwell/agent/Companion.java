package app.maxwell.agent;

import static app.maxwell.agent.ShellEnvironment.describe;
import static app.maxwell.agent.ShellEnvironment.log;

import android.net.LocalSocket;
import android.net.LocalSocketAddress;

import java.io.BufferedReader;
import java.io.File;
import java.io.IOException;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/**
 * Companion is the agent's side of the small app that Maxwell installs on the phone. Only an
 * app with an in-call service may act on a call itself, such as sending a keypad key to the
 * line. The agent installs the app that the Mac pushed, gives it what telecom asks of such an
 * app, and passes it requests over a local socket during a call.
 */
final class Companion {
    private static final String PACKAGE_NAME = "app.maxwell.companion";
    private static final String PUSHED_APK_PATH = "/data/local/tmp/maxwell-companion.apk";
    private static final String SOCKET_NAME = "maxwell-companion";
    private static final String PATH_MARK = "package:";
    private static final int ANSWER_TIMEOUT_MILLIS = 2000;
    private static final int ANSWER_SENT = 1;

    private Companion() {
    }

    /** Installs the app the Mac pushed, unless the phone already has that very one, and lets telecom bind it. */
    static void install() {
        try {
            File pushedApk = new File(PUSHED_APK_PATH);
            if (!pushedApk.isFile()) {
                log("The Mac pushed no companion app: the keypad will not work.");
                return;
            }
            String installedApkPath = null;
            for (String line : run("pm", "path", PACKAGE_NAME)) {
                if (line.startsWith(PATH_MARK)) {
                    installedApkPath = line.substring(PATH_MARK.length());
                }
            }
            boolean upToDate = installedApkPath != null && Arrays.equals(
                    Files.readAllBytes(pushedApk.toPath()), Files.readAllBytes(new File(installedApkPath).toPath()));
            if (!upToDate) {
                log("Installing the companion app: " + String.join(" ", run("pm", "install", "-r", PUSHED_APK_PATH)));
            }
            // Telecom binds an in-call service of an app that may manage ongoing calls, or that is a call companion.
            log("Companion app " + (upToDate ? "is up to date" : "installed") + ". Manage ongoing calls: "
                    + String.join(" ", run("appops", "set", PACKAGE_NAME, "MANAGE_ONGOING_CALLS", "allow"))
                    + " Call companion: "
                    + String.join(" ", run("telecom", "add-or-remove-call-companion-app", PACKAGE_NAME, "1")));
        } catch (IOException | RuntimeException e) {
            log("Could not set up the companion app, so the keypad will not work: " + describe(e));
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    /** Asks the app to send a keypad key into the active call. False when the app has no active call. */
    static boolean sendKey(char key) throws IOException {
        try (LocalSocket socket = new LocalSocket()) {
            socket.connect(new LocalSocketAddress(SOCKET_NAME));
            socket.setSoTimeout(ANSWER_TIMEOUT_MILLIS);
            socket.getOutputStream().write(key);
            return socket.getInputStream().read() == ANSWER_SENT;
        }
    }

    // The command's output, with its exit code as a last line when it failed.
    private static List<String> run(String... command) throws IOException, InterruptedException {
        Process process = new ProcessBuilder(command).redirectErrorStream(true).start();
        List<String> lines = new ArrayList<>();
        try (BufferedReader output = new BufferedReader(new InputStreamReader(process.getInputStream(), StandardCharsets.UTF_8))) {
            for (String line = output.readLine(); line != null; line = output.readLine()) {
                lines.add(line.trim());
            }
        }
        int exitCode = process.waitFor();
        if (exitCode != 0) {
            lines.add("(exit code " + exitCode + ")");
        }
        return lines;
    }
}
