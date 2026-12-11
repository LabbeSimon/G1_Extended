package fr.simonlabbe.message_replies;

import android.app.Notification;
import android.app.PendingIntent;
import android.app.Person;
import android.app.RemoteInput;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.os.Build;
import android.os.Bundle;
import android.os.Parcelable;
import android.service.notification.NotificationListenerService;
import android.service.notification.StatusBarNotification;
import android.text.TextUtils;
import android.util.Log;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Replies to a message notification through its own reply action.
 *
 * A messaging app that lets its notification be answered from the shade
 * attaches an action carrying a {@link RemoteInput}: the system, a watch or
 * a car fills in the text and fires the action's PendingIntent, and the app
 * sends the message itself. That is all this does, for the glasses.
 *
 * The actions are read from the active notifications through the app's
 * notification listener (declared by notification_listener_service) and
 * kept here, keyed by Android's own key for each notification — user,
 * package, id and tag — so that a reply goes to the conversation it was
 * confirmed for and to no other. They stay for {@link #KEEP_MS} after the
 * notification was last seen, so a message read on the phone, whose
 * notification is gone, can still be answered from the glasses: the
 * PendingIntent remains the app's to honour or refuse.
 *
 * Nothing here decides to send: {@code send} is only called by the Dart
 * side once the wearer has said yes to the exact text, and sends that text.
 */
public class MessageRepliesPlugin implements FlutterPlugin, MethodChannel.MethodCallHandler {

    private static final String TAG = "MessageReplies";

    /** Shared with lib/services/message_replies.dart. */
    private static final String CHANNEL = "fr.simonlabbe.g1extended/message_replies";

    /**
     * The notification listener declared in the app's manifest, by the
     * notification_listener_service plugin, reached by name so that this
     * plugin does not depend on that one. Its static getInstance() is kept
     * through minification by consumer-rules.pro.
     */
    private static final String LISTENER = "notification.listener.service.NotificationListener";

    /** How long an action is kept after its notification was last seen. */
    static final long KEEP_MS = 60L * 60L * 1000L;

    /** How soon after a reply a re-posted notification is taken for it. */
    static final long REPOST_MS = 5000L;

    /** At most this many conversations are kept. */
    static final int MAX_KEPT = 30;

    /**
     * Process-wide, so that every engine sees the same actions: the one the
     * notifications reach and the one holding the glasses. Only touched on
     * the main thread, where every engine's method calls arrive.
     */
    private static final LinkedHashMap<String, Replyable> kept = new LinkedHashMap<>();

    /** A conversation that can be answered, and the action that answers it. */
    static final class Replyable {
        String key;
        String packageName;
        String app;
        String conversation;
        String sender;
        String text;
        boolean group;
        /** The wearer's own message is the latest: already answered. */
        boolean answered;
        /** When the message being answered arrived, in ms since the epoch. */
        long at;
        /** When its notification was last seen active. */
        long seenAt;
        /** When a reply was last sent from here, 0 if never. */
        long repliedAt;
        Notification.Action action;

        Map<String, Object> toMap() {
            Map<String, Object> map = new HashMap<>();
            map.put("key", key);
            map.put("package", packageName);
            map.put("app", app);
            map.put("conversation", conversation);
            map.put("sender", sender);
            map.put("text", text);
            map.put("group", group);
            map.put("answered", answered);
            map.put("at", at);
            return map;
        }
    }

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
        // Throwable, not Exception: the notifications belong to other apps,
        // and whatever goes wrong reading them must come back to Dart as an
        // answer rather than take this process down.
        try {
            switch (call.method) {
                case "capture":
                    sweep();
                    result.success(null);
                    break;
                case "list":
                    sweep();
                    result.success(list());
                    break;
                case "send":
                    String key = call.argument("key");
                    String text = call.argument("text");
                    result.success(send(key, text));
                    break;
                case "forget":
                    String forgotten = call.argument("key");
                    if (forgotten != null) kept.remove(forgotten);
                    result.success(null);
                    break;
                default:
                    result.notImplemented();
            }
        } catch (Throwable e) {
            Log.w(TAG, "Message reply call failed: " + call.method, e);
            result.error("message_replies_failed", e.toString(), null);
        }
    }

    /** The app's notification listener, or null when it is not connected. */
    private static NotificationListenerService listener() {
        try {
            Class<?> type = Class.forName(LISTENER);
            Object instance = type.getMethod("getInstance").invoke(null);
            return instance instanceof NotificationListenerService
                    ? (NotificationListenerService) instance
                    : null;
        } catch (Throwable e) {
            Log.w(TAG, "Notification listener unavailable", e);
            return null;
        }
    }

    /** Reads the active notifications' reply actions into {@link #kept}. */
    private void sweep() {
        NotificationListenerService service = listener();
        if (service != null) {
            StatusBarNotification[] active = null;
            try {
                active = service.getActiveNotifications();
            } catch (Throwable e) {
                // Access withdrawn, or the listener not bound yet.
                Log.i(TAG, "Active notifications unreadable: " + e);
            }
            if (active != null) {
                long now = System.currentTimeMillis();
                for (StatusBarNotification sbn : active) {
                    Replyable replyable = read(sbn, now);
                    if (replyable == null) continue;
                    Replyable previous = kept.remove(replyable.key);
                    if (previous != null && previous.repliedAt > 0) {
                        replyable.repliedAt = previous.repliedAt;
                        // The app re-posts its notification once the reply is
                        // sent; without MessagingStyle nothing else says that
                        // the latest message is now the wearer's.
                        if (replyable.at <= previous.repliedAt + REPOST_MS) {
                            replyable.answered = true;
                        }
                    }
                    kept.put(replyable.key, replyable);
                }
            }
        }
        prune(System.currentTimeMillis());
    }

    private void prune(long now) {
        Iterator<Map.Entry<String, Replyable>> it = kept.entrySet().iterator();
        while (it.hasNext()) {
            if (now - it.next().getValue().seenAt > KEEP_MS) it.remove();
        }
        // Least recently seen first, in insertion order.
        while (kept.size() > MAX_KEPT) {
            it = kept.entrySet().iterator();
            it.next();
            it.remove();
        }
    }

    private List<Map<String, Object>> list() {
        List<Map<String, Object>> out = new ArrayList<>();
        for (Replyable replyable : kept.values()) out.add(replyable.toMap());
        return out;
    }

    /**
     * Fires the reply action kept under [key] with [text], as it is.
     *
     * Returns "sent"; "gone" when nothing is kept under that key any more;
     * "cancelled" when the app withdrew its action; "no_free_text" when the
     * action takes no typed text, or its PendingIntent is immutable and
     * would drop the text.
     */
    private String send(String key, String text) {
        if (key == null || text == null || text.trim().isEmpty()) return "no_free_text";
        prune(System.currentTimeMillis());
        Replyable replyable = kept.get(key);
        if (replyable == null) return "gone";

        Notification.Action action = replyable.action;
        RemoteInput[] inputs = action.getRemoteInputs();
        if (inputs == null || action.actionIntent == null) return "no_free_text";
        // An immutable PendingIntent ignores the text filled in below: the
        // app would receive an empty reply, or none.
        if (Build.VERSION.SDK_INT >= 31 && action.actionIntent.isImmutable()) {
            return "no_free_text";
        }

        Bundle results = new Bundle();
        List<RemoteInput> filled = new ArrayList<>();
        for (RemoteInput input : inputs) {
            if (!input.getAllowFreeFormInput()) continue;
            results.putCharSequence(input.getResultKey(), text);
            filled.add(input);
        }
        if (filled.isEmpty()) return "no_free_text";

        Intent intent = new Intent();
        RemoteInput.addResultsToIntent(
                filled.toArray(new RemoteInput[0]), intent, results);
        if (Build.VERSION.SDK_INT >= 28) {
            RemoteInput.setResultsSource(intent, RemoteInput.SOURCE_FREE_FORM_INPUT);
        }
        try {
            action.actionIntent.send(context, 0, intent);
        } catch (PendingIntent.CanceledException e) {
            kept.remove(key);
            return "cancelled";
        }
        replyable.answered = true;
        replyable.repliedAt = System.currentTimeMillis();
        return "sent";
    }

    /** [sbn] as a conversation that can be answered, or null. */
    private Replyable read(StatusBarNotification sbn, long now) {
        if (context.getPackageName().equals(sbn.getPackageName())) return null;
        Notification notification = sbn.getNotification();
        if (notification == null) return null;
        // The summary of a bundle ("5 messages from 3 chats") answers nobody.
        if ((notification.flags & Notification.FLAG_GROUP_SUMMARY) != 0) return null;
        Notification.Action action = replyAction(notification);
        if (action == null) return null;

        Bundle extras = notification.extras;
        if (extras == null) extras = new Bundle();
        String title = string(extras.getCharSequence(Notification.EXTRA_TITLE));
        String conversationTitle =
                string(extras.getCharSequence(Notification.EXTRA_CONVERSATION_TITLE));

        Replyable replyable = new Replyable();
        replyable.key = sbn.getKey();
        replyable.packageName = sbn.getPackageName();
        replyable.app = appLabel(sbn.getPackageName());
        replyable.conversation = conversationTitle != null ? conversationTitle : title;
        if (replyable.conversation == null) replyable.conversation = replyable.app;
        if (Build.VERSION.SDK_INT >= 28
                && extras.containsKey(Notification.EXTRA_IS_GROUP_CONVERSATION)) {
            replyable.group = extras.getBoolean(Notification.EXTRA_IS_GROUP_CONVERSATION);
        } else {
            replyable.group = conversationTitle != null;
        }
        replyable.text = string(extras.getCharSequence(Notification.EXTRA_TEXT));
        replyable.at = sbn.getPostTime();
        replyable.seenAt = now;
        replyable.action = action;
        readMessages(extras, replyable);
        return replyable;
    }

    /**
     * Takes the latest message someone else wrote from a MessagingStyle
     * notification, and whether the wearer's own reply came after it.
     *
     * A message the user wrote has no sender (Notification.MessagingStyle);
     * some apps name the user instead, as the messaging person or the self
     * display name, and that name counts as the user too.
     */
    @SuppressWarnings("deprecation")
    private static void readMessages(Bundle extras, Replyable replyable) {
        Parcelable[] messages = extras.getParcelableArray(Notification.EXTRA_MESSAGES);
        if (messages == null || messages.length == 0) return;

        String self = string(extras.getCharSequence(Notification.EXTRA_SELF_DISPLAY_NAME));
        if (Build.VERSION.SDK_INT >= 28) {
            Object user = extras.getParcelable(Notification.EXTRA_MESSAGING_PERSON);
            if (user instanceof Person) {
                String name = string(((Person) user).getName());
                if (name != null) self = name;
            }
        }

        boolean ownLast = false;
        for (int i = messages.length - 1; i >= 0; i--) {
            if (!(messages[i] instanceof Bundle)) continue;
            Bundle message = (Bundle) messages[i];
            String sender = string(message.getCharSequence("sender"));
            if (sender == null && Build.VERSION.SDK_INT >= 28) {
                Object person = message.getParcelable("sender_person");
                if (person instanceof Person) sender = string(((Person) person).getName());
            }
            boolean mine = sender == null || sender.equals(self);
            if (i == messages.length - 1) ownLast = mine;
            if (mine) continue;

            String text = string(message.getCharSequence("text"));
            if (text != null) replyable.text = text;
            replyable.sender = sender;
            long time = message.getLong("time", 0L);
            // The post time is when the phone received it; a message's own
            // time may be the sender's clock. Only an answered conversation,
            // re-posted for the wearer's own reply, takes the message's.
            if (ownLast && time > 0) replyable.at = time;
            break;
        }
        replyable.answered = ownLast;
    }

    /**
     * The action that takes a typed reply: the one marked as a reply, or
     * else the first with free-form input; failing those, the same among
     * the actions meant for a watch, where some apps put theirs.
     */
    @SuppressWarnings("deprecation")
    private static Notification.Action replyAction(Notification notification) {
        Notification.Action first = null;
        if (notification.actions != null) {
            for (Notification.Action action : notification.actions) {
                if (!takesText(action)) continue;
                if (Build.VERSION.SDK_INT >= 28
                        && action.getSemanticAction()
                                == Notification.Action.SEMANTIC_ACTION_REPLY) {
                    return action;
                }
                if (first == null) first = action;
            }
        }
        if (first != null) return first;
        for (Notification.Action action :
                new Notification.WearableExtender(notification).getActions()) {
            if (takesText(action)) return action;
        }
        return null;
    }

    private static boolean takesText(Notification.Action action) {
        if (action == null || action.actionIntent == null) return false;
        RemoteInput[] inputs = action.getRemoteInputs();
        if (inputs == null) return false;
        for (RemoteInput input : inputs) {
            if (input.getAllowFreeFormInput()) return true;
        }
        return false;
    }

    private String appLabel(String packageName) {
        try {
            PackageManager manager = context.getPackageManager();
            ApplicationInfo info = manager.getApplicationInfo(packageName, 0);
            String label = string(manager.getApplicationLabel(info));
            return label != null ? label : packageName;
        } catch (Throwable e) {
            return packageName;
        }
    }

    private static String string(CharSequence text) {
        if (text == null) return null;
        String value = text.toString().trim();
        return TextUtils.isEmpty(value) ? null : value;
    }
}
