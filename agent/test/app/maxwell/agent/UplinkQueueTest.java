package app.maxwell.agent;

/** UplinkQueueTest checks UplinkQueue on the machine that builds the agent, which has no test library. */
final class UplinkQueueTest {
    private static final int WINDOW_FRAME_COUNT = 250;

    public static void main(String[] arguments) {
        waitsForThreeFramesOnceItRanDry();
        dropsTheOldestFramesOfABurstItCannotHold();
        leavesOutPausesWhenItsReserveIsLongerThanTheGaps();
        keepsPausesWhenTheGapsNeedItsReserve();
        leavesOutPausesOfANoisyRoom();
        leavesTheFrameBeforeAWord();
        neverLeavesOutSpeech();
        startsEachCallAfresh();
        System.out.println("UplinkQueueTest passed");
    }

    private static void waitsForThreeFramesOnceItRanDry() {
        UplinkQueue queue = new UplinkQueue();
        for (int number = 1; number <= 2; number++) {
            queue.add(speech(number));
            check("nothing to play before the third frame", 0, playedNumber(queue));
        }
        queue.add(speech(3));
        for (int number = 1; number <= 3; number++) {
            check("the frame played, in order", number, playedNumber(queue));
        }
        check("nothing to play once dry", 0, playedNumber(queue));
        queue.add(speech(4));
        check("nothing to play while it fills again", 0, playedNumber(queue));
    }

    private static void dropsTheOldestFramesOfABurstItCannotHold() {
        UplinkQueue queue = new UplinkQueue();
        for (int number = 1; number <= 14; number++) {
            queue.add(speech(number));
        }
        for (int number = 3; number <= 14; number++) {
            check("the frame played after a burst of 14", number, playedNumber(queue));
        }
        check("nothing to play after the burst", 0, playedNumber(queue));
        checkReport(queue, "1 had nothing from the Mac, 2 of the Mac's came too many at once and were dropped, 0 in a pause");
    }

    private static void leavesOutPausesWhenItsReserveIsLongerThanTheGaps() {
        UplinkQueue queue = queueAfterAWindow(8);
        // Six more than the two it spares. It plays a frame for each that comes, and leaves out one more.
        for (int count = 0; count < 20; count++) {
            queue.add(pause());
            check("a pause is played", true, queue.take() != null);
        }
        checkReport(queue, "0 had nothing from the Mac, 0 of the Mac's came too many at once and were dropped, 5 in a pause");
    }

    private static void keepsPausesWhenTheGapsNeedItsReserve() {
        UplinkQueue queue = queueAfterAWindow(3);
        for (int count = 0; count < 5; count++) {
            queue.add(pause());
        }
        // The queue came down to three frames in the window, one more than it spares, so one pause goes and no more.
        for (int count = 0; count < 6; count++) {
            check("a pause is played", true, queue.take() != null);
        }
        checkReport(queue, "0 had nothing from the Mac, 0 of the Mac's came too many at once and were dropped, 1 in a pause");
    }

    private static void leavesOutPausesOfANoisyRoom() {
        UplinkQueue queue = queueAfterAWindow(8);
        for (int count = 0; count < 20; count++) {
            queue.add(noise(400));
            check("a pause is played", true, queue.take() != null);
        }
        checkReport(queue, "0 had nothing from the Mac, 0 of the Mac's came too many at once and were dropped, 5 in a pause");
    }

    private static void leavesTheFrameBeforeAWord() {
        UplinkQueue queue = queueAfterAWindow(8);
        for (int count = 0; count < 20; count++) {
            queue.add(count % 2 == 0 ? pause() : speech(1));
            check("a frame is played", true, queue.take() != null);
        }
        checkReport(queue, "0 had nothing from the Mac, 0 of the Mac's came too many at once and were dropped, 0 in a pause");
    }

    private static void neverLeavesOutSpeech() {
        UplinkQueue queue = queueAfterAWindow(8);
        for (int count = 0; count < 100; count++) {
            queue.add(speech(1));
            check("speech is played", 1, playedNumber(queue));
        }
        checkReport(queue, "0 had nothing from the Mac, 0 of the Mac's came too many at once and were dropped, 0 in a pause");
    }

    private static void startsEachCallAfresh() {
        UplinkQueue queue = queueAfterAWindow(8);
        queue.clear();
        checkReport(queue, "0 had nothing from the Mac, 0 of the Mac's came too many at once and were dropped, 0 in a pause");
        queue.add(pause());
        queue.add(pause());
        check("nothing of the last call is played, and it fills again", true, queue.take() == null);
        for (int count = 0; count < 6; count++) {
            queue.add(pause());
        }
        for (int count = 0; count < 8; count++) {
            check("every pause of the new call is played", true, queue.take() != null);
        }
        check("nothing is left", true, queue.take() == null);
    }

    /** A queue that held this many frames at each frame played, for a whole window, with its report started over. */
    private static UplinkQueue queueAfterAWindow(int heldFrameCount) {
        UplinkQueue queue = new UplinkQueue();
        for (int count = 1; count < heldFrameCount; count++) {
            queue.add(speech(1));
        }
        for (int count = 0; count < WINDOW_FRAME_COUNT; count++) {
            queue.add(speech(1));
            queue.take();
        }
        queue.report();
        return queue;
    }

    /** A frame as loud as speech. It carries a number, which tells it from the others. */
    private static byte[] speech(int number) {
        byte[] frame = pause();
        for (int byteIndex = 0; byteIndex < frame.length; byteIndex += 2) {
            // Little-endian: this is 4096 above or below the number.
            frame[byteIndex] = (byte) number;
            frame[byteIndex + 1] = (byte) (byteIndex % 4 == 0 ? 0x10 : 0xf0);
        }
        return frame;
    }

    /** A frame of a pause, with the little noise that is left in a quiet room. */
    private static byte[] pause() {
        return noise(100);
    }

    /** A frame that holds this level below zero in every sample. */
    private static byte[] noise(int level) {
        byte[] frame = new byte[CallAudio.FRAME_BYTES];
        for (int byteIndex = 0; byteIndex < frame.length; byteIndex += 2) {
            frame[byteIndex] = (byte) -level;
            frame[byteIndex + 1] = (byte) (-level >> 8);
        }
        return frame;
    }

    private static int playedNumber(UplinkQueue queue) {
        byte[] frame = queue.take();
        return frame == null ? 0 : frame[0];
    }

    private static void checkReport(UplinkQueue queue, String expectedStart) {
        String report = queue.report();
        check("the report \"" + report + "\"", true, report.startsWith(expectedStart));
    }

    private static void check(String what, Object expected, Object actual) {
        if (!expected.equals(actual)) {
            throw new AssertionError(what + ": expected " + expected + ", got " + actual);
        }
    }
}
