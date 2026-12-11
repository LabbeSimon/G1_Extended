package fr.simonlabbe.wake_word_microphone;

import android.Manifest;
import android.app.ActivityManager;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;

/**
 * Starts, stops and describes {@link MicrophoneService} from any Flutter
 * engine of the app.
 *
 * <p>{@code start} answers what happened rather than throwing, because each
 * refusal has a different remedy: "notVisible" (Android allows the start
 * only while the app is on screen: open it), "noPermission" (RECORD_AUDIO
 * not granted), "refused" (Android said no anyway), "started".
 */
public class WakeWordMicrophonePlugin
        implements FlutterPlugin, MethodChannel.MethodCallHandler, MicrophoneService.Listener {

    private static final String TAG = "WakeWordMicrophone";

    /** Shared with lib/services/wake_word_microphone.dart. */
    private static final String CHANNEL = "fr.simonlabbe.g1extended/wake_word_microphone";

    private MethodChannel channel;
    private Context context;
    private final Handler main = new Handler(Looper.getMainLooper());

    @Override
    public void onAttachedToEngine(FlutterPluginBinding binding) {
        context = binding.getApplicationContext();
        channel = new MethodChannel(binding.getBinaryMessenger(), CHANNEL);
        channel.setMethodCallHandler(this);
        MicrophoneService.listeners.add(this);
    }

    @Override
    public void onDetachedFromEngine(FlutterPluginBinding binding) {
        MicrophoneService.listeners.remove(this);
        if (channel != null) channel.setMethodCallHandler(null);
        channel = null;
    }

    @Override
    public void onStopped(final String reason) {
        main.post(new Runnable() {
            @Override
            public void run() {
                MethodChannel current = channel;
                if (current != null) current.invokeMethod("stopped", reason);
            }
        });
    }

    @Override
    public void onMethodCall(MethodCall call, MethodChannel.Result result) {
        switch (call.method) {
            case "start":
                result.success(start(
                        call.<String>argument("title"),
                        call.<String>argument("text"),
                        call.<String>argument("stop")));
                break;
            case "stop":
                context.stopService(new Intent(context, MicrophoneService.class));
                result.success(null);
                break;
            case "update":
                MicrophoneService.update(context,
                        call.<String>argument("title"), call.<String>argument("text"));
                result.success(null);
                break;
            case "isRunning":
                result.success(MicrophoneService.running);
                break;
            case "isVisible":
                result.success(appIsVisible());
                break;
            default:
                result.notImplemented();
        }
    }

    private String start(String title, String text, String stop) {
        if (context.checkSelfPermission(Manifest.permission.RECORD_AUDIO)
                != PackageManager.PERMISSION_GRANTED) {
            return "noPermission";
        }
        if (MicrophoneService.running) {
            MicrophoneService.update(context, title, text);
            return "started";
        }
        // Checked here because Android 14 checks it too, by throwing inside
        // the service after the start was accepted.
        if (!appIsVisible()) return "notVisible";

        Intent intent = new Intent(context, MicrophoneService.class)
                .putExtra(MicrophoneService.EXTRA_TITLE, title)
                .putExtra(MicrophoneService.EXTRA_TEXT, text)
                .putExtra(MicrophoneService.EXTRA_STOP, stop);
        try {
            context.startForegroundService(intent);
            return "started";
        } catch (Exception e) {
            // ForegroundServiceStartNotAllowedException (Android 12+), an
            // IllegalStateException.
            Log.w(TAG, "Start refused", e);
            return "refused";
        }
    }

    /**
     * Whether an activity of the app is on screen: the moment Android lets
     * a microphone foreground service start. A foreground service alone
     * ranks the process 125, below what counts here.
     */
    private boolean appIsVisible() {
        ActivityManager.RunningAppProcessInfo info = new ActivityManager.RunningAppProcessInfo();
        ActivityManager.getMyMemoryState(info);
        return info.importance == ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND
                || info.importance == ActivityManager.RunningAppProcessInfo.IMPORTANCE_VISIBLE;
    }
}
