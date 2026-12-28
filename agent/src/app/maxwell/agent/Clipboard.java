package app.maxwell.agent;

import static app.maxwell.agent.ShellEnvironment.describe;
import static app.maxwell.agent.ShellEnvironment.log;

import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.content.Context;
import android.net.Uri;
import android.os.PersistableBundle;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.TimeUnit;

/**
 * Clipboard reads and sets the phone's clipboard for the Mac. Android lets only the app in
 * front read it, and the shell user, which the agent runs as, in the background too. A
 * picture is not on the clipboard itself, only its address at some app: the agent reads one
 * with the shell's content command, and hands one from the Mac to the companion app, whose
 * address goes on the clipboard. The agent's connection uses it.
 */
final class Clipboard {
    static final int KIND_TEXT = 0;
    static final int KIND_PICTURE = 1;
    /** The largest copy that crosses, in bytes. A larger one stays on the device it was made on. */
    static final int BYTE_COUNT_LIMIT = 8 << 20;
    private static final String SENSITIVE_EXTRA = "android.content.extra.IS_SENSITIVE";
    private static final String PICTURE_URI = "content://app.maxwell.companion.clip/picture";
    private static final String PICTURE_MIME_TYPE = "image/png";
    private static final int CONTENT_COMMAND_TIMEOUT_SECONDS = 20;
    private static final long TIMESTAMP_NONE = -1;

    private final ClipboardManager clipboardManager;
    // When the clip that the Mac already has was put on the clipboard: by its owner, or by set.
    private long knownClipTimestamp = TIMESTAMP_NONE;
    private boolean unreadableClipLogged;

    Clipboard(Context context) {
        this.clipboardManager = ShellEnvironment.clipboardManager(context);
    }

    /** Takes what the clipboard holds now as known to the Mac, so that only a later copy crosses. */
    synchronized void skipCurrentClip() {
        knownClipTimestamp = clipTimestamp();
    }

    /** The clip the phone's owner copied since the last call, or null when there is none that can cross. */
    synchronized Clip changedClip() {
        long clipTimestamp = clipTimestamp();
        if (clipTimestamp == knownClipTimestamp) {
            return null;
        }
        knownClipTimestamp = clipTimestamp;
        ClipData clipData = clipboardManager.getPrimaryClip();
        if (clipData == null || clipData.getItemCount() == 0) {
            return null;
        }
        ClipDescription description = clipData.getDescription();
        PersistableBundle extras = description.getExtras();
        boolean concealed = extras != null && extras.getBoolean(SENSITIVE_EXTRA, false);
        ClipData.Item item = clipData.getItemAt(0);
        try {
            if (item.getUri() != null && description.hasMimeType("image/*")) {
                return new Clip(KIND_PICTURE, concealed, readPicture(item.getUri()));
            }
            if (item.getText() != null) {
                byte[] textBytes = item.getText().toString().getBytes(StandardCharsets.UTF_8);
                if (textBytes.length > BYTE_COUNT_LIMIT) {
                    log("A copy of " + textBytes.length + " bytes is too large to cross to the Mac.");
                    return null;
                }
                return new Clip(KIND_TEXT, concealed, textBytes);
            }
        } catch (IOException | RuntimeException e) {
            log("Could not read what was copied: " + describe(e));
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
        return null;
    }

    /** Puts the Mac's clip on the phone's clipboard. */
    synchronized void set(Clip clip) {
        try {
            ClipData clipData;
            if (clip.kind == KIND_PICTURE) {
                writePicture(clip.bytes);
                clipData = new ClipData(new ClipDescription("Maxwell", new String[] {PICTURE_MIME_TYPE}),
                        new ClipData.Item(Uri.parse(PICTURE_URI)));
            } else {
                clipData = ClipData.newPlainText("Maxwell", new String(clip.bytes, StandardCharsets.UTF_8));
            }
            if (clip.concealed) {
                PersistableBundle extras = new PersistableBundle();
                extras.putBoolean(SENSITIVE_EXTRA, true);
                clipData.getDescription().setExtras(extras);
            }
            clipboardManager.setPrimaryClip(clipData);
            knownClipTimestamp = clipTimestamp();
            // What was copied is never logged, only its kind and size.
            log("Put the Mac's copy on the clipboard: " + (clip.kind == KIND_PICTURE ? "a picture" : "text") + " of "
                    + clip.bytes.length + " bytes.");
        } catch (IOException | RuntimeException e) {
            log("Could not put the Mac's copy on the clipboard: " + describe(e));
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    private long clipTimestamp() {
        try {
            ClipDescription description = clipboardManager.getPrimaryClipDescription();
            return description == null ? TIMESTAMP_NONE : description.getTimestamp();
        } catch (RuntimeException e) {
            if (!unreadableClipLogged) {
                unreadableClipLogged = true;
                log("Android refuses the agent the clipboard, so copies on the phone will not cross: " + describe(e));
            }
            return TIMESTAMP_NONE;
        }
    }

    // The clipboard lets the shell user read the address it hands out, and content is the shell's way to do so.
    private static byte[] readPicture(Uri uri) throws IOException, InterruptedException {
        Process process = new ProcessBuilder("content", "read", "--uri", uri.toString()).start();
        try {
            ByteArrayOutputStream picture = new ByteArrayOutputStream();
            byte[] buffer = new byte[65536];
            try (InputStream output = process.getInputStream()) {
                for (int readByteCount = output.read(buffer); readByteCount >= 0; readByteCount = output.read(buffer)) {
                    picture.write(buffer, 0, readByteCount);
                    if (picture.size() > BYTE_COUNT_LIMIT) {
                        throw new IOException("the picture is larger than " + BYTE_COUNT_LIMIT + " bytes");
                    }
                }
            }
            end(process, "read");
            if (picture.size() == 0) {
                throw new IOException("the app that holds the picture gave none");
            }
            return picture.toByteArray();
        } finally {
            process.destroy();
        }
    }

    private static void writePicture(byte[] picture) throws IOException, InterruptedException {
        Process process = new ProcessBuilder("content", "write", "--uri", PICTURE_URI).redirectErrorStream(true).start();
        try {
            try (OutputStream input = process.getOutputStream()) {
                input.write(picture);
            }
            end(process, "write");
        } finally {
            process.destroy();
        }
    }

    private static void end(Process process, String verb) throws IOException, InterruptedException {
        if (!process.waitFor(CONTENT_COMMAND_TIMEOUT_SECONDS, TimeUnit.SECONDS)) {
            throw new IOException("content " + verb + " did not end within " + CONTENT_COMMAND_TIMEOUT_SECONDS + " seconds");
        }
        if (process.exitValue() != 0) {
            throw new IOException("content " + verb + " ended with exit code " + process.exitValue());
        }
    }

    /** Clip is one copy: text as UTF-8, or a picture as the bytes of its file. */
    static final class Clip {
        final int kind;
        /** Whether the app it was copied in marked it as a secret, such as a password. */
        final boolean concealed;
        final byte[] bytes;

        Clip(int kind, boolean concealed, byte[] bytes) {
            this.kind = kind;
            this.concealed = concealed;
            this.bytes = bytes;
        }
    }
}
