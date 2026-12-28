package app.maxwell.agent;

import static app.maxwell.agent.ShellEnvironment.describe;
import static app.maxwell.agent.ShellEnvironment.invoke;
import static app.maxwell.agent.ShellEnvironment.log;

import android.content.Context;
import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioRecord;
import android.media.AudioTimestamp;
import android.media.AudioTrack;

/**
 * CallAudio is one cellular call's audio, taken over from the phone: a recorder on the far
 * end's voice, a player into the call, and the phone's own earpiece and microphone kept
 * out of it. It uses the call redirection that Android 13 added for system apps, with the
 * attributes AudioManager's own helpers set. The agent opens one per call and closes it
 * when the call or the Mac goes away.
 */
final class CallAudio implements AutoCloseable {
    static final int SAMPLE_RATE = 16000;
    static final int FRAME_MILLIS = 20;
    static final int FRAME_BYTES = SAMPLE_RATE * FRAME_MILLIS / 1000 * 2;

    // Hidden framework values, as AudioManager's call redirection helpers use them.
    private static final int CAPTURE_PRESET_VOICE_DOWNLINK = 3;
    private static final int USAGE_CALL_ASSISTANT = 17;
    private static final int CALL_REDIRECT_PSTN = 1;
    private static final int BUFFERED_FRAME_COUNT = 10;
    // What waits in the uplink's buffer is delay on the owner's voice, and a buffer that filled once stays full.
    private static final int UPLINK_BUFFERED_FRAME_COUNT = 4;
    private static final int DISCARDED_FRAME_LIMIT = 100;
    private static final long NANOS_PER_SECOND = 1_000_000_000L;

    private final AudioManager audioManager;
    private final AudioRecord downlink;
    private final byte[] waitingFrame = new byte[FRAME_BYTES];
    private final AudioTrack uplink;
    private final AudioTimestamp downlinkTimestamp = new AudioTimestamp();
    private long readDownlinkSampleCount;
    private boolean redirected;
    private boolean closed;

    private CallAudio(AudioManager audioManager, AudioRecord downlink, AudioTrack uplink) {
        this.audioManager = audioManager;
        this.downlink = downlink;
        this.uplink = uplink;
    }

    /** Opens both directions of the active call, or throws when Android refuses. The phone is untouched until start. */
    static CallAudio open(Context context, AudioManager audioManager) throws ReflectiveOperationException {
        AudioRecord downlink = openDownlink(context);
        try {
            return new CallAudio(audioManager, downlink, openUplink(context));
        } catch (ReflectiveOperationException | RuntimeException e) {
            downlink.release();
            throw e;
        }
    }

    private static AudioRecord openDownlink(Context context) throws ReflectiveOperationException {
        AudioFormat format = new AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setSampleRate(SAMPLE_RATE).setChannelMask(AudioFormat.CHANNEL_IN_MONO).build();
        AudioAttributes.Builder attributes = new AudioAttributes.Builder();
        invoke(attributes, "setInternalCapturePreset", new Class<?>[] {int.class}, CAPTURE_PRESET_VOICE_DOWNLINK);
        AudioRecord.Builder builder = new AudioRecord.Builder().setContext(context).setAudioFormat(format)
                .setBufferSizeInBytes(FRAME_BYTES * BUFFERED_FRAME_COUNT);
        invoke(builder, "setAudioAttributes", new Class<?>[] {AudioAttributes.class}, attributes.build());
        invoke(builder, "setCallRedirectionMode", new Class<?>[] {int.class}, CALL_REDIRECT_PSTN);
        AudioRecord downlink = builder.build();
        if (downlink.getState() != AudioRecord.STATE_INITIALIZED) {
            downlink.release();
            throw new IllegalStateException("the call's downlink did not initialize");
        }
        return downlink;
    }

    private static AudioTrack openUplink(Context context) throws ReflectiveOperationException {
        AudioFormat format = new AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setSampleRate(SAMPLE_RATE).setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build();
        AudioAttributes.Builder attributes = new AudioAttributes.Builder()
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH);
        invoke(attributes, "setSystemUsage", new Class<?>[] {int.class}, USAGE_CALL_ASSISTANT);
        AudioTrack.Builder builder = new AudioTrack.Builder().setContext(context)
                .setAudioAttributes(attributes.build()).setAudioFormat(format)
                .setTransferMode(AudioTrack.MODE_STREAM).setBufferSizeInBytes(FRAME_BYTES * UPLINK_BUFFERED_FRAME_COUNT);
        invoke(builder, "setCallRedirectionMode", new Class<?>[] {int.class}, CALL_REDIRECT_PSTN);
        AudioTrack uplink = builder.build();
        if (uplink.getState() != AudioTrack.STATE_INITIALIZED) {
            uplink.release();
            throw new IllegalStateException("the call's uplink did not initialize");
        }
        return uplink;
    }

    /** Starts both directions and silences the phone. The caller must already hold this object, so that it can close it. */
    synchronized void start() {
        if (closed) {
            throw new IllegalStateException("the call's audio was closed before it started");
        }
        downlink.startRecording();
        uplink.play();
        // Set first, so that a close undoes a mode change that failed halfway.
        redirected = true;
        // This mode takes the earpiece and the microphone out of the call; the mute is a second guard.
        audioManager.setMode(AudioManager.MODE_CALL_REDIRECT);
        try {
            audioManager.setMicrophoneMute(true);
        } catch (RuntimeException e) {
            log("Could not mute the phone's microphone, relying on the audio mode: " + describe(e));
        }
        log("Call audio taken over: audio mode " + audioManager.getMode() + ", microphone muted "
                + audioManager.isMicrophoneMute() + ".");
    }

    /**
     * Takes the call's audio again when the phone took it back, and says whether it had to. The
     * phone sets its own audio mode whenever its calls change, as when a second one rings, which
     * puts its earpiece and microphone back into the call and turns the far end down.
     */
    synchronized boolean keepRedirected() {
        if (closed || !redirected || audioManager.getMode() == AudioManager.MODE_CALL_REDIRECT) {
            return false;
        }
        int foundAudioMode = audioManager.getMode();
        audioManager.setMode(AudioManager.MODE_CALL_REDIRECT);
        try {
            audioManager.setMicrophoneMute(true);
        } catch (RuntimeException e) {
            log("Could not mute the phone's microphone, relying on the audio mode: " + describe(e));
        }
        log("The phone took the call's audio back (audio mode " + foundAudioMode + "): taken over again, audio mode "
                + audioManager.getMode() + ", microphone muted " + audioManager.isMicrophoneMute() + ".");
        return true;
    }

    /** Reads one frame of the far end's voice, blocking until the modem delivers it. */
    int readDownlink(byte[] frame) {
        return countRead(downlink.read(frame, 0, frame.length, AudioRecord.READ_BLOCKING));
    }

    /**
     * Reads the next frame of the far end's voice only if all of it already waits, and says
     * whether it did. The agent uses it to skip a frame when the recorder has fallen behind.
     */
    boolean readWaitingDownlink(byte[] frame) {
        // Read aside first: a read that fails midway must leave the caller's frame whole.
        int readByteCount = countRead(downlink.read(waitingFrame, 0, frame.length, AudioRecord.READ_NON_BLOCKING));
        if (readByteCount > 0 && readByteCount < frame.length) {
            // Part of a frame was waiting and is now taken: the rest completes it, so no sample is lost.
            int restByteCount = countRead(downlink.read(waitingFrame, readByteCount, frame.length - readByteCount, AudioRecord.READ_BLOCKING));
            readByteCount = restByteCount < 0 ? restByteCount : readByteCount + restByteCount;
        }
        if (readByteCount < 0) {
            log("Reading ahead in the call's audio failed with code " + readByteCount + ".");
        }
        if (readByteCount != frame.length) {
            return false;
        }
        System.arraycopy(waitingFrame, 0, frame, 0, frame.length);
        return true;
    }

    private int countRead(int readByteCount) {
        if (readByteCount > 0) {
            readDownlinkSampleCount += readByteCount / 2;
        }
        return readByteCount;
    }

    /**
     * The milliseconds of the far end's voice that the recorder has captured and nobody has read
     * yet, which is delay the Mac hears. -1 when the recorder cannot say.
     */
    int downlinkBacklogMillis() {
        if (downlink.getTimestamp(downlinkTimestamp, AudioTimestamp.TIMEBASE_MONOTONIC) != AudioRecord.SUCCESS) {
            return -1;
        }
        long capturedSampleCount = downlinkTimestamp.framePosition
                + (System.nanoTime() - downlinkTimestamp.nanoTime) * SAMPLE_RATE / NANOS_PER_SECOND;
        return (int) ((capturedSampleCount - readDownlinkSampleCount) * 1000 / SAMPLE_RATE);
    }

    /**
     * Discards the far end's voice that queued up before anyone read it. Reading keeps pace with
     * the modem but never catches up, so what waits at the start would delay the whole call.
     */
    void discardQueuedDownlink() {
        byte[] frame = new byte[FRAME_BYTES];
        for (int frameCount = 0; frameCount < DISCARDED_FRAME_LIMIT; frameCount++) {
            if (countRead(downlink.read(frame, 0, frame.length, AudioRecord.READ_NON_BLOCKING)) < frame.length) {
                return;
            }
        }
    }

    /** How many times, since the call's audio was taken over, the uplink ran out of audio to play. */
    int uplinkUnderrunCount() {
        return uplink.getUnderrunCount();
    }

    /** Plays one frame into the call, without waiting: the downlink is the only clock. */
    int writeUplink(byte[] frame) {
        return uplink.write(frame, 0, frame.length, AudioTrack.WRITE_NON_BLOCKING);
    }

    @Override
    public synchronized void close() {
        if (closed) {
            return;
        }
        closed = true;
        if (redirected) {
            try {
                audioManager.setMode(AudioManager.MODE_NORMAL);
            } catch (RuntimeException e) {
                log("Could not hand the audio mode back to the phone: " + describe(e));
            }
            try {
                // Never restored to what it was before: that may be the mute of an agent that was killed in this call.
                audioManager.setMicrophoneMute(false);
            } catch (RuntimeException e) {
                log("Could not unmute the phone's microphone: " + describe(e));
            }
        }
        downlink.release();
        uplink.release();
        log("Call audio handed back to the phone: audio mode " + audioManager.getMode() + ".");
    }
}
