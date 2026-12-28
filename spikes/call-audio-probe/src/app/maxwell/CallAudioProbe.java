// call-audio-probe: answers one question on the real Pixel.
// Does Android hand a cellular call's audio, in both directions, to a program that
// runs as the shell user, through the call audio interception that Android 13 added?
//
// It runs under app_process over adb. It installs nothing and changes no setting.

package app.maxwell;

import android.content.AttributionSource;
import android.content.Context;
import android.content.ContextWrapper;
import android.media.AudioAttributes;
import android.media.AudioDeviceInfo;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioRecord;
import android.media.AudioTrack;
import android.os.Build;
import android.os.Looper;
import android.os.Process;

import java.io.ByteArrayOutputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.lang.reflect.Constructor;
import java.lang.reflect.Field;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;

public final class CallAudioProbe {
    private static final String SHELL_PACKAGE = "com.android.shell";
    private static final int SHELL_UID = 2000;
    private static final String RECORDING_PATH = "/data/local/tmp/maxwell-downlink.wav";

    // Hidden framework values, as AudioManager's own call redirection helpers use them.
    private static final int CAPTURE_PRESET_VOICE_DOWNLINK = 3;
    private static final int USAGE_CALL_ASSISTANT = 17;
    private static final int CALL_REDIRECT_PSTN = 1;

    private static final int FRAME_MILLIS = 20;
    private static final int CALL_WAIT_SECONDS = 180;
    private static final int SILENCE_PEAK = 200;

    private CallAudioProbe() {
    }

    public static void main(String[] args) {
        int exitCode = 0;
        try {
            run(args);
        } catch (Throwable t) {
            log("RESULT: the probe stopped on an error: " + describe(t));
            t.printStackTrace(System.out);
            exitCode = 1;
        }
        System.out.flush();
        System.exit(exitCode);
    }

    private static void run(String[] args) throws Exception {
        int durationSeconds = 15;
        int sampleRate = 16000;
        boolean redirect = false;
        for (String arg : args) {
            if (arg.equals("redirect")) {
                redirect = true;
            } else if (arg.startsWith("rate=")) {
                sampleRate = Integer.parseInt(arg.substring(5));
            } else if (arg.startsWith("seconds=")) {
                durationSeconds = Integer.parseInt(arg.substring(8));
            } else {
                log("Unknown argument '" + arg + "'. Known: redirect, rate=<Hz>, seconds=<n>");
            }
        }

        log("call-audio-probe on " + Build.MANUFACTURER + " " + Build.MODEL + ", Android " + Build.VERSION.RELEASE
                + " (API " + Build.VERSION.SDK_INT + "), build " + Build.DISPLAY + ", uid " + Process.myUid());
        if (Process.myUid() != SHELL_UID) {
            log("Warning: not running as the shell user (uid " + SHELL_UID + "). Start it through adb shell.");
        }

        Context context = new ShellContext(systemContext());
        AudioManager audioManager = audioManager(context);
        try {
            log("isPstnCallAudioInterceptable=" + invoke(audioManager, "isPstnCallAudioInterceptable", new Class<?>[0]));
        } catch (Throwable t) {
            log("isPstnCallAudioInterceptable could not be asked: " + describe(t));
        }

        if (!waitForCall(audioManager)) {
            log("RESULT: no active call within " + CALL_WAIT_SECONDS + " seconds. Nothing was tested.");
            return;
        }

        AudioRecord record = openDownlink(context, audioManager, sampleRate);
        AudioTrack track = openUplink(context, audioManager, sampleRate);
        if (record == null && track == null) {
            log("RESULT: Android refused both directions. This route fails on this phone as it stands.");
            return;
        }

        boolean redirected = false;
        if (redirect) {
            try {
                audioManager.setMode(AudioManager.MODE_CALL_REDIRECT);
                redirected = true;
                log("Audio mode set to MODE_CALL_REDIRECT. The phone's own earpiece should go quiet. Mode now="
                        + audioManager.getMode());
            } catch (Throwable t) {
                log("Could not set MODE_CALL_REDIRECT: " + describe(t));
            }
        }

        try {
            pump(record, track, sampleRate, durationSeconds);
        } finally {
            if (redirected) {
                audioManager.setMode(AudioManager.MODE_NORMAL);
                log("Audio mode request withdrawn. Mode now=" + audioManager.getMode());
            }
            if (record != null) {
                record.release();
            }
            if (track != null) {
                track.release();
            }
        }
    }

    private static boolean waitForCall(AudioManager audioManager) throws InterruptedException {
        log("Waiting for an active call (make or answer one on the phone now) ...");
        for (int second = 0; second < CALL_WAIT_SECONDS; second++) {
            int mode = audioManager.getMode();
            if (mode == AudioManager.MODE_IN_CALL) {
                log("A cellular call is active (audio mode " + mode + ").");
                // The call's audio path takes a moment to come up after the mode changes.
                Thread.sleep(1500);
                return true;
            }
            if (second % 10 == 0) {
                log("  audio mode=" + mode + " (2 means in a cellular call, 3 means an app's call such as WhatsApp)");
            }
            Thread.sleep(1000);
        }
        return false;
    }

    private static AudioRecord openDownlink(Context context, AudioManager audioManager, int sampleRate) {
        AudioFormat format = new AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setSampleRate(sampleRate).setChannelMask(AudioFormat.CHANNEL_IN_MONO).build();
        AudioRecord record = null;
        try {
            AudioAttributes.Builder attributes = new AudioAttributes.Builder();
            invoke(attributes, "setInternalCapturePreset", new Class<?>[] {int.class}, CAPTURE_PRESET_VOICE_DOWNLINK);
            AudioRecord.Builder builder = new AudioRecord.Builder().setContext(context).setAudioFormat(format)
                    .setBufferSizeInBytes(frameBytes(sampleRate) * 10);
            invoke(builder, "setAudioAttributes", new Class<?>[] {AudioAttributes.class}, attributes.build());
            invoke(builder, "setCallRedirectionMode", new Class<?>[] {int.class}, CALL_REDIRECT_PSTN);
            record = builder.build();
            log("Downlink (far end's voice): opened with our own builder.");
        } catch (Throwable t) {
            log("Downlink: our own builder failed: " + describe(t));
            try {
                record = (AudioRecord) invoke(audioManager, "getCallDownlinkExtractionAudioRecord",
                        new Class<?>[] {AudioFormat.class}, format);
                log("Downlink: opened with AudioManager's helper.");
            } catch (Throwable t2) {
                log("Downlink: AudioManager's helper failed too: " + describe(t2));
            }
        }
        if (record != null && record.getState() != AudioRecord.STATE_INITIALIZED) {
            log("Downlink: the recorder did not initialize (state " + record.getState() + ").");
            record.release();
            record = null;
        }
        return record;
    }

    private static AudioTrack openUplink(Context context, AudioManager audioManager, int sampleRate) {
        AudioFormat format = new AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setSampleRate(sampleRate).setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build();
        AudioTrack track = null;
        try {
            AudioAttributes.Builder attributes = new AudioAttributes.Builder()
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH);
            invoke(attributes, "setSystemUsage", new Class<?>[] {int.class}, USAGE_CALL_ASSISTANT);
            AudioTrack.Builder builder = new AudioTrack.Builder().setContext(context)
                    .setAudioAttributes(attributes.build()).setAudioFormat(format)
                    .setTransferMode(AudioTrack.MODE_STREAM).setBufferSizeInBytes(frameBytes(sampleRate) * 10);
            invoke(builder, "setCallRedirectionMode", new Class<?>[] {int.class}, CALL_REDIRECT_PSTN);
            track = builder.build();
            log("Uplink (sound into the call): opened with our own builder.");
        } catch (Throwable t) {
            log("Uplink: our own builder failed: " + describe(t));
            try {
                track = (AudioTrack) invoke(audioManager, "getCallUplinkInjectionAudioTrack",
                        new Class<?>[] {AudioFormat.class}, format);
                log("Uplink: opened with AudioManager's helper.");
            } catch (Throwable t2) {
                log("Uplink: AudioManager's helper failed too: " + describe(t2));
            }
        }
        if (track != null && track.getState() != AudioTrack.STATE_INITIALIZED) {
            log("Uplink: the player did not initialize (state " + track.getState() + ").");
            track.release();
            track = null;
        }
        return track;
    }

    // Moves one 20 ms frame each way per step, clocked by the call's own downlink when there is one.
    private static void pump(AudioRecord record, AudioTrack track, int sampleRate, int durationSeconds)
            throws IOException, InterruptedException {
        int frameSamples = sampleRate * FRAME_MILLIS / 1000;
        short[] downlinkFrame = new short[frameSamples];
        short[] toneFrame = new short[frameSamples];
        ByteArrayOutputStream recording = new ByteArrayOutputStream();
        int framesPerSecond = 1000 / FRAME_MILLIS;
        int frameCount = durationSeconds * framesPerSecond;
        int overallPeak = 0;
        int secondPeak = 0;
        long toneSample = 0;

        if (record != null) {
            record.startRecording();
        }
        if (track != null) {
            track.play();
            log("Playing beeps into the call for " + durationSeconds + " seconds. The other side should hear them.");
        }
        if (record != null) {
            log("Recording the far end for " + durationSeconds + " seconds. Have the other side talk.");
        }

        for (int frame = 0; frame < frameCount; frame++) {
            if (record != null) {
                int read = record.read(downlinkFrame, 0, frameSamples, AudioRecord.READ_BLOCKING);
                if (read < 0) {
                    log("Downlink: reading failed with code " + read + ".");
                    break;
                }
                ByteBuffer bytes = ByteBuffer.allocate(read * 2).order(ByteOrder.LITTLE_ENDIAN);
                for (int i = 0; i < read; i++) {
                    bytes.putShort(downlinkFrame[i]);
                    secondPeak = Math.max(secondPeak, Math.abs(downlinkFrame[i]));
                }
                recording.write(bytes.array());
            }
            if (track != null) {
                // Half a second of an 880 Hz tone, then half a second of silence.
                for (int i = 0; i < frameSamples; i++, toneSample++) {
                    boolean beep = (toneSample / (sampleRate / 2)) % 2 == 0;
                    toneFrame[i] = beep ? (short) (Math.sin(2 * Math.PI * 880 * toneSample / sampleRate) * 12000) : 0;
                }
                int written = track.write(toneFrame, 0, frameSamples, AudioTrack.WRITE_BLOCKING);
                if (written < 0) {
                    log("Uplink: writing failed with code " + written + ".");
                    break;
                }
            } else if (record == null) {
                Thread.sleep(FRAME_MILLIS);
            }
            if (frame == framesPerSecond) {
                logRoutes(record, track);
            }
            if ((frame + 1) % framesPerSecond == 0) {
                log("  second " + (frame + 1) / framesPerSecond + ": far end peak level " + secondPeak + " of 32767");
                overallPeak = Math.max(overallPeak, secondPeak);
                secondPeak = 0;
            }
        }

        if (record != null) {
            record.stop();
            writeWav(recording.toByteArray(), sampleRate);
            if (overallPeak < SILENCE_PEAK) {
                log("RESULT downlink: opened, but the recording is silent (peak " + overallPeak
                        + "). If the other side was talking, Android gave us no call audio.");
            } else {
                log("RESULT downlink: recorded sound (peak " + overallPeak + "). Listen to " + RECORDING_PATH
                        + ": it should hold the other side's voice, not this phone's surroundings.");
            }
        } else {
            log("RESULT downlink: Android refused to open it.");
        }
        if (track != null) {
            track.stop();
            log("RESULT uplink: opened and played. It works only if the other side heard the beeps in the call.");
        } else {
            log("RESULT uplink: Android refused to open it.");
        }
    }

    private static void logRoutes(AudioRecord record, AudioTrack track) {
        if (record != null) {
            AudioDeviceInfo device = record.getRoutedDevice();
            log("  downlink is fed by device type " + (device == null ? "unknown" : device.getType())
                    + " (" + AudioDeviceInfo.TYPE_TELEPHONY + " is the call, " + AudioDeviceInfo.TYPE_BUILTIN_MIC
                    + " is the phone's microphone)");
        }
        if (track != null) {
            AudioDeviceInfo device = track.getRoutedDevice();
            log("  uplink plays to device type " + (device == null ? "unknown" : device.getType())
                    + " (" + AudioDeviceInfo.TYPE_TELEPHONY + " is the call, " + AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
                    + " and " + AudioDeviceInfo.TYPE_BUILTIN_EARPIECE + " are the phone's own speakers)");
        }
    }

    private static void writeWav(byte[] samples, int sampleRate) throws IOException {
        ByteBuffer header = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN);
        header.put(new byte[] {'R', 'I', 'F', 'F'}).putInt(36 + samples.length);
        header.put(new byte[] {'W', 'A', 'V', 'E', 'f', 'm', 't', ' '}).putInt(16);
        header.putShort((short) 1).putShort((short) 1).putInt(sampleRate).putInt(sampleRate * 2);
        header.putShort((short) 2).putShort((short) 16);
        header.put(new byte[] {'d', 'a', 't', 'a'}).putInt(samples.length);
        try (FileOutputStream file = new FileOutputStream(RECORDING_PATH)) {
            file.write(header.array());
            file.write(samples);
        }
        log("Saved the far end's audio to " + RECORDING_PATH + " (" + samples.length / 2 / sampleRate + " seconds).");
    }

    // A program under app_process has no application, so it borrows the system context.
    private static Context systemContext() throws Exception {
        if (Looper.getMainLooper() == null) {
            Looper.prepareMainLooper();
        }
        Class<?> activityThreadClass = Class.forName("android.app.ActivityThread");
        Object activityThread;
        try {
            activityThread = activityThreadClass.getMethod("systemMain").invoke(null);
        } catch (Throwable t) {
            log("ActivityThread.systemMain failed (" + describe(t) + "), building one by hand.");
            Constructor<?> constructor = activityThreadClass.getDeclaredConstructor();
            constructor.setAccessible(true);
            activityThread = constructor.newInstance();
            Field current = activityThreadClass.getDeclaredField("sCurrentActivityThread");
            current.setAccessible(true);
            current.set(null, activityThread);
            Field systemThread = activityThreadClass.getDeclaredField("mSystemThread");
            systemThread.setAccessible(true);
            systemThread.setBoolean(activityThread, true);
        }
        return (Context) activityThreadClass.getMethod("getSystemContext").invoke(activityThread);
    }

    private static AudioManager audioManager(Context context) {
        try {
            Constructor<AudioManager> constructor = AudioManager.class.getDeclaredConstructor(Context.class);
            constructor.setAccessible(true);
            return constructor.newInstance(context);
        } catch (Throwable t) {
            log("AudioManager(Context) is not available (" + describe(t) + "), using the system's.");
            return (AudioManager) context.getSystemService(Context.AUDIO_SERVICE);
        }
    }

    private static Object invoke(Object target, String name, Class<?>[] parameterTypes, Object... arguments)
            throws Exception {
        for (Class<?> type = target.getClass(); type != null; type = type.getSuperclass()) {
            try {
                Method method = type.getDeclaredMethod(name, parameterTypes);
                method.setAccessible(true);
                return method.invoke(target, arguments);
            } catch (NoSuchMethodException e) {
                // Not declared at this level: look in the superclass.
            }
        }
        throw new NoSuchMethodException(target.getClass().getName() + "." + name);
    }

    private static String describe(Throwable t) {
        Throwable cause = t instanceof InvocationTargetException && t.getCause() != null ? t.getCause() : t;
        return cause.getClass().getName() + ": " + cause.getMessage();
    }

    private static void log(String message) {
        System.out.println(new SimpleDateFormat("HH:mm:ss.SSS", Locale.US).format(new Date()) + "  " + message);
        System.out.flush();
    }

    private static int frameBytes(int sampleRate) {
        return sampleRate * FRAME_MILLIS / 1000 * 2;
    }

    // ShellContext says who asks for the audio. The audio server rejects uid 2000 under
    // any package name but the shell's own, and the system context's name is "android".
    private static final class ShellContext extends ContextWrapper {
        ShellContext(Context base) {
            super(base);
        }

        @Override
        public String getPackageName() {
            return SHELL_PACKAGE;
        }

        @Override
        public String getOpPackageName() {
            return SHELL_PACKAGE;
        }

        @Override
        public AttributionSource getAttributionSource() {
            return new AttributionSource.Builder(SHELL_UID).setPackageName(SHELL_PACKAGE).build();
        }

        @Override
        public int getDeviceId() {
            return Context.DEVICE_ID_DEFAULT;
        }

        @Override
        public Context getApplicationContext() {
            return this;
        }
    }
}
