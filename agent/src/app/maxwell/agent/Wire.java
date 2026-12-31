package app.maxwell.agent;

import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;

/**
 * Wire is the agent's side of the protocol it speaks with the Mac: messages of a one-byte
 * type, a two-byte length and a body, in both directions on one socket. The design page
 * docs/maxwell/designs/calls.mdx lists them, clipboard.mdx the two that carry copies, and notifications.mdx the two of notifications.
 */
final class Wire {
    static final int PROTOCOL_VERSION = 13;

    static final int TYPE_HELLO = 1;
    static final int TYPE_CALL_STARTED = 2;
    static final int TYPE_CALL_ENDED = 3;
    static final int TYPE_DOWNLINK_FRAME = 4;
    static final int TYPE_UPLINK_FRAME = 5;
    static final int TYPE_TOKEN = 6;
    static final int TYPE_CALL_STATE = 7;
    static final int TYPE_ANSWER = 8;
    static final int TYPE_END_CALL = 9;
    static final int TYPE_LIST_CONTACTS = 10;
    static final int TYPE_CONTACT = 11;
    static final int TYPE_CONTACTS_END = 12;
    static final int TYPE_DIAL = 13;
    static final int TYPE_ALIVE = 14;
    static final int TYPE_MOVE_CALL = 15;
    static final int TYPE_SILENCE_RINGER = 16;
    static final int TYPE_LIST_CALLS = 17;
    static final int TYPE_CALL_RECORD = 18;
    static final int TYPE_CALL_RECORDS_END = 19;
    static final int TYPE_PRESS_KEY = 20;
    static final int TYPE_CALLS = 21;
    static final int TYPE_CALL_REQUEST = 22;
    static final int TYPE_CLIP_CHUNK = 23;
    static final int TYPE_SHARE_CLIPBOARD = 24;
    /** A chunk of one of the phone's notification events, a line of JSON; notifications.mdx lists them. */
    static final int TYPE_NOTIFICATION_EVENT = 25;
    /** A request of the Mac's for one notification, a line of JSON. */
    static final int TYPE_NOTIFICATION_REQUEST = 26;
    /** Where the call's frames may go without adb; DirectAudio.offer describes the body. */
    static final int TYPE_DIRECT_AUDIO = 27;

    static final int CALL_PLACE_PHONE = 0;
    static final int CALL_PLACE_MAC = 1;

    private Wire() {
    }

    static void writeHello(DataOutputStream output, int sampleRate) throws IOException {
        synchronized (output) {
            output.writeByte(TYPE_HELLO);
            output.writeShort(5);
            output.writeByte(PROTOCOL_VERSION);
            output.writeInt(sampleRate);
            output.flush();
        }
    }

    static void write(DataOutputStream output, int type, byte[] body, int length) throws IOException {
        synchronized (output) {
            output.writeByte(type);
            output.writeShort(length);
            output.write(body, 0, length);
            output.flush();
        }
    }

    static final int CLIP_CHUNK_HEADER_BYTE_COUNT = 2;
    static final int CLIP_FLAG_LAST = 1;
    static final int CLIP_FLAG_CONCEALED = 2;
    private static final int CLIP_CHUNK_BYTE_COUNT = 32000;
    // Between two chunks, so that a call's frames, which share the connection, are not held up behind a large copy.
    private static final int CLIP_CHUNK_PAUSE_MILLIS = 5;

    /** Writes a copy as chunks of flags, a kind and bytes, the last of them flagged so. */
    static void writeClip(DataOutputStream output, int kind, boolean concealed, byte[] bytes)
            throws IOException, InterruptedException {
        int offset = 0;
        do {
            int byteCount = Math.min(CLIP_CHUNK_BYTE_COUNT, bytes.length - offset);
            boolean last = offset + byteCount == bytes.length;
            synchronized (output) {
                output.writeByte(TYPE_CLIP_CHUNK);
                output.writeShort(CLIP_CHUNK_HEADER_BYTE_COUNT + byteCount);
                output.writeByte((last ? CLIP_FLAG_LAST : 0) | (concealed ? CLIP_FLAG_CONCEALED : 0));
                output.writeByte(kind);
                output.write(bytes, offset, byteCount);
                output.flush();
            }
            offset += byteCount;
            if (!last) {
                Thread.sleep(CLIP_CHUNK_PAUSE_MILLIS);
            }
        } while (offset < bytes.length);
    }

    static final int CHUNK_FLAG_LAST = 1;
    private static final int CHUNK_BYTE_COUNT = 32000;

    /** Writes bytes as chunks of a flag and up to 32,000 bytes, the last of them flagged so. */
    static void writeChunked(DataOutputStream output, int type, byte[] bytes) throws IOException, InterruptedException {
        int offset = 0;
        do {
            int byteCount = Math.min(CHUNK_BYTE_COUNT, bytes.length - offset);
            boolean last = offset + byteCount == bytes.length;
            synchronized (output) {
                output.writeByte(type);
                output.writeShort(1 + byteCount);
                output.writeByte(last ? CHUNK_FLAG_LAST : 0);
                output.write(bytes, offset, byteCount);
                output.flush();
            }
            offset += byteCount;
            if (!last) {
                Thread.sleep(CLIP_CHUNK_PAUSE_MILLIS);
            }
        } while (offset < bytes.length);
    }

    /** Reads the next message's type and body into message, or returns false at the end of the stream. */
    static boolean read(DataInputStream input, Message message) throws IOException {
        int type = input.read();
        if (type < 0) {
            return false;
        }
        int length = input.readUnsignedShort();
        byte[] body = new byte[length];
        input.readFully(body);
        message.type = type;
        message.body = body;
        return true;
    }

    static final class Message {
        int type;
        byte[] body;
    }
}
