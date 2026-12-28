package app.maxwell.agent;

import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;

/**
 * Wire is the agent's side of the protocol it speaks with the Mac: messages of a one-byte
 * type, a two-byte length and a body, in both directions on one socket. The design page
 * docs/maxwell/designs/calls.mdx lists them.
 */
final class Wire {
    static final int PROTOCOL_VERSION = 10;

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
