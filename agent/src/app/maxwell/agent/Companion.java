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
    private static final String UID_MARK = "uid:";
    private static final int UID_UNKNOWN = -1;

    // The user that the installed app runs as, once the agent has set the app up.
    private static volatile int appUid = UID_UNKNOWN;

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
            // pm path fails for a package the phone does not have, so it is asked only for one it lists.
            if (installedAppUid() != UID_UNKNOWN) {
                for (String line : run("pm", "path", PACKAGE_NAME)) {
                    if (line.startsWith(PATH_MARK)) {
                        installedApkPath = line.substring(PATH_MARK.length());
                    }
                }
            }
            boolean upToDate = installedApkPath != null && Arrays.equals(
                    Files.readAllBytes(pushedApk.toPath()), Files.readAllBytes(new File(installedApkPath).toPath()));
            if (!upToDate) {
                log("Installing the companion app: " + String.join(" ", run("pm", "install", "-r", PUSHED_APK_PATH)));
            }
            appUid = installedAppUid();
            log("The companion app " + (upToDate ? "is up to date." : "is installed."));
            // Telecom binds an in-call service of an app that may manage ongoing calls, or that is a
            // call companion. Either is enough, so one that fails does not stop the other.
            allow("manage ongoing calls", "appops", "set", PACKAGE_NAME, "MANAGE_ONGOING_CALLS", "allow");
            allow("be a call companion", "telecom", "add-or-remove-call-companion-app", PACKAGE_NAME, "1");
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
            // Any app may listen on the name, and a key must reach none but ours.
            int listenerUid = socket.getPeerCredentials().getUid();
            if (appUid == UID_UNKNOWN || listenerUid != appUid) {
                throw new IOException("the listener is not the companion app");
            }
            socket.setSoTimeout(ANSWER_TIMEOUT_MILLIS);
            socket.getOutputStream().write(key);
            return socket.getInputStream().read() == ANSWER_SENT;
        }
    }

    private static void allow(String permissionName, String... command) throws InterruptedException {
        try {
            log("The companion app may " + permissionName + ". " + String.join(" ", run(command)));
        } catch (IOException e) {
            log("Could not let the companion app " + permissionName + ": " + describe(e));
        }
    }

    // The user the phone runs the app as, or unknown when the phone does not have the app.
    private static int installedAppUid() throws IOException, InterruptedException {
        for (String line : run("pm", "list", "packages", "-U", PACKAGE_NAME)) {
            int uidIndex = line.indexOf(UID_MARK);
            // The list holds every package whose name contains ours.
            if (line.startsWith(PATH_MARK + PACKAGE_NAME + " ") && uidIndex >= 0) {
                return Integer.parseInt(line.substring(uidIndex + UID_MARK.length()).split(",")[0].trim());
            }
        }
        return UID_UNKNOWN;
    }

    // The command's output. A command that fails ends the setup, with its output as the reason.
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
            throw new IOException(command[0] + " " + command[1] + " ended with exit code " + exitCode + ": " + String.join(" ", lines));
        }
        return lines;
    }
}
