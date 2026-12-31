package app.maxwell.agent;

import static app.maxwell.agent.ShellEnvironment.describe;
import static app.maxwell.agent.ShellEnvironment.log;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.NetworkInterface;
import java.net.SocketAddress;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.SecureRandom;
import java.util.Collections;
import java.util.function.Consumer;

import javax.crypto.Cipher;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/**
 * DirectAudio carries one call's frames straight between the Pixel and the Mac, one encrypted
 * datagram each. adb sends one packet and waits for its answer before the next, so on a busy
 * Wi-Fi a frame that is late holds up all that follow (KFIRS-1088). The agent opens one per call
 * and offers it to the Mac over adb, with a key made for that call. Until the Mac's datagrams
 * arrive, and whenever they stop, the frames travel inside adb. DirectAudioLink is the Mac's side.
 */
final class DirectAudio implements AutoCloseable {
    private static final int KEY_BYTE_COUNT = 32;
    private static final int COUNTER_BYTE_COUNT = 8;
    private static final int NONCE_BYTE_COUNT = 12;
    private static final int TAG_BIT_COUNT = 128;
    private static final int PACKET_BYTE_LIMIT = 2048;
    // The first byte of each nonce, so that the two directions never share one.
    private static final byte FROM_PHONE = 1;
    private static final byte FROM_MAC = 2;
    // DSCP "expedited forwarding", which marks voice: Wi-Fi sends it ahead of other traffic.
    private static final int VOICE_TRAFFIC_CLASS = 0xb8;
    // Longer than the pauses that the phone's Wi-Fi takes, which adb would not get past either.
    private static final long HEARD_NANOS = 2_000_000_000L;

    private final DatagramSocket socket;
    private final InetAddress address;
    private final SecretKeySpec key;
    private final Consumer<byte[]> onUplinkFrame;
    private long sentPacketCount;
    private volatile SocketAddress macAddress;
    private volatile long heardNanos;
    private volatile long macHeardNanos;
    private volatile int receivedFrameCount;
    private volatile int lostPacketCount;
    private volatile long longestGapNanos;
    private int sentFrameCount;

    private DirectAudio(DatagramSocket socket, InetAddress address, byte[] key, Consumer<byte[]> onUplinkFrame) {
        this.socket = socket;
        this.address = address;
        this.key = new SecretKeySpec(key, "AES");
        this.onUplinkFrame = onUplinkFrame;
        long longAgoNanos = System.nanoTime() - 2 * HEARD_NANOS;
        this.heardNanos = longAgoNanos;
        this.macHeardNanos = longAgoNanos;
    }

    /** Opens a port for one call's frames, or returns null when the phone is on no Wi-Fi or refuses: adb carries the call then. */
    static DirectAudio open(Consumer<byte[]> onUplinkFrame) {
        DatagramSocket socket = null;
        try {
            InetAddress address = wifiAddress();
            if (address == null) {
                log("The phone has no Wi-Fi address: the call's sound travels inside adb.");
                return null;
            }
            byte[] key = new byte[KEY_BYTE_COUNT];
            new SecureRandom().nextBytes(key);
            socket = new DatagramSocket(0, address);
            socket.setTrafficClass(VOICE_TRAFFIC_CLASS);
            DirectAudio directAudio = new DirectAudio(socket, address, key, onUplinkFrame);
            new Thread(directAudio::receive, "direct audio").start();
            return directAudio;
        } catch (IOException | RuntimeException e) {
            log("Could not open a direct path for the call's sound, it travels inside adb: " + describe(e));
            if (socket != null) {
                socket.close();
            }
            return null;
        }
    }

    private static InetAddress wifiAddress() throws IOException {
        for (NetworkInterface networkInterface : Collections.list(NetworkInterface.getNetworkInterfaces())) {
            if (!networkInterface.getName().startsWith("wlan") || !networkInterface.isUp()) {
                continue;
            }
            for (InetAddress address : Collections.list(networkInterface.getInetAddresses())) {
                if (address instanceof Inet4Address) {
                    return address;
                }
            }
        }
        return null;
    }

    /** What the Mac needs to join, as the body of a direct audio message: the port, the key, then the address in text. */
    byte[] offer() {
        ByteArrayOutputStream body = new ByteArrayOutputStream();
        body.write(socket.getLocalPort() >> 8);
        body.write(socket.getLocalPort());
        body.write(key.getEncoded(), 0, KEY_BYTE_COUNT);
        byte[] addressText = address.getHostAddress().getBytes(StandardCharsets.UTF_8);
        body.write(addressText, 0, addressText.length);
        return body.toByteArray();
    }

    /**
     * Sends one frame of the far end's voice, and says whether it did. When it did not, the frame
     * belongs on adb: the Mac has not said lately that datagrams reach it, and gets an empty one to answer.
     */
    boolean send(byte[] frame, int byteCount) {
        SocketAddress macAddress = this.macAddress;
        if (macAddress == null) {
            return false;
        }
        long nowNanos = System.nanoTime();
        boolean direct = nowNanos - macHeardNanos < HEARD_NANOS;
        byte[] plain = new byte[1 + (direct ? byteCount : 0)];
        plain[0] = (byte) (nowNanos - heardNanos < HEARD_NANOS ? 1 : 0);
        System.arraycopy(frame, 0, plain, 1, plain.length - 1);
        try {
            long counter = ++sentPacketCount;
            byte[] sealed = cipher(Cipher.ENCRYPT_MODE, FROM_PHONE, counter).doFinal(plain);
            byte[] packet = ByteBuffer.allocate(COUNTER_BYTE_COUNT + sealed.length).putLong(counter).put(sealed).array();
            socket.send(new DatagramPacket(packet, packet.length, macAddress));
        } catch (IOException | GeneralSecurityException e) {
            // As when Wi-Fi is gone for a moment. The Mac's silence is what moves the call to adb.
            return false;
        }
        sentFrameCount += direct ? 1 : 0;
        return direct;
    }

    // Reads the Mac's datagrams until the socket closes. One that the key does not open is not the Mac's.
    private void receive() {
        byte[] bytes = new byte[PACKET_BYTE_LIMIT];
        long lastCounter = 0;
        while (!socket.isClosed()) {
            DatagramPacket packet = new DatagramPacket(bytes, bytes.length);
            try {
                socket.receive(packet);
            } catch (IOException e) {
                if (!socket.isClosed()) {
                    log("Reading the call's direct path ended: " + describe(e));
                }
                return;
            }
            if (packet.getLength() <= COUNTER_BYTE_COUNT) {
                continue;
            }
            long counter = ByteBuffer.wrap(bytes).getLong();
            // One that comes again, or after a later one, is of no use to a call.
            if (counter <= lastCounter) {
                continue;
            }
            byte[] plain;
            try {
                plain = cipher(Cipher.DECRYPT_MODE, FROM_MAC, counter)
                        .doFinal(bytes, COUNTER_BYTE_COUNT, packet.getLength() - COUNTER_BYTE_COUNT);
            } catch (GeneralSecurityException e) {
                continue;
            }
            if (plain.length == 0) {
                continue;
            }
            lostPacketCount += (int) (counter - lastCounter - 1);
            lastCounter = counter;
            long nowNanos = System.nanoTime();
            if (macAddress != null) {
                longestGapNanos = Math.max(longestGapNanos, nowNanos - heardNanos);
            }
            macAddress = packet.getSocketAddress();
            heardNanos = nowNanos;
            if (plain[0] != 0) {
                macHeardNanos = nowNanos;
            }
            if (plain.length == 1 + CallAudio.FRAME_BYTES) {
                byte[] frame = new byte[CallAudio.FRAME_BYTES];
                System.arraycopy(plain, 1, frame, 0, frame.length);
                receivedFrameCount++;
                onUplinkFrame.accept(frame);
            }
        }
    }

    private Cipher cipher(int mode, byte direction, long counter) throws GeneralSecurityException {
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        byte[] nonce = ByteBuffer.allocate(NONCE_BYTE_COUNT).put(direction).putLong(NONCE_BYTE_COUNT - COUNTER_BYTE_COUNT, counter).array();
        cipher.init(mode, key, new GCMParameterSpec(TAG_BIT_COUNT, nonce));
        return cipher;
    }

    /** How the frames travelled since the last report, for the call's log. */
    String report() {
        String report = "Direct path: " + sentFrameCount + " of the far end's frames sent, " + receivedFrameCount
                + " of the Mac's received, " + lostPacketCount + " lost on the way, "
                + longestGapNanos / 1_000_000 + " ms at most between two.";
        sentFrameCount = 0;
        // A frame that arrives between the lines above and below goes uncounted, which a log can bear.
        receivedFrameCount = 0;
        lostPacketCount = 0;
        longestGapNanos = 0;
        return report;
    }

    @Override
    public void close() {
        socket.close();
    }
}
