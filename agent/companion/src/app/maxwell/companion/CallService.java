package app.maxwell.companion;

import android.net.Credentials;
import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.os.Process;
import android.telecom.Call;
import android.telecom.InCallService;
import android.util.Log;

import java.io.IOException;

/**
 * CallService is Maxwell's foothold inside the phone's calls. Android lets only an in-call
 * service act on a call itself, such as sending a keypad key to the line, which the agent
 * cannot do as the shell user. Telecom binds this service while the phone has a call, and it
 * then takes requests from the agent over a local socket, from the shell user alone.
 */
public final class CallService extends InCallService {
    private static final String TAG = "MaxwellCompanion";
    private static final String SOCKET_NAME = "maxwell-companion";
    private static final int KEY_TONE_MILLIS = 200;
    private static final int ANSWER_SENT = 1;
    private static final int ANSWER_NO_ACTIVE_CALL = 0;

    private volatile LocalServerSocket server;

    @Override
    public void onCreate() {
        super.onCreate();
        try {
            LocalServerSocket server = new LocalServerSocket(SOCKET_NAME);
            this.server = server;
            new Thread(() -> serve(server), "agent requests").start();
        } catch (IOException e) {
            Log.e(TAG, "Could not listen for the agent.", e);
        }
    }

    @Override
    public void onDestroy() {
        LocalServerSocket server = this.server;
        this.server = null;
        if (server != null) {
            try {
                server.close();
            } catch (IOException e) {
                Log.w(TAG, "Closing the agent's socket failed.", e);
            }
        }
        super.onDestroy();
    }

    private void serve(LocalServerSocket server) {
        while (this.server == server) {
            try (LocalSocket socket = server.accept()) {
                Credentials peer = socket.getPeerCredentials();
                if (peer.getUid() != Process.SHELL_UID) {
                    Log.w(TAG, "Refused a connection that is not the shell user's.");
                    continue;
                }
                int key = socket.getInputStream().read();
                if (key >= 0) {
                    socket.getOutputStream().write(sendKey((char) key) ? ANSWER_SENT : ANSWER_NO_ACTIVE_CALL);
                }
            } catch (IOException e) {
                if (this.server == server) {
                    Log.w(TAG, "A request from the agent failed.", e);
                }
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                return;
            }
        }
    }

    // Which key is never logged: keys spell PINs and account numbers.
    private boolean sendKey(char key) throws InterruptedException {
        for (Call call : getCalls()) {
            if (call.getDetails().getState() == Call.STATE_ACTIVE) {
                call.playDtmfTone(key);
                Thread.sleep(KEY_TONE_MILLIS);
                call.stopDtmfTone();
                return true;
            }
        }
        return false;
    }
}
