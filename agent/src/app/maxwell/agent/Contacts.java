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
 * Contacts sends the phone's contacts that have a phone number to the Mac, one message for
 * each number, so the owner can pick whom to call there. It reads them with Android's
 * `content` command, which the shell user may run, because a program under app_process has
 * no content resolver of its own. The agent runs it when the Mac asks.
 */
final class Contacts {
    static final int LABEL_OTHER = 0;
    private static final int LABEL_LAST_KNOWN = 3;
    private static final int NUMBER_MAX_BYTES = 255;
    private static final int NAME_MAX_BYTES = 1024;

    // One row as `content query` prints it, with the projection below. The name comes last because
    // it is the one field that may hold a comma.
    private static final Pattern ROW = Pattern.compile("^Row: \\d+ data2=(\\d+|NULL), data1=(.*?), display_name=(.*)$");
    private static final String[] QUERY = {
            "content", "query", "--uri", "content://com.android.contacts/data/phones",
            "--projection", "data2:data1:display_name",
    };

    private Contacts() {
    }

    /**
     * Writes every contact's numbers to the Mac, then the message that ends the list. One list at a
     * time: a second request waits, so the Mac never receives two lists mixed. A list that could
     * not be read whole is not sent at all, so the Mac keeps the one it has.
     */
    static synchronized void send(DataOutputStream output) throws IOException {
        List<byte[]> contactBodies = new ArrayList<>();
        try {
            Process query = new ProcessBuilder(QUERY).redirectErrorStream(true).start();
            try (BufferedReader rows = new BufferedReader(
                    new InputStreamReader(query.getInputStream(), StandardCharsets.UTF_8))) {
                for (String row = rows.readLine(); row != null; row = rows.readLine()) {
                    Matcher fields = ROW.matcher(row);
                    byte[] contactBody = fields.matches()
                            ? contactBody(fields.group(1), fields.group(2), fields.group(3)) : null;
                    if (contactBody != null) {
                        contactBodies.add(contactBody);
                    }
                }
            }
            int exitCode = query.waitFor();
            if (exitCode != 0) {
                log("Reading the contacts ended with exit code " + exitCode + ": none sent.");
                return;
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return;
        } catch (IOException | RuntimeException e) {
            log("Could not read the contacts, so none sent: " + describe(e));
            return;
        }
        for (byte[] contactBody : contactBodies) {
            Wire.write(output, Wire.TYPE_CONTACT, contactBody, contactBody.length);
        }
        Wire.write(output, Wire.TYPE_CONTACTS_END, new byte[0], 0);
        log("Sent " + contactBodies.size() + " contact numbers to the Mac.");
    }

    // The body of one contact message, or null for a row that does not fit one.
    private static byte[] contactBody(String labelText, String numberText, String nameText) {
        byte[] number = numberText.getBytes(StandardCharsets.UTF_8);
        // `content query` prints NULL for a contact without a name.
        byte[] name = "NULL".equals(nameText) ? new byte[0] : nameText.getBytes(StandardCharsets.UTF_8);
        if (number.length == 0 || number.length > NUMBER_MAX_BYTES || name.length > NAME_MAX_BYTES) {
            return null;
        }
        int label = "NULL".equals(labelText) ? LABEL_OTHER : Integer.parseInt(labelText);
        ByteArrayOutputStream body = new ByteArrayOutputStream();
        body.write(label <= LABEL_LAST_KNOWN ? label : LABEL_OTHER);
        body.write(number.length);
        body.write(number, 0, number.length);
        body.write(name, 0, name.length);
        return body.toByteArray();
    }
}
