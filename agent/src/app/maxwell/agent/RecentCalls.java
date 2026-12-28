package app.maxwell.agent;

import static app.maxwell.agent.ShellEnvironment.describe;
import static app.maxwell.agent.ShellEnvironment.log;

import java.io.BufferedReader;
import java.io.ByteArrayOutputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * RecentCalls sends the newest entries of the phone's call log to the Mac, one message for each
 * call, so the owner can see there who called and call back. It reads them with Android's
 * `content` command, as Contacts does and for the same reason. The agent runs it when the Mac asks.
 */
final class RecentCalls {
    private static final int KIND_OTHER = 0;
    // The last of the call log's types that the Mac knows: incoming, outgoing, missed, voicemail,
    // rejected, blocked, answered on another device.
    private static final int KIND_LAST_KNOWN = 7;
    private static final int NUMBER_MAX_BYTES = 255;

    // One row as `content query` prints it, with the projection below. The number comes last
    // because it is the one field whose text the phone does not choose.
    private static final Pattern ROW =
            Pattern.compile("^Row: \\d+ type=(\\d+), date=(\\d+), duration=(\\d+|NULL), number=(.*)$");
    private static final String[] QUERY = {
            "content", "query", "--uri", "content://call_log/calls?limit=50",
            "--projection", "type:date:duration:number", "--sort", "date DESC",
    };

    private RecentCalls() {
    }

    /**
     * Writes the newest calls to the Mac, newest first, then the message that ends the list. One
     * list at a time. A row that cannot be read is left out, and a list whose query failed is not
     * sent at all, as with contacts.
     */
    static synchronized void send(DataOutputStream output) throws IOException {
        List<byte[]> callBodies = new ArrayList<>();
        try {
            Process query = new ProcessBuilder(QUERY).redirectErrorStream(true).start();
            try (BufferedReader rows = new BufferedReader(
                    new InputStreamReader(query.getInputStream(), StandardCharsets.UTF_8))) {
                for (String row = rows.readLine(); row != null; row = rows.readLine()) {
                    Matcher fields = ROW.matcher(row);
                    byte[] callBody = fields.matches()
                            ? callBody(fields.group(1), fields.group(2), fields.group(3), fields.group(4)) : null;
                    if (callBody != null) {
                        callBodies.add(callBody);
                    }
                }
            }
            int exitCode = query.waitFor();
            if (exitCode != 0) {
                log("Reading the call log ended with exit code " + exitCode + ": none sent.");
                return;
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return;
        } catch (IOException | RuntimeException e) {
            log("Could not read the call log, so none sent: " + describe(e));
            return;
        }
        for (byte[] callBody : callBodies) {
            Wire.write(output, Wire.TYPE_CALL_RECORD, callBody, callBody.length);
        }
        Wire.write(output, Wire.TYPE_CALL_RECORDS_END, new byte[0], 0);
        log("Sent " + callBodies.size() + " recent calls to the Mac.");
    }

    // The body of one call message: its kind, when it started in milliseconds, how long it lasted
    // in seconds, then the number, which is empty for a caller who withheld it.
    private static byte[] callBody(String typeText, String dateText, String durationText, String numberText) {
        int type;
        long dateMillis;
        long durationSeconds;
        try {
            type = Integer.parseInt(typeText);
            dateMillis = Long.parseLong(dateText);
            durationSeconds = "NULL".equals(durationText) ? 0 : Long.parseLong(durationText);
        } catch (NumberFormatException e) {
            // Digits too many for a number: this row is left out, and the others still go.
            return null;
        }
        // The call log holds no number, or a negative code, for a caller who withheld it.
        boolean numberWithheld = "NULL".equals(numberText) || numberText.startsWith("-");
        byte[] number = numberWithheld ? new byte[0] : numberText.getBytes(StandardCharsets.UTF_8);
        if (number.length > NUMBER_MAX_BYTES) {
            return null;
        }
        ByteArrayOutputStream body = new ByteArrayOutputStream();
        body.write(type <= KIND_LAST_KNOWN ? type : KIND_OTHER);
        for (int shift = 56; shift >= 0; shift -= 8) {
            body.write((int) (dateMillis >>> shift));
        }
        for (int shift = 24; shift >= 0; shift -= 8) {
            body.write((int) (Math.min(durationSeconds, Integer.MAX_VALUE) >>> shift));
        }
        body.write(number, 0, number.length);
        return body.toByteArray();
    }
}
