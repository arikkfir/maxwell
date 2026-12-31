package app.maxwell.agent;

import static app.maxwell.agent.ShellEnvironment.describe;
import static app.maxwell.agent.ShellEnvironment.log;

import android.content.Context;
import android.media.AudioManager;
import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.net.wifi.WifiManager;
import android.os.Build;
import android.os.PowerManager;
import android.os.Process;
import android.os.SystemClock;
import android.telephony.TelephonyManager;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Agent is Maxwell's program on the Pixel. It runs as the shell user under app_process,
 * started by the Mac over adb, and serves one Mac at a time on a local socket that adb
 * forwards, once it presents the token this run was started with. While a cellular call is active it carries the call's audio both ways and
 * keeps the phone itself quiet.
 */
public final class Agent {
    private static final String SOCKET_NAME = "maxwell-agent";
    private static final int IDLE_POLL_MILLIS = 250;
    private static final int ALIVE_INTERVAL_MILLIS = 2000;
    private static final int TOKEN_TIMEOUT_MILLIS = 5000;
    // The Mac sends something every two seconds; a longer silence than this means it is gone.
    private static final int SILENCE_TIMEOUT_MILLIS = 10000;
    private static final int OPEN_ATTEMPT_COUNT = 8;
    private static final int OPEN_RETRY_MILLIS = 300;
    // The Mac's frames wait here for the downlink's clock. Over Wi-Fi they arrive in bursts, so a
    // burst this long is kept; more is delay, and the oldest goes.
    private static final int UPLINK_QUEUED_FRAME_COUNT = 6;
    // After the queue ran dry it fills to this before it is played again, the cushion for the next gap.
    private static final int UPLINK_REFILL_FRAME_COUNT = 2;
    private static final int AUDIO_REPORT_FRAME_COUNT = 250;
    // More of the far end's voice than this, waiting in the recorder, is delay worth a skipped frame.
    private static final int DOWNLINK_BACKLOG_LIMIT_MILLIS = 60;
    private static final int DOWNLINK_SKIP_INTERVAL_FRAME_COUNT = 5;
    private static final int CALL_STATE_CHECK_FRAME_COUNT = 10;
    private static final int UNBRIDGED_CALL_LOG_POLL_COUNT = 8;
    // After the phone's call state changed, or the Mac asked something of a call, the calls are
    // asked for this often, for this long: a call takes a moment to change.
    private static final int UNSETTLED_CALLS_QUERY_MILLIS = 500;
    private static final int UNSETTLED_CALLS_MILLIS = 4000;
    // Two calls can change without the phone's call state changing, so they are asked for this often.
    private static final int SEVERAL_CALLS_QUERY_MILLIS = 2000;
    private static final int PHONE_REPORT_INTERVAL_MILLIS = 5000;
    private static final int CLIPBOARD_POLL_MILLIS = 500;

    private final Context context;
    private final AudioManager audioManager;
    private final TelephonyManager telephonyManager;
    private final PowerManager powerManager;
    private final CallControl callControl;
    private final Clipboard clipboard;
    private int reportedCallState;
    private String reportedRingingNumber;
    private int unbridgedCallPollCount;
    private final AtomicReference<CallAudio> activeCallAudio = new AtomicReference<>();
    private final byte[] token;
    private final ExecutorService companionRequests = Executors.newSingleThreadExecutor(runnable -> {
        Thread thread = new Thread(runnable, "companion requests");
        // Must not keep an agent alive that is ending.
        thread.setDaemon(true);
        return thread;
    });

    private Agent(Context context, String token) {
        this.context = context;
        this.token = token.getBytes(StandardCharsets.UTF_8);
        this.audioManager = ShellEnvironment.audioManager(context);
        this.telephonyManager = ShellEnvironment.telephonyManager(context);
        this.powerManager = context.getSystemService(PowerManager.class);
        this.callControl = new CallControl(context, telephonyManager);
        this.clipboard = new Clipboard(context);
    }

    public static void main(String[] args) {
        int exitCode = 0;
        try {
            log("Maxwell agent on " + Build.MODEL + ", Android " + Build.VERSION.RELEASE + " (API "
                    + Build.VERSION.SDK_INT + "), uid " + Process.myUid());
            if (args.length != 1 || args[0].isEmpty()) {
                throw new IllegalArgumentException("usage: Agent <token>");
            }
            new Agent(ShellEnvironment.context(), args[0]).run();
        } catch (Throwable t) {
            log("The agent stopped on an error: " + describe(t));
            t.printStackTrace(System.out);
            exitCode = 1;
        }
        System.out.flush();
        System.exit(exitCode);
    }

    // Set by the Mac during a call that its owner wants on the phone's own earpiece and microphone.
    private volatile boolean callOnPhone;
    // Set when the Mac asks for the call, so that a wait for the call's end gives way to taking it over.
    private volatile boolean macAskedForCall;
    // Whether the call in progress was seen as a cellular call. The audio mode says so only until
    // the agent gives a call back to the phone, which may leave the mode at normal, so this
    // outlives a connection and is forgotten only when the call ends.
    private boolean cellularCallSeen;
    // Set when the Mac asked something of a call, so that the calls are soon asked for again.
    private volatile boolean callRequested;
    // Whether the Mac's owner has copies cross. Off until the Mac says so on each connection.
    private volatile boolean clipboardShared;
    private final Notifications notifications = new Notifications();
    // One thread for the Mac's requests of notifications: a reply takes a moment, and requests keep their order.
    private final ExecutorService notificationRequests = Executors.newSingleThreadExecutor(runnable -> {
        Thread thread = new Thread(runnable, "notification requests");
        thread.setDaemon(true);
        return thread;
    });
    // One thread for the Mac's copies: setting a picture takes a moment, the voice must not wait for it, and copies keep their order.
    private final ExecutorService clipboardRequests = Executors.newSingleThreadExecutor(runnable -> {
        Thread thread = new Thread(runnable, "clipboard requests");
        thread.setDaemon(true);
        return thread;
    });

    private void run() throws IOException {
        // A killed agent must not leave the phone silent in the middle of a call.
        Runtime.getRuntime().addShutdownHook(new Thread(this::closeActiveCallAudio));
        clearStaleMicrophoneMute();
        // On a thread of its own: installing takes seconds, and the Mac waits for the agent to listen.
        new Thread(Companion::install, "companion").start();
        try (LocalServerSocket server = new LocalServerSocket(SOCKET_NAME)) {
            log("Listening on localabstract:" + SOCKET_NAME + ".");
            while (true) {
                try (LocalSocket socket = server.accept()) {
                    log("The Mac connected.");
                    serve(socket);
                } catch (IOException e) {
                    log("The Mac's connection ended: " + describe(e));
                }
                closeActiveCallAudio();
                log("The Mac disconnected.");
            }
        }
    }

    private void serve(LocalSocket socket) throws IOException {
        DataOutputStream output = new DataOutputStream(new BufferedOutputStream(socket.getOutputStream()));
        DataInputStream input = new DataInputStream(new BufferedInputStream(socket.getInputStream()));
        Wire.Message first = new Wire.Message();
        // Only the token has a deadline: a connection that never sends it must not hold the one seat.
        socket.setSoTimeout(TOKEN_TIMEOUT_MILLIS);
        if (!Wire.read(input, first) || first.type != Wire.TYPE_TOKEN || !MessageDigest.isEqual(first.body, token)) {
            log("Refused a connection that did not present this run's token.");
            return;
        }
        socket.setSoTimeout(SILENCE_TIMEOUT_MILLIS);
        // A place asked for over an earlier connection must not keep this one's call off the Mac.
        callOnPhone = false;
        macAskedForCall = false;
        clipboardShared = false;
        ArrayBlockingQueue<byte[]> uplinkFrames = new ArrayBlockingQueue<>(UPLINK_QUEUED_FRAME_COUNT);
        Thread reader = new Thread(() -> readUplink(socket, input, output, uplinkFrames), "uplink-reader");
        reader.start();
        Wire.writeHello(output, CallAudio.SAMPLE_RATE);
        new Thread(() -> sendAlive(output, reader), "alive").start();
        new Thread(() -> reportCalls(output, reader), "calls").start();
        new Thread(() -> shareClipboard(output, reader), "clipboard").start();
        new Thread(() -> notifications.share(output, reader), "notifications").start();
        reportedCallState = -1;
        try {
            while (reader.isAlive()) {
                reportCallState(output);
                if (!callActive()) {
                    // A place asked for while no cellular call runs must not keep the next call off the Mac.
                    callOnPhone = false;
                    macAskedForCall = false;
                    cellularCallSeen = false;
                }
                int audioMode = audioManager.getMode();
                if (audioMode == AudioManager.MODE_IN_COMMUNICATION) {
                    // An app's internet call, which may have followed a cellular call unseen while the Mac was away.
                    cellularCallSeen = false;
                }
                // A new agent may find the audio mode at normal in a call that an earlier one handed back.
                // The Mac's own request for the call then stands in for the mode, which an app's call never leaves at normal.
                cellularCallSeen = cellularCallSeen || (callActive() && (audioMode == AudioManager.MODE_IN_CALL
                        || (audioMode == AudioManager.MODE_NORMAL && macAskedForCall)));
                if (cellularCallSeen && !callControl.inEmergencyCall()) {
                    if (!callOnPhone) {
                        bridgeCall(output, uplinkFrames, reader);
                    }
                    waitForCallEnd(output, reader);
                }
                if (!cellularCallSeen) {
                    logUnbridgedCall(audioMode);
                }
                Thread.sleep(IDLE_POLL_MILLIS);
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    private void readUplink(LocalSocket socket, DataInputStream input, DataOutputStream output, ArrayBlockingQueue<byte[]> uplinkFrames) {
        Wire.Message message = new Wire.Message();
        ByteArrayOutputStream clipBytes = new ByteArrayOutputStream();
        boolean clipTooLarge = false;
        try {
            while (Wire.read(input, message)) {
                if (message.type == Wire.TYPE_ANSWER) {
                    callControl.answer();
                } else if (message.type == Wire.TYPE_END_CALL) {
                    callControl.end();
                } else if (message.type == Wire.TYPE_DIAL) {
                    callControl.dial(new String(message.body, StandardCharsets.UTF_8));
                } else if (message.type == Wire.TYPE_MOVE_CALL && message.body.length == 1) {
                    callOnPhone = message.body[0] == Wire.CALL_PLACE_PHONE;
                    macAskedForCall = !callOnPhone;
                    log(callOnPhone ? "Asked to move the call to the phone." : "Asked to move the call to the Mac.");
                } else if (message.type == Wire.TYPE_SILENCE_RINGER) {
                    callControl.silenceRinger();
                } else if (message.type == Wire.TYPE_PRESS_KEY && message.body.length == 1) {
                    char key = (char) message.body[0];
                    // One thread for all keys: a key sounds for a moment, the voice must not wait for it, and keys keep their order.
                    companionRequests.execute(() -> callControl.pressKeypadKey(key));
                } else if (message.type == Wire.TYPE_CALL_REQUEST && message.body.length == 1
                        && message.body[0] >= 1 && message.body[0] <= Companion.REQUESTS.length) {
                    String request = Companion.REQUESTS[message.body[0] - 1];
                    companionRequests.execute(() -> requestOfCalls(request));
                } else if (message.type == Wire.TYPE_LIST_CONTACTS) {
                    // On a thread of its own: reading them takes a moment, and an answer must not wait for it.
                    new Thread(() -> sendContacts(output), "contacts").start();
                } else if (message.type == Wire.TYPE_LIST_CALLS) {
                    new Thread(() -> sendRecentCalls(output), "recent calls").start();
                } else if (message.type == Wire.TYPE_NOTIFICATION_REQUEST) {
                    String request = new String(message.body, StandardCharsets.UTF_8);
                    notificationRequests.execute(() -> requestOfNotification(request));
                } else if (message.type == Wire.TYPE_SHARE_CLIPBOARD && message.body.length == 1) {
                    boolean shared = message.body[0] != 0;
                    if (shared && !clipboardShared) {
                        clipboard.skipCurrentClip();
                    }
                    clipboardShared = shared;
                    log(shared ? "Copies cross between the phone and the Mac." : "Copies stay on the device they are made on.");
                } else if (message.type == Wire.TYPE_CLIP_CHUNK && message.body.length >= Wire.CLIP_CHUNK_HEADER_BYTE_COUNT) {
                    clipBytes.write(message.body, Wire.CLIP_CHUNK_HEADER_BYTE_COUNT, message.body.length - Wire.CLIP_CHUNK_HEADER_BYTE_COUNT);
                    if (clipBytes.size() > Clipboard.BYTE_COUNT_LIMIT) {
                        clipTooLarge = true;
                        clipBytes.reset();
                    }
                    if ((message.body[0] & Wire.CLIP_FLAG_LAST) != 0) {
                        if (clipboardShared && !clipTooLarge) {
                            Clipboard.Clip clip = new Clipboard.Clip(message.body[1],
                                    (message.body[0] & Wire.CLIP_FLAG_CONCEALED) != 0, clipBytes.toByteArray());
                            clipboardRequests.execute(() -> clipboard.set(clip));
                        }
                        clipBytes.reset();
                        clipTooLarge = false;
                    }
                }
                if (message.type != Wire.TYPE_UPLINK_FRAME || message.body.length != CallAudio.FRAME_BYTES) {
                    continue;
                }
                queueUplinkFrame(uplinkFrames, message.body);
            }
        } catch (IOException e) {
            log("Reading from the Mac ended: " + describe(e));
        }
        // A connection over Wi-Fi can die without closing. Shutting the socket frees a thread that
        // waits to write to a Mac that is gone. That thread alone closes the call's audio, within a
        // frame of this one ending, because closing it from here could cut into its read or write.
        try {
            socket.shutdownInput();
            socket.shutdownOutput();
        } catch (IOException e) {
            log("Shutting the Mac's connection: " + describe(e));
        }
    }

    // A full queue loses its oldest frame. Frames come from adb and from the direct path, each on its own thread.
    private static void queueUplinkFrame(ArrayBlockingQueue<byte[]> uplinkFrames, byte[] frame) {
        while (!uplinkFrames.offer(frame)) {
            uplinkFrames.poll();
        }
    }

    // Tells the Mac every two seconds that the connection still carries data. A connection over
    // Wi-Fi can die without closing, and silence is the only way the Mac can tell.
    private void sendAlive(DataOutputStream output, Thread reader) {
        try {
            while (reader.isAlive()) {
                Wire.write(output, Wire.TYPE_ALIVE, new byte[0], 0);
                Thread.sleep(ALIVE_INTERVAL_MILLIS);
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (IOException e) {
            log("Telling the Mac the agent is alive ended: " + describe(e));
        }
    }

    // An open wakes the screen first: the app opens behind the lock otherwise. When the companion could not open the
    // notification's own screen, the app's first one opens, which the shell user may start from the background.
    private void requestOfNotification(String request) {
        try {
            org.json.JSONObject parsed = new org.json.JSONObject(request);
            boolean open = "open".equals(parsed.optString("act"));
            if (open) {
                runQuietly("input", "keyevent", "KEYCODE_WAKEUP");
            }
            boolean done = notifications.act(request);
            log("The Mac asked to " + parsed.optString("act") + " a notification of " + parsed.optString("package")
                    + (done ? "." : ", which the companion could not do."));
            if (open && !done && !parsed.optString("package").isEmpty()) {
                runQuietly("monkey", "-p", parsed.getString("package"), "-c", "android.intent.category.LAUNCHER", "1");
            }
        } catch (org.json.JSONException e) {
            log("The Mac sent a request of a notification that is not JSON: " + describe(e));
        }
    }

    private static void runQuietly(String... command) {
        try {
            java.lang.Process process = new ProcessBuilder(command).redirectErrorStream(true).start();
            process.getInputStream().readAllBytes();
            process.waitFor();
        } catch (IOException e) {
            log("Could not run " + command[0] + ": " + describe(e));
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    // Sends the Mac each copy made on the phone, soon after it is made. Android tells an app of a
    // copy only on a thread that runs a message loop, which the agent has none of, so it looks twice a second.
    private void shareClipboard(DataOutputStream output, Thread reader) {
        try {
            while (reader.isAlive()) {
                Clipboard.Clip clip = clipboardShared ? clipboard.changedClip() : null;
                if (clip != null) {
                    Wire.writeClip(output, clip.kind, clip.concealed, clip.bytes);
                    // What was copied is never logged, only its kind and size.
                    log("Sent the Mac a copy: " + (clip.kind == Clipboard.KIND_PICTURE ? "a picture" : "text") + " of "
                            + clip.bytes.length + " bytes.");
                }
                Thread.sleep(CLIPBOARD_POLL_MILLIS);
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (IOException e) {
            log("Sending the Mac the phone's copies ended: " + describe(e));
        }
    }

    private void requestOfCalls(String request) {
        try {
            Companion.calls(request);
            log("Asked the companion app to " + request + " a call.");
        } catch (IOException e) {
            log("Could not reach the companion app (" + describe(e) + "): did not " + request + " a call.");
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
        callRequested = true;
    }

    // Tells the Mac which calls the phone has, each time they change, as the companion app
    // describes them. Asking takes a new process, so it is done on this thread, never on the one
    // that carries a call's audio, and only when the calls may have changed.
    private void reportCalls(DataOutputStream output, Thread reader) {
        String reportedCalls = "";
        String calls = "";
        int callState = -1;
        long unsettledEndMillis = 0;
        long queryDueMillis = 0;
        long phoneReportDueMillis = 0;
        try {
            while (reader.isAlive()) {
                long nowMillis = SystemClock.elapsedRealtime();
                int newCallState = callControl.state();
                if (newCallState != callState || callRequested) {
                    callState = newCallState;
                    callRequested = false;
                    unsettledEndMillis = nowMillis + UNSETTLED_CALLS_MILLIS;
                    queryDueMillis = nowMillis;
                }
                boolean unsettled = nowMillis < unsettledEndMillis;
                if (callState == CallControl.STATE_IDLE) {
                    calls = "";
                } else if (nowMillis >= queryDueMillis && (unsettled || calls.contains(";"))) {
                    calls = phoneCalls();
                    queryDueMillis = nowMillis + (unsettled ? UNSETTLED_CALLS_QUERY_MILLIS : SEVERAL_CALLS_QUERY_MILLIS);
                }
                if (!calls.equals(reportedCalls)) {
                    reportedCalls = calls;
                    byte[] body = calls.getBytes(StandardCharsets.UTF_8);
                    Wire.write(output, Wire.TYPE_CALLS, body, body.length);
                }
                // Also for a call that stays on the phone, to compare.
                if (callState != CallControl.STATE_IDLE && nowMillis >= phoneReportDueMillis) {
                    phoneReportDueMillis = nowMillis + PHONE_REPORT_INTERVAL_MILLIS;
                    log("The phone during the call: " + callControl.describeCallNetwork() + "; screen "
                            + (powerManager.isInteractive() ? "on" : "off") + "; Wi-Fi " + PhoneReport.wifi() + ".");
                }
                Thread.sleep(IDLE_POLL_MILLIS);
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (IOException e) {
            log("Telling the Mac the phone's calls ended: " + describe(e));
        }
    }

    // The phone's calls as the companion app describes them, or none when it cannot be asked: the
    // Mac then shows a second call without its buttons.
    private static String phoneCalls() throws InterruptedException {
        try {
            return Companion.calls("");
        } catch (IOException e) {
            log("Could not ask the companion app for the phone's calls: " + describe(e));
            return "";
        }
    }

    // An app's internet call is active to telecom, but only a cellular call's audio can be taken over.
    // Said once for each such call, and only once it has lasted: a cellular call's audio mode lags its start.
    private void logUnbridgedCall(int audioMode) {
        boolean unbridgedCall = callControl.state() == CallControl.STATE_ACTIVE && audioMode != AudioManager.MODE_IN_CALL;
        unbridgedCallPollCount = unbridgedCall ? unbridgedCallPollCount + 1 : 0;
        if (unbridgedCallPollCount == UNBRIDGED_CALL_LOG_POLL_COUNT) {
            log("A call is active that is not a cellular call (audio mode " + audioMode + "): its audio stays on the phone.");
        }
    }

    private void sendRecentCalls(DataOutputStream output) {
        try {
            RecentCalls.send(output);
        } catch (IOException e) {
            log("Sending the recent calls to the Mac ended: " + describe(e));
        }
    }

    private void sendContacts(DataOutputStream output) {
        try {
            Contacts.send(output);
        } catch (IOException e) {
            log("Sending the contacts to the Mac ended: " + describe(e));
        }
    }

    private void bridgeCall(DataOutputStream output, ArrayBlockingQueue<byte[]> uplinkFrames, Thread reader)
            throws IOException, InterruptedException {
        CallAudio callAudio = startCallAudio();
        if (callAudio == null) {
            return;
        }
        byte[] downlinkFrame = new byte[CallAudio.FRAME_BYTES];
        byte[] silence = new byte[CallAudio.FRAME_BYTES];
        WifiManager.WifiLock wifiLock = CallWifiLock.acquire(context);
        DirectAudio directAudio = DirectAudio.open(frame -> queueUplinkFrame(uplinkFrames, frame));
        try {
            Wire.write(output, Wire.TYPE_CALL_STARTED, silence, 0);
            if (directAudio != null) {
                byte[] offer = directAudio.offer();
                Wire.write(output, Wire.TYPE_DIRECT_AUDIO, offer, offer.length);
            }
            uplinkFrames.clear();
            callAudio.discardQueuedDownlink();
            int silentFrameCount = 0;
            boolean uplinkRefilling = true;
            int refusedFrameCount = 0;
            int queuedFrameCountSum = 0;
            int skippedFrameCount = 0;
            long backlogMillisSum = 0;
            int peakDownlinkLevel = 0;
            for (long frameCount = 0; reader.isAlive(); frameCount++) {
                if (frameCount % CALL_STATE_CHECK_FRAME_COUNT == 0) {
                    reportCallState(output);
                    if (!callActive()) {
                        log("The call ended.");
                        break;
                    }
                    callAudio.keepRedirected();
                }
                if (callOnPhone) {
                    log("The call moves to the phone.");
                    break;
                }
                int readByteCount = callAudio.readDownlink(downlinkFrame);
                if (readByteCount < 0) {
                    log("Reading the call's audio failed with code " + readByteCount + ".");
                    break;
                }
                int backlogMillis = callAudio.downlinkBacklogMillis();
                backlogMillisSum += Math.max(backlogMillis, 0);
                // Reading keeps pace with the modem and never catches up by itself, so a frame is
                // skipped now and then for as long as the recorder is behind.
                if (backlogMillis > DOWNLINK_BACKLOG_LIMIT_MILLIS && frameCount % DOWNLINK_SKIP_INTERVAL_FRAME_COUNT == 0
                        && callAudio.readWaitingDownlink(downlinkFrame)) {
                    skippedFrameCount++;
                }
                for (int byteIndex = 0; byteIndex + 1 < readByteCount; byteIndex += 2) {
                    peakDownlinkLevel = Math.max(peakDownlinkLevel,
                            Math.abs((downlinkFrame[byteIndex + 1] << 8) | (downlinkFrame[byteIndex] & 0xff)));
                }
                if (directAudio == null || !directAudio.send(downlinkFrame, readByteCount)) {
                    Wire.write(output, Wire.TYPE_DOWNLINK_FRAME, downlinkFrame, readByteCount);
                }
                queuedFrameCountSum += uplinkFrames.size();
                uplinkRefilling = uplinkFrames.isEmpty() || (uplinkRefilling && uplinkFrames.size() < UPLINK_REFILL_FRAME_COUNT);
                byte[] uplinkFrame = uplinkRefilling ? null : uplinkFrames.poll();
                int writtenByteCount = callAudio.writeUplink(uplinkFrame != null ? uplinkFrame : silence);
                silentFrameCount += uplinkFrame == null ? 1 : 0;
                refusedFrameCount += writtenByteCount >= 0 && writtenByteCount < CallAudio.FRAME_BYTES ? 1 : 0;
                if ((frameCount + 1) % AUDIO_REPORT_FRAME_COUNT == 0) {
                    // What the delay of the owner's voice is made of, every five seconds of a call.
                    log("Uplink, last " + AUDIO_REPORT_FRAME_COUNT + " frames: " + silentFrameCount
                            + " had nothing from the Mac, the phone's buffer refused " + refusedFrameCount + ", "
                            + (queuedFrameCountSum * CallAudio.FRAME_MILLIS / AUDIO_REPORT_FRAME_COUNT)
                            + " ms waited at the agent on average, " + callAudio.uplinkUnderrunCount()
                            + " underruns so far.");
                    log("Downlink, last " + AUDIO_REPORT_FRAME_COUNT + " frames: "
                            + (backlogMillisSum / AUDIO_REPORT_FRAME_COUNT) + " ms waited in the phone's recorder on average, "
                            + skippedFrameCount + " skipped to catch up, loudest sample " + peakDownlinkLevel
                            + " of 32768, audio mode " + audioManager.getMode() + ".");
                    if (directAudio != null) {
                        log(directAudio.report());
                    }
                    peakDownlinkLevel = 0;
                    skippedFrameCount = 0;
                    backlogMillisSum = 0;
                    silentFrameCount = 0;
                    refusedFrameCount = 0;
                    queuedFrameCountSum = 0;
                }
                if (writtenByteCount < 0) {
                    log("Playing into the call failed with code " + writtenByteCount + ".");
                    break;
                }
            }
        } finally {
            closeActiveCallAudio();
            if (directAudio != null) {
                directAudio.close();
            }
            if (wifiLock != null) {
                wifiLock.release();
            }
        }
        Wire.write(output, Wire.TYPE_CALL_ENDED, silence, 0);
    }

    // The call's audio path comes up a moment after the audio mode changes, so the first attempts may fail.
    private CallAudio startCallAudio() throws InterruptedException {
        for (int attempt = 1; attempt <= OPEN_ATTEMPT_COUNT && callActive(); attempt++) {
            try {
                CallAudio callAudio = CallAudio.open(context, audioManager);
                // Published before it silences the phone, so the shutdown hook can always undo it.
                activeCallAudio.set(callAudio);
                callAudio.start();
                return callAudio;
            } catch (ReflectiveOperationException | RuntimeException e) {
                closeActiveCallAudio();
                log("Taking over the call's audio failed (attempt " + attempt + "): " + describe(e));
                Thread.sleep(OPEN_RETRY_MILLIS);
            }
        }
        return null;
    }

    // Waits while the call stays on the phone: until it ends, or until the Mac asks for it, whether
    // it was moved to the phone or its audio never reached the Mac. The next call starts on the Mac again.
    private void waitForCallEnd(DataOutputStream output, Thread reader) throws IOException, InterruptedException {
        while (reader.isAlive() && callActive()) {
            if (macAskedForCall) {
                macAskedForCall = false;
                return;
            }
            reportCallState(output);
            Thread.sleep(IDLE_POLL_MILLIS);
        }
        callOnPhone = false;
    }

    // Tells the Mac the call state and who rings, each time either changes.
    private void reportCallState(DataOutputStream output) throws IOException {
        int callState = callControl.state();
        String ringingNumber = callState == CallControl.STATE_RINGING ? callControl.ringingNumber() : "";
        if (callState == reportedCallState && ringingNumber.equals(reportedRingingNumber)) {
            return;
        }
        reportedCallState = callState;
        reportedRingingNumber = ringingNumber;
        byte[] number = ringingNumber.getBytes(StandardCharsets.UTF_8);
        byte[] body = new byte[1 + number.length];
        body[0] = (byte) callState;
        System.arraycopy(number, 0, body, 1, number.length);
        Wire.write(output, Wire.TYPE_CALL_STATE, body, body.length);
    }

    // The audio mode can't tell: while the agent holds CALL_REDIRECT, it stays there after the call.
    private boolean callActive() {
        return callControl.state() != CallControl.STATE_IDLE;
    }

    // The mute outlives a killed agent, and nothing else would clear it.
    private void clearStaleMicrophoneMute() {
        try {
            if (!callActive() && audioManager.isMicrophoneMute()) {
                audioManager.setMicrophoneMute(false);
                log("The microphone was muted with no call active: unmuted it.");
            }
        } catch (RuntimeException e) {
            log("Could not check the microphone's mute: " + describe(e));
        }
    }

    private void closeActiveCallAudio() {
        CallAudio callAudio = activeCallAudio.getAndSet(null);
        if (callAudio != null) {
            callAudio.close();
        }
    }
}
