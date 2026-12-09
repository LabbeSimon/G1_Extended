package fr.simonlabbe.media_sessions;

import android.content.ComponentName;
import android.content.Context;
import android.media.AudioManager;
import android.media.MediaMetadata;
import android.media.session.MediaController;
import android.media.session.MediaSessionManager;
import android.media.session.PlaybackState;
import android.os.SystemClock;
import android.util.Log;
import android.view.KeyEvent;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * What the phone's players are playing, and a way to drive them.
 *
 * Android publishes every player's state as a media session: the same thing
 * the lock screen, a Bluetooth headset and Android Auto read. Going through it
 * works for Spotify without its SDK or an API key, and for any other player
 * the same way.
 *
 * Reading the sessions of other apps needs notification access, which this
 * app already asks for: the listener it declares is the key that unlocks
 * {@link MediaSessionManager#getActiveSessions}. Without that access the list
 * is refused, and the commands fall back to media keys, which need nothing.
 */
public class MediaSessionsPlugin implements FlutterPlugin, MethodChannel.MethodCallHandler {

    private static final String TAG = "MediaSessions";

    /** Shared with lib/services/media_sessions.dart. */
    private static final String CHANNEL = "fr.simonlabbe.g1extended/media_sessions";

    /**
     * The notification listener declared in the app's manifest, by the
     * notification_listener_service plugin. Named as a string so this plugin
     * does not depend on that one; getActiveSessions only checks that the
     * component is an enabled listener of this package.
     */
    private static final String LISTENER = "notification.listener.service.NotificationListener";

    private MethodChannel channel;
    private Context context;

    @Override
    public void onAttachedToEngine(FlutterPluginBinding binding) {
        context = binding.getApplicationContext();
        channel = new MethodChannel(binding.getBinaryMessenger(), CHANNEL);
        channel.setMethodCallHandler(this);
    }

    @Override
    public void onDetachedFromEngine(FlutterPluginBinding binding) {
        if (channel != null) channel.setMethodCallHandler(null);
        channel = null;
        context = null;
    }

    @Override
    public void onMethodCall(MethodCall call, MethodChannel.Result result) {
        if (context == null) {
            result.error("detached", "Not attached to an engine", null);
            return;
        }
        // Throwable, not Exception: a player's session lives in another
        // process, and anything that goes wrong there must come back to Dart
        // as an answer rather than take this process down with it.
        try {
            switch (call.method) {
                case "sessions":
                    result.success(sessions());
                    break;
                case "command":
                    String action = call.argument("action");
                    String target = call.argument("package");
                    result.success(command(action, target));
                    break;
                default:
                    result.notImplemented();
            }
        } catch (Throwable e) {
            Log.w(TAG, "Media session call failed: " + call.method, e);
            result.error("media_sessions_failed", e.toString(), null);
        }
    }

    /** Throws SecurityException when notification access is not granted. */
    private List<MediaController> controllers() {
        MediaSessionManager manager =
                (MediaSessionManager) context.getSystemService(Context.MEDIA_SESSION_SERVICE);
        if (manager == null) return new ArrayList<>();
        List<MediaController> found =
                manager.getActiveSessions(new ComponentName(context, LISTENER));
        return found == null ? new ArrayList<MediaController>() : found;
    }

    /**
     * Every active session, in the order Android ranks them (most relevant
     * first), or null when notification access is missing — which Dart must
     * be able to tell apart from "nothing is playing".
     */
    private List<Map<String, Object>> sessions() {
        List<MediaController> controllers;
        try {
            controllers = controllers();
        } catch (SecurityException e) {
            Log.i(TAG, "No notification access, media sessions unavailable");
            return null;
        }

        List<Map<String, Object>> out = new ArrayList<>();
        for (MediaController controller : controllers) {
            if (context.getPackageName().equals(controller.getPackageName())) continue;
            out.add(describe(controller));
        }
        return out;
    }

    private static Map<String, Object> describe(MediaController controller) {
        Map<String, Object> map = new HashMap<>();
        map.put("package", controller.getPackageName());

        MediaMetadata metadata = controller.getMetadata();
        if (metadata != null) {
            map.put("title", firstOf(metadata,
                    MediaMetadata.METADATA_KEY_TITLE,
                    MediaMetadata.METADATA_KEY_DISPLAY_TITLE));
            map.put("artist", firstOf(metadata,
                    MediaMetadata.METADATA_KEY_ARTIST,
                    MediaMetadata.METADATA_KEY_ALBUM_ARTIST,
                    MediaMetadata.METADATA_KEY_DISPLAY_SUBTITLE));
            map.put("album", metadata.getString(MediaMetadata.METADATA_KEY_ALBUM));
            // Zero when the player does not say, which Dart reads as unknown.
            map.put("durationMs", metadata.getLong(MediaMetadata.METADATA_KEY_DURATION));
        }

        PlaybackState state = controller.getPlaybackState();
        if (state != null) {
            map.put("state", state.getState());
            map.put("actions", state.getActions());
            map.put("positionMs", positionNow(state));
        }
        return map;
    }

    private static String firstOf(MediaMetadata metadata, String... keys) {
        for (String key : keys) {
            String value = metadata.getString(key);
            if (value != null && !value.trim().isEmpty()) return value;
        }
        return null;
    }

    /**
     * Where playback is now, not where it was at the player's last report.
     *
     * Players report their position only when something changes — a seek, a
     * pause, a new track — and let readers extrapolate the rest from the time
     * of that report and the speed. Reading getPosition() alone would show a
     * song stuck at the second it started.
     */
    private static long positionNow(PlaybackState state) {
        long position = state.getPosition();
        if (position < 0) return -1;
        if (state.getState() != PlaybackState.STATE_PLAYING) return position;

        long reported = state.getLastPositionUpdateTime();
        if (reported <= 0) return position;

        long elapsed = SystemClock.elapsedRealtime() - reported;
        if (elapsed <= 0) return position;
        return position + (long) (elapsed * state.getPlaybackSpeed());
    }

    /**
     * Sends a transport command. With a package, to that player's session;
     * without one, or when that session is gone or out of reach, as a media
     * key, which Android routes to whichever player it considers current.
     */
    private boolean command(String action, String target) {
        if (action == null) return false;

        if (target != null) {
            try {
                for (MediaController controller : controllers()) {
                    if (target.equals(controller.getPackageName())) {
                        return transport(controller, action);
                    }
                }
            } catch (SecurityException e) {
                Log.i(TAG, "No notification access, falling back to media keys");
            }
        }
        return mediaKey(action);
    }

    private static boolean transport(MediaController controller, String action) {
        MediaController.TransportControls controls = controller.getTransportControls();
        switch (action) {
            case "play":
                controls.play();
                return true;
            case "pause":
                controls.pause();
                return true;
            case "playPause": {
                PlaybackState state = controller.getPlaybackState();
                if (state != null && state.getState() == PlaybackState.STATE_PLAYING) {
                    controls.pause();
                } else {
                    controls.play();
                }
                return true;
            }
            case "next":
                controls.skipToNext();
                return true;
            case "previous":
                controls.skipToPrevious();
                return true;
            default:
                return false;
        }
    }

    private boolean mediaKey(String action) {
        int code;
        switch (action) {
            case "play":
                code = KeyEvent.KEYCODE_MEDIA_PLAY;
                break;
            case "pause":
                code = KeyEvent.KEYCODE_MEDIA_PAUSE;
                break;
            case "playPause":
                code = KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE;
                break;
            case "next":
                code = KeyEvent.KEYCODE_MEDIA_NEXT;
                break;
            case "previous":
                code = KeyEvent.KEYCODE_MEDIA_PREVIOUS;
                break;
            default:
                return false;
        }

        AudioManager audio = (AudioManager) context.getSystemService(Context.AUDIO_SERVICE);
        if (audio == null) return false;
        // A key is a press and a release; a player that sees only the press
        // may wait for the release before acting, or treat it as a long press.
        audio.dispatchMediaKeyEvent(new KeyEvent(KeyEvent.ACTION_DOWN, code));
        audio.dispatchMediaKeyEvent(new KeyEvent(KeyEvent.ACTION_UP, code));
        return true;
    }
}
