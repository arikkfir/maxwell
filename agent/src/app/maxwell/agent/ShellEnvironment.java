package app.maxwell.agent;

import android.content.AttributionSource;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.ContextWrapper;
import android.media.AudioManager;
import android.os.Handler;
import android.os.Looper;
import android.telecom.TelecomManager;
import android.telephony.TelephonyManager;

import java.lang.reflect.Constructor;
import java.lang.reflect.Field;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;

/**
 * ShellEnvironment gives a program under app_process what an app gets from Android: a
 * context and system services. Such a program has no application, so it borrows the
 * system context and names the shell package as the caller, which is what the audio and
 * telephony servers expect of uid 2000. The agent's other classes use it.
 */
final class ShellEnvironment {
    static final String SHELL_PACKAGE = "com.android.shell";
    static final int SHELL_UID = 2000;

    private ShellEnvironment() {
    }

    static Context context() throws ReflectiveOperationException {
        if (Looper.getMainLooper() == null) {
            Looper.prepareMainLooper();
        }
        Class<?> activityThreadClass = Class.forName("android.app.ActivityThread");
        Object activityThread;
        try {
            activityThread = activityThreadClass.getMethod("systemMain").invoke(null);
        } catch (ReflectiveOperationException | RuntimeException e) {
            log("ActivityThread.systemMain failed (" + describe(e) + "), building one by hand.");
            Constructor<?> constructor = activityThreadClass.getDeclaredConstructor();
            constructor.setAccessible(true);
            activityThread = constructor.newInstance();
            Field current = activityThreadClass.getDeclaredField("sCurrentActivityThread");
            current.setAccessible(true);
            current.set(null, activityThread);
            Field systemThread = activityThreadClass.getDeclaredField("mSystemThread");
            systemThread.setAccessible(true);
            systemThread.setBoolean(activityThread, true);
        }
        try {
            // An app's process does this at its start. Without it the telephony registry has no
            // service manager, and nothing can listen for the phone's state.
            activityThreadClass.getMethod("initializeMainlineModules").invoke(null);
        } catch (ReflectiveOperationException | RuntimeException e) {
            log("Could not initialize the mainline modules, the caller's number may be missing: " + describe(e));
        }
        Context systemContext = (Context) activityThreadClass.getMethod("getSystemContext").invoke(activityThread);
        return new ShellContext(systemContext);
    }

    static AudioManager audioManager(Context context) {
        return service(AudioManager.class, Context.AUDIO_SERVICE, context);
    }

    static TelecomManager telecomManager(Context context) {
        return service(TelecomManager.class, Context.TELECOM_SERVICE, context);
    }

    static TelephonyManager telephonyManager(Context context) {
        return service(TelephonyManager.class, Context.TELEPHONY_SERVICE, context);
    }

    static ClipboardManager clipboardManager(Context context) {
        try {
            Constructor<ClipboardManager> constructor = ClipboardManager.class.getDeclaredConstructor(Context.class, Handler.class);
            constructor.setAccessible(true);
            return constructor.newInstance(context, new Handler(Looper.getMainLooper()));
        } catch (ReflectiveOperationException | RuntimeException e) {
            log("ClipboardManager(Context, Handler) is not available (" + describe(e) + "), using the system's.");
            return (ClipboardManager) context.getSystemService(Context.CLIPBOARD_SERVICE);
        }
    }

    // The registry would hand out a manager bound to the system context, whose package the servers refuse.
    private static <T> T service(Class<T> type, String name, Context context) {
        try {
            Constructor<T> constructor = type.getDeclaredConstructor(Context.class);
            constructor.setAccessible(true);
            return constructor.newInstance(context);
        } catch (ReflectiveOperationException | RuntimeException e) {
            log(type.getSimpleName() + "(Context) is not available (" + describe(e) + "), using the system's.");
            return type.cast(context.getSystemService(name));
        }
    }

    static Object invoke(Object target, String name, Class<?>[] parameterTypes, Object... arguments)
            throws ReflectiveOperationException {
        for (Class<?> type = target.getClass(); type != null; type = type.getSuperclass()) {
            try {
                Method method = type.getDeclaredMethod(name, parameterTypes);
                method.setAccessible(true);
                return method.invoke(target, arguments);
            } catch (NoSuchMethodException e) {
                // Not declared at this level: look in the superclass.
            }
        }
        throw new NoSuchMethodException(target.getClass().getName() + "." + name);
    }

    static String describe(Throwable t) {
        Throwable cause = t instanceof InvocationTargetException && t.getCause() != null ? t.getCause() : t;
        return cause.getClass().getName() + ": " + cause.getMessage();
    }

    static void log(String message) {
        System.out.println(new SimpleDateFormat("HH:mm:ss.SSS", Locale.US).format(new Date()) + "  " + message);
        System.out.flush();
    }

    private static final class ShellContext extends ContextWrapper {
        ShellContext(Context base) {
            super(base);
        }

        @Override
        public String getPackageName() {
            return SHELL_PACKAGE;
        }

        @Override
        public String getOpPackageName() {
            return SHELL_PACKAGE;
        }

        @Override
        public AttributionSource getAttributionSource() {
            return new AttributionSource.Builder(SHELL_UID).setPackageName(SHELL_PACKAGE).build();
        }

        @Override
        public int getDeviceId() {
            return Context.DEVICE_ID_DEFAULT;
        }

        @Override
        public Context getApplicationContext() {
            return this;
        }
    }
}
