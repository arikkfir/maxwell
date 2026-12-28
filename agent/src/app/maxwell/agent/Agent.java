package app.maxwell.agent;

import static app.maxwell.agent.ShellEnvironment.describe;
import static app.maxwell.agent.ShellEnvironment.log;

import android.content.Context;
import android.media.AudioManager;
import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.os.Build;
import android.os.Process;
import android.telephony.TelephonyManager;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Agent is Maxwell's program on the Pixel. It runs as the shell user under app_process,
 * started by the Mac over adb, and serves one Mac at a time on a local socket that adb
 * forwards. While a cellular call is active it carries the call's audio both ways and
 * keeps the phone itself quiet.
 */
public final class Agent {
    private static final String SOCKET_NAME = "maxwell-agent";
    private static final int IDLE_POLL_MILLIS = 250;
    private static final int OPEN_ATTEMPT_COUNT = 8;
    private static final int OPEN_RETRY_MILLIS = 300;
    // The Mac's frames wait here for the downlink's clock; more than this is delay, so older ones go.
    private static final int UPLINK_QUEUED_FRAME_COUNT = 5;
    private static final int CALL_STATE_CHECK_FRAME_COUNT = 10;

    private final Context context;
    private final AudioManager audioManager;
    private final TelephonyManager telephonyManager;
    private final AtomicReference<CallAudio> activeCallAudio = new AtomicReference<>();

    private Agent(Context context) {
        this.context = context;
        this.audioManager = ShellEnvironment.audioManager(context);
        this.telephonyManager = ShellEnvironment.telephonyManager(context);
    }

    public static void main(String[] args) {
        int exitCode = 0;
        try {
            log("Maxwell agent on " + Build.MODEL + ", Android " + Build.VERSION.RELEASE + " (API "
                    + Build.VERSION.SDK_INT + "), uid " + Process.myUid());
            new Agent(ShellEnvironment.context()).run();
        } catch (Throwable t) {
            log("The agent stopped on an error: " + describe(t));
            t.printStackTrace(System.out);
            exitCode = 1;
        }
        System.out.flush();
        System.exit(exitCode);
    }

    private void run() throws IOException {
        // A killed agent must not leave the phone silent in the middle of a call.
        Runtime.getRuntime().addShutdownHook(new Thread(this::closeActiveCallAudio));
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
        ArrayBlockingQueue<byte[]> uplinkFrames = new ArrayBlockingQueue<>(UPLINK_QUEUED_FRAME_COUNT);
        Thread reader = new Thread(() -> readUplink(input, uplinkFrames), "uplink-reader");
        reader.start();
        Wire.writeHello(output, CallAudio.SAMPLE_RATE);
        try {
            while (reader.isAlive()) {
                if (audioManager.getMode() == AudioManager.MODE_IN_CALL) {
                    bridgeCall(output, uplinkFrames, reader);
                    waitForCallEnd(reader);
                }
                Thread.sleep(IDLE_POLL_MILLIS);
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    private void readUplink(DataInputStream input, ArrayBlockingQueue<byte[]> uplinkFrames) {
        Wire.Message message = new Wire.Message();
        try {
            while (Wire.read(input, message)) {
                if (message.type != Wire.TYPE_UPLINK_FRAME || message.body.length != CallAudio.FRAME_BYTES) {
                    continue;
                }
                while (!uplinkFrames.offer(message.body)) {
                    uplinkFrames.poll();
                }
            }
        } catch (IOException e) {
            log("Reading from the Mac ended: " + describe(e));
        }
    }

    private void bridgeCall(DataOutputStream output, ArrayBlockingQueue<byte[]> uplinkFrames, Thread reader)
            throws IOException, InterruptedException {
        CallAudio callAudio = openCallAudio();
        if (callAudio == null) {
            return;
        }
        activeCallAudio.set(callAudio);
        byte[] downlinkFrame = new byte[CallAudio.FRAME_BYTES];
        byte[] silence = new byte[CallAudio.FRAME_BYTES];
        try {
            Wire.write(output, Wire.TYPE_CALL_STARTED, silence, 0);
            uplinkFrames.clear();
            for (long frameCount = 0; reader.isAlive(); frameCount++) {
                if (frameCount % CALL_STATE_CHECK_FRAME_COUNT == 0 && !callActive()) {
                    log("The call ended.");
                    break;
                }
                int readByteCount = callAudio.readDownlink(downlinkFrame);
                if (readByteCount < 0) {
                    log("Reading the call's audio failed with code " + readByteCount + ".");
                    break;
                }
                Wire.write(output, Wire.TYPE_DOWNLINK_FRAME, downlinkFrame, readByteCount);
                byte[] uplinkFrame = uplinkFrames.poll();
                callAudio.writeUplink(uplinkFrame != null ? uplinkFrame : silence);
            }
        } finally {
            closeActiveCallAudio();
        }
        Wire.write(output, Wire.TYPE_CALL_ENDED, silence, 0);
    }

    // The call's audio path comes up a moment after the audio mode changes, so the first attempts may fail.
    private CallAudio openCallAudio() throws InterruptedException {
        for (int attempt = 1; attempt <= OPEN_ATTEMPT_COUNT && callActive(); attempt++) {
            try {
                return CallAudio.open(context, audioManager);
            } catch (ReflectiveOperationException | RuntimeException e) {
                log("Opening the call's audio failed (attempt " + attempt + "): " + describe(e));
                Thread.sleep(OPEN_RETRY_MILLIS);
            }
        }
        return null;
    }

    private void waitForCallEnd(Thread reader) throws InterruptedException {
        while (reader.isAlive() && callActive()) {
            Thread.sleep(IDLE_POLL_MILLIS);
        }
    }

    // The audio mode can't tell: while the agent holds CALL_REDIRECT, it stays there after the call.
    private boolean callActive() {
        try {
            return telephonyManager.getCallState() != TelephonyManager.CALL_STATE_IDLE;
        } catch (RuntimeException e) {
            log("Could not read the call state (" + describe(e) + "), treating the call as ended.");
            return false;
        }
    }

    private void closeActiveCallAudio() {
        CallAudio callAudio = activeCallAudio.getAndSet(null);
        if (callAudio != null) {
            callAudio.close();
        }
    }
}
