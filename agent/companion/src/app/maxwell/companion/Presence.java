package app.maxwell.companion;

import android.app.KeyguardManager;
import android.bluetooth.BluetoothManager;
import android.bluetooth.le.AdvertiseCallback;
import android.bluetooth.le.AdvertiseData;
import android.bluetooth.le.AdvertiseSettings;
import android.bluetooth.le.BluetoothLeAdvertiser;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.SharedPreferences;
import android.hardware.Sensor;
import android.hardware.SensorEvent;
import android.hardware.SensorEventListener;
import android.hardware.SensorManager;
import android.os.Handler;
import android.os.Looper;
import android.os.ParcelUuid;
import android.os.PowerManager;
import android.util.Log;

import org.json.JSONException;
import org.json.JSONObject;

import java.security.SecureRandom;
import java.util.ArrayDeque;

/**
 * Presence tells the Mac where the owner is, so that notifications and calls go where the
 * owner is: whether the phone's screen is on and unlocked, whether the owner walks, and a small
 * Bluetooth signal whose strength the Mac measures to know how far the phone is. The signal
 * carries a random number of this phone's, which reaches the Mac only over the agent.
 */
final class Presence {
    private static final String TAG = "MaxwellPresence";
    /** Maxwell's Bluetooth service, which the Mac looks for. The Mac's NearbyPhone holds the same. */
    static final ParcelUuid BEACON_SERVICE = ParcelUuid.fromString("6d617877-656c-4c00-8000-00805f9b34fb");
    private static final int BEACON_ID_BYTE_COUNT = 8;
    private static final long WALKING_WINDOW_MILLIS = 20_000;
    private static final int WALKING_STEP_COUNT = 10;
    private static final long WALKING_CHECK_MILLIS = 5_000;

    private static Context context;
    private static Handler handler;
    private static String beaconID;
    private static final ArrayDeque<Long> stepTimes = new ArrayDeque<>();
    private static JSONObject lastEvent;
    private static BroadcastReceiver screenReceiver;
    private static SensorEventListener stepListener;
    private static BluetoothLeAdvertiser advertiser;
    private static final AdvertiseCallback advertiseCallback = new AdvertiseCallback() {
        @Override
        public void onStartFailure(int errorCode) {
            Log.w(TAG, "The Bluetooth signal did not start: error " + errorCode);
        }
    };
    private static final Runnable walkingCheck = new Runnable() {
        @Override
        public void run() {
            report();
            handler.postDelayed(this, WALKING_CHECK_MILLIS);
        }
    };

    private Presence() {
    }

    static synchronized void start(Context listenerContext) {
        if (context != null) {
            return;
        }
        context = listenerContext.getApplicationContext();
        handler = new Handler(Looper.getMainLooper());
        beaconID = beaconID(context);
        screenReceiver = new BroadcastReceiver() {
            @Override
            public void onReceive(Context receiverContext, Intent intent) {
                report();
            }
        };
        IntentFilter screenFilter = new IntentFilter(Intent.ACTION_SCREEN_ON);
        screenFilter.addAction(Intent.ACTION_SCREEN_OFF);
        screenFilter.addAction(Intent.ACTION_USER_PRESENT);
        context.registerReceiver(screenReceiver, screenFilter, Context.RECEIVER_NOT_EXPORTED);
        startSteps();
        startBeacon();
        handler.post(walkingCheck);
    }

    static synchronized void stop() {
        if (context == null) {
            return;
        }
        handler.removeCallbacks(walkingCheck);
        context.unregisterReceiver(screenReceiver);
        if (stepListener != null) {
            context.getSystemService(SensorManager.class).unregisterListener(stepListener);
        }
        if (advertiser != null) {
            try {
                advertiser.stopAdvertising(advertiseCallback);
            } catch (SecurityException e) {
                Log.w(TAG, "Could not stop the Bluetooth signal: " + e);
            }
        }
        context = null;
        lastEvent = null;
    }

    /** Queues where the owner is now, for a Mac that just connected. */
    static synchronized void resend() {
        lastEvent = null;
        if (context != null) {
            report();
        }
    }

    private static void startSteps() {
        SensorManager sensorManager = context.getSystemService(SensorManager.class);
        Sensor stepDetector = sensorManager.getDefaultSensor(Sensor.TYPE_STEP_DETECTOR);
        if (stepDetector == null) {
            Log.w(TAG, "The phone has no step detector: walking is not known.");
            return;
        }
        stepListener = new SensorEventListener() {
            @Override
            public void onSensorChanged(SensorEvent event) {
                synchronized (Presence.class) {
                    stepTimes.addLast(System.currentTimeMillis());
                }
            }

            @Override
            public void onAccuracyChanged(Sensor sensor, int accuracy) {
            }
        };
        try {
            if (!sensorManager.registerListener(stepListener, stepDetector, SensorManager.SENSOR_DELAY_NORMAL)) {
                Log.w(TAG, "Android refused the step detector: walking is not known.");
            }
        } catch (SecurityException e) {
            Log.w(TAG, "Android refused the step detector: " + e);
        }
    }

    private static void startBeacon() {
        try {
            BluetoothManager bluetoothManager = context.getSystemService(BluetoothManager.class);
            advertiser = bluetoothManager.getAdapter() == null ? null : bluetoothManager.getAdapter().getBluetoothLeAdvertiser();
            if (advertiser == null) {
                Log.w(TAG, "Bluetooth is off or has no signal to send: the Mac cannot tell how far the phone is.");
                return;
            }
            AdvertiseSettings settings = new AdvertiseSettings.Builder()
                    .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_POWER)
                    .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM)
                    .setConnectable(false)
                    .build();
            AdvertiseData data = new AdvertiseData.Builder()
                    // Service data alone: with the service's list too, the signal would outgrow its 31 bytes.
                    .addServiceData(BEACON_SERVICE, hexBytes(beaconID))
                    .build();
            advertiser.startAdvertising(settings, data, advertiseCallback);
        } catch (SecurityException | IllegalStateException e) {
            Log.w(TAG, "Could not send the Bluetooth signal: " + e);
        }
    }

    private static synchronized void report() {
        if (context == null) {
            return;
        }
        long now = System.currentTimeMillis();
        while (!stepTimes.isEmpty() && now - stepTimes.peekFirst() > WALKING_WINDOW_MILLIS) {
            stepTimes.removeFirst();
        }
        try {
            JSONObject event = new JSONObject()
                    .put("event", "presence")
                    .put("screenOn", context.getSystemService(PowerManager.class).isInteractive())
                    .put("unlocked", !context.getSystemService(KeyguardManager.class).isKeyguardLocked())
                    .put("walking", stepListener != null && stepTimes.size() >= WALKING_STEP_COUNT)
                    .put("beacon", beaconID);
            if (lastEvent == null || !lastEvent.toString().equals(event.toString())) {
                lastEvent = event;
                NotificationEvents.add(event);
            }
        } catch (JSONException e) {
            throw new IllegalStateException(e);
        }
    }

    // Made once and kept, so that the Mac recognises this phone's signal after a restart.
    private static String beaconID(Context context) {
        SharedPreferences preferences = context.getSharedPreferences("presence", Context.MODE_PRIVATE);
        String id = preferences.getString("beaconID", null);
        if (id == null) {
            byte[] bytes = new byte[BEACON_ID_BYTE_COUNT];
            new SecureRandom().nextBytes(bytes);
            StringBuilder hex = new StringBuilder();
            for (byte b : bytes) {
                hex.append(String.format("%02x", b));
            }
            id = hex.toString();
            preferences.edit().putString("beaconID", id).apply();
        }
        return id;
    }

    private static byte[] hexBytes(String hex) {
        byte[] bytes = new byte[hex.length() / 2];
        for (int i = 0; i < bytes.length; i++) {
            bytes[i] = (byte) Integer.parseInt(hex.substring(2 * i, 2 * i + 2), 16);
        }
        return bytes;
    }
}
