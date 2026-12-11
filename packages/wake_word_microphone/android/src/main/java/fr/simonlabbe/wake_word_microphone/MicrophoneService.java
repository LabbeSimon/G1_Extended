package fr.simonlabbe.wake_word_microphone;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.graphics.drawable.Icon;
import android.os.Build;
import android.os.IBinder;
import android.util.Log;

import java.util.concurrent.CopyOnWriteArraySet;

/**
 * A foreground service of type microphone, and nothing else.
 *
 * It records nothing itself. Android lets a process use the microphone from
 * the background only while one of its foreground services of type
 * microphone runs, and only if that service was started while the app was
 * on screen (Android 11 and later; from Android 14 the start itself throws
 * otherwise). The wake word's recogniser, in the background service's
 * Flutter engine, records through it: same process, so the same right.
 *
 * Not sticky: restarted by the system from the background it could not
 * enter the foreground anyway. After the process dies it stays stopped until
 * the app is opened again, and the wake word with it.
 */
public class MicrophoneService extends Service {

    private static final String TAG = "WakeWordMicrophone";

    static final String ACTION_STOP = "fr.simonlabbe.wake_word_microphone.STOP";
    static final String EXTRA_TITLE = "title";
    static final String EXTRA_TEXT = "text";
    static final String EXTRA_STOP = "stop";

    private static final String CHANNEL_ID = "wake_word";
    private static final int NOTIFICATION_ID = 4711;

    /** Whether the service is in the foreground right now. */
    static volatile boolean running = false;

    /** What the notification says, kept for an update to change one part. */
    private static String title = "G1 Extended";
    private static String text = "";
    private static String stopLabel = "Stop";

    /** Told when the service ends, and why: "user", "refused", "ended". */
    interface Listener {
        void onStopped(String reason);
    }

    static final CopyOnWriteArraySet<Listener> listeners = new CopyOnWriteArraySet<>();

    private boolean stopReported = false;

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent != null && ACTION_STOP.equals(intent.getAction())) {
            Log.i(TAG, "Stopped from the notification");
            end("user");
            return START_NOT_STICKY;
        }

        if (intent != null) {
            if (intent.hasExtra(EXTRA_TITLE)) title = intent.getStringExtra(EXTRA_TITLE);
            if (intent.hasExtra(EXTRA_TEXT)) text = intent.getStringExtra(EXTRA_TEXT);
            if (intent.hasExtra(EXTRA_STOP)) stopLabel = intent.getStringExtra(EXTRA_STOP);
        }

        try {
            Notification notification = build(this);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                startForeground(NOTIFICATION_ID, notification,
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE);
            } else {
                startForeground(NOTIFICATION_ID, notification);
            }
            running = true;
        } catch (Exception e) {
            // SecurityException on Android 14 when the app was not on screen
            // or has no RECORD_AUDIO; the plugin checks both first, so this
            // is the case nobody foresaw. Stopped at once rather than left
            // waiting for a startForeground that will not come.
            Log.w(TAG, "Could not enter the foreground", e);
            end("refused");
        }
        return START_NOT_STICKY;
    }

    @Override
    public void onDestroy() {
        running = false;
        report("ended");
        super.onDestroy();
    }

    private void end(String reason) {
        running = false;
        report(reason);
        try {
            stopForeground(STOP_FOREGROUND_REMOVE);
        } catch (Exception ignored) {
        }
        stopSelf();
    }

    private void report(String reason) {
        if (stopReported) return;
        stopReported = true;
        for (Listener listener : listeners) {
            try {
                listener.onStopped(reason);
            } catch (Exception e) {
                Log.w(TAG, "A listener failed", e);
            }
        }
    }

    /** Changes what the notification says, while the service runs. */
    static void update(Context context, String newTitle, String newText) {
        if (newTitle != null) title = newTitle;
        if (newText != null) text = newText;
        if (!running) return;
        NotificationManager manager =
                (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
        if (manager != null) manager.notify(NOTIFICATION_ID, build(context));
    }

    private static Notification build(Context context) {
        NotificationManager manager =
                (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
        if (manager != null && manager.getNotificationChannel(CHANNEL_ID) == null) {
            // Low: a status line, not an alert. Silent, no badge.
            NotificationChannel channel = new NotificationChannel(
                    CHANNEL_ID, "Wake word", NotificationManager.IMPORTANCE_LOW);
            channel.setDescription(
                    "Shown while the phone listens for the wake word with the app closed.");
            channel.setShowBadge(false);
            channel.setSound(null, null);
            channel.enableVibration(false);
            manager.createNotificationChannel(channel);
        }

        int icon = context.getResources().getIdentifier(
                "app_logo", "drawable", context.getPackageName());
        if (icon == 0) icon = android.R.drawable.ic_btn_speak_now;

        Intent stop = new Intent(context, MicrophoneService.class).setAction(ACTION_STOP);
        PendingIntent stopIntent = PendingIntent.getService(context, 1, stop,
                PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);

        Notification.Builder builder = new Notification.Builder(context, CHANNEL_ID)
                .setSmallIcon(icon)
                .setContentTitle(title)
                .setContentText(text)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .setCategory(Notification.CATEGORY_SERVICE)
                .addAction(new Notification.Action.Builder(
                        Icon.createWithResource(context, icon), stopLabel, stopIntent).build());

        Intent open = context.getPackageManager().getLaunchIntentForPackage(context.getPackageName());
        if (open != null) {
            builder.setContentIntent(PendingIntent.getActivity(context, 2, open,
                    PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT));
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE);
        }
        return builder.build();
    }
}
