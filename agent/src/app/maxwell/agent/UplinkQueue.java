package app.maxwell.agent;

import java.util.ArrayDeque;

/**
 * UplinkQueue holds the owner's voice from the Mac until the call plays it. Wi-Fi delivers frames
 * in bursts, with gaps of up to 150 ms between them even in a good call, and a gap longer than
 * what waits here is a hole in the owner's voice (KFIRS-1100). So a burst is kept whole, which
 * builds a reserve as long as the gaps are. The reserve is delay, so once the gaps get shorter it
 * shrinks by leaving out frames of the owner's pauses. adb's reader and the direct path fill it,
 * each on its own thread, and the call's loop takes from it.
 */
final class UplinkQueue {
    private static final int FRAME_COUNT_LIMIT = 12;
    // After the queue ran dry it fills to this before it is played again, the cushion for the next gap.
    private static final int REFILL_FRAME_COUNT = 3;
    // A reserve that never fell below this for a whole window is longer than the gaps need.
    private static final int SPARE_FRAME_COUNT = 2;
    private static final int WINDOW_FRAME_COUNT = 250;
    // A pause is never silent: a third of the room's noise comes through the voice isolation. It is told by
    // being far quieter, 18 dB, than the loudest the owner lately was. Below the level a frame is one in any room.
    private static final int PAUSE_RATIO = 8;
    private static final int PAUSE_LEVEL = 200;
    // How much of the loudest level is left a frame later: half of it after 14 seconds, as when the owner leans back.
    private static final double LOUDEST_LEVEL_DECAY = 0.999;

    private final ArrayDeque<byte[]> frames = new ArrayDeque<>();
    private boolean refilling = true;
    private int windowFrameCount;
    private int lowestFrameCount = Integer.MAX_VALUE;
    private int surplusFrameCount;
    private double loudestLevel;
    private int waitingFrameCountSum;
    private int takenCount;
    private int emptyCount;
    private int overflowFrameCount;
    private int skippedPauseCount;

    /** Adds a frame that arrived. When the queue is full the oldest one goes, for more would be delay. */
    synchronized void add(byte[] frame) {
        if (frames.size() == FRAME_COUNT_LIMIT) {
            frames.poll();
            overflowFrameCount++;
        }
        frames.add(frame);
    }

    /** The next frame to play, or null when none is ready: the call then gets silence. */
    synchronized byte[] take() {
        takenCount++;
        waitingFrameCountSum += frames.size();
        refilling = frames.isEmpty() || (refilling && frames.size() < REFILL_FRAME_COUNT);
        measureReserve(refilling ? 0 : frames.size());
        if (refilling) {
            emptyCount++;
            return null;
        }
        byte[] frame = frames.poll();
        loudestLevel = Math.max(level(frame), loudestLevel * LOUDEST_LEVEL_DECAY);
        // Both frames around the cut are of the pause, so it never touches the start or the end of a word.
        if (surplusFrameCount > 0 && frames.size() > SPARE_FRAME_COUNT && isPause(frame) && isPause(frames.peek())) {
            surplusFrameCount--;
            skippedPauseCount++;
            frame = frames.poll();
        }
        return frame;
    }

    private void measureReserve(int frameCount) {
        lowestFrameCount = Math.min(lowestFrameCount, frameCount);
        if (++windowFrameCount == WINDOW_FRAME_COUNT) {
            surplusFrameCount = Math.max(lowestFrameCount - SPARE_FRAME_COUNT, 0);
            lowestFrameCount = Integer.MAX_VALUE;
            windowFrameCount = 0;
        }
    }

    private boolean isPause(byte[] frame) {
        return level(frame) <= Math.max(PAUSE_LEVEL, loudestLevel / PAUSE_RATIO);
    }

    /** The loudest sample of a frame. */
    private static int level(byte[] frame) {
        int level = 0;
        for (int byteIndex = 0; byteIndex + 1 < frame.length; byteIndex += 2) {
            level = Math.max(level, Math.abs((frame[byteIndex + 1] << 8) | (frame[byteIndex] & 0xff)));
        }
        return level;
    }

    /** Starts over, as when a call starts: neither the frames nor the gaps of the last call say anything of this one. */
    synchronized void clear() {
        frames.clear();
        refilling = true;
        windowFrameCount = 0;
        lowestFrameCount = Integer.MAX_VALUE;
        surplusFrameCount = 0;
        loudestLevel = 0;
        startReport();
    }

    /** How the frames fared since the last report, for the call's log. */
    synchronized String report() {
        String report = emptyCount + " had nothing from the Mac, " + overflowFrameCount + " of the Mac's came too many at once and were dropped, "
                + skippedPauseCount + " in a pause were left out to shorten the delay, "
                + waitingFrameCountSum * CallAudio.FRAME_MILLIS / Math.max(takenCount, 1) + " ms waited at the agent on average";
        startReport();
        return report;
    }

    private void startReport() {
        takenCount = 0;
        waitingFrameCountSum = 0;
        emptyCount = 0;
        overflowFrameCount = 0;
        skippedPauseCount = 0;
    }
}
