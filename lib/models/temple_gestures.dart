import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/models/media_session.dart';

/// The touchpad gestures this app can give a meaning to.
///
/// Only one, because it is the only free gesture the glasses send on their
/// own. Analysed in the firmware 1.6.6:
///
/// - A single tap reaches the phone only on screens the phone put up (its
///   text pages, the teleprompter, the head-angle calibration); on the
///   dashboard it turns the page on one temple, on a notification it moves
///   to the next one on the other, and on the idle lens it does nothing —
///   none of them is sent. The taps on the app's own pages are answered by
///   whatever owns the page (the music card, a question, the teleprompter),
///   not configured here.
/// - A plain double tap closes what is on the lens, the triple tap toggles
///   silent mode, a hold opens Even AI on one temple and records a quick
///   note on the other. The firmware does all of it itself.
///
/// This used to list taps and holds on each temple with actions to put on
/// them. None of those could be honoured, so they are gone.
enum TempleGesture {
  /// A double tap on the idle lens (F5 20): display off, nothing open,
  /// silent mode off. Sent only when the glasses' double-tap shortcut is set
  /// to navigate, translate, teleprompter or transcribe (`26 … 05`); set to
  /// the dashboard the glasses open it themselves, set to none nothing
  /// happens. The frame does not say which shortcut is set. Only the
  /// touched temple sends it, and the touchpad then ignores touches for two
  /// seconds.
  doubleTapShortcut('gesture_double_tap_shortcut');

  const TempleGesture(this.storageKey);
  final String storageKey;
}

/// What a gesture does.
///
/// `firmware` means standing aside and letting the glasses do what they do
/// with it. It is the default.
enum GestureAction {
  /// Leave the gesture to the glasses.
  firmware('firmware'),

  /// Show what is playing, without touching the player.
  mediaShow('media_show'),

  /// Play or pause the phone's player, and show it.
  mediaPlayPause('media_play_pause'),

  /// Skip to the next track.
  mediaNext('media_next'),

  /// Back to the previous track — or to the start of this one, as players
  /// do a few seconds in.
  mediaPrevious('media_previous');

  const GestureAction(this.wire);

  /// The stored value. Renaming an enum constant must not reinterpret
  /// what people configured, so storage speaks these strings, not names.
  final String wire;

  static GestureAction fromWire(String? value, {required GestureAction fallback}) {
    for (final action in values) {
      if (action.wire == value) return action;
    }
    return fallback;
  }

  /// What this action asks of the player, or null when it is not a media
  /// action.
  MediaCommand? get mediaCommand => switch (this) {
        mediaShow => MediaCommand.show,
        mediaPlayPause => MediaCommand.playPause,
        mediaNext => MediaCommand.next,
        mediaPrevious => MediaCommand.previous,
        _ => null,
      };
}

/// Which actions make sense on which gesture.
abstract final class TempleGestureRules {
  static const Map<TempleGesture, List<GestureAction>> allowed = {
    TempleGesture.doubleTapShortcut: [
      GestureAction.firmware,
      GestureAction.mediaPlayPause,
      GestureAction.mediaShow,
      GestureAction.mediaNext,
      GestureAction.mediaPrevious,
    ],
  };

  /// What each gesture does out of the box, so updating changes nothing
  /// until someone chooses.
  static const Map<TempleGesture, GestureAction> defaults = {
    TempleGesture.doubleTapShortcut: GestureAction.firmware,
  };

  /// When the glasses send the gesture, for the settings screen to say —
  /// choosing an action for a gesture that never comes is a trap.
  static const Map<TempleGesture, String> firmwareMeaning = {
    TempleGesture.doubleTapShortcut:
        'Sent only from the idle lens (display off, nothing open, silent '
        'mode off), and only when the double-tap shortcut on the glasses is '
        'set to navigate, translate, teleprompter or transcribe. Set to '
        'the dashboard or to none, it never comes. A double tap on '
        'anything shown still closes it. The touchpad ignores touches for '
        'two seconds after.',
  };
}

/// Reads and writes the configuration.
///
/// Settings are written by the interface isolate and read by whichever
/// isolate holds the glasses, so reads go through reload() — a
/// SharedPreferences instance caches per isolate, and without the reload
/// the receiving isolate would keep answering from the values it saw at
/// startup. Gestures are rare; the reload is cheap where it matters.
class TempleGestureConfig {
  TempleGestureConfig._internal();
  static final TempleGestureConfig singleton = TempleGestureConfig._internal();
  factory TempleGestureConfig() => singleton;

  Future<GestureAction> actionFor(TempleGesture gesture) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();

    final stored = prefs.getString(gesture.storageKey);
    if (stored != null) {
      final action = GestureAction.fromWire(
        stored,
        fallback: TempleGestureRules.defaults[gesture]!,
      );
      // A stored value from a future version may name an action this
      // gesture cannot carry; the default is safer than a half-working one.
      return TempleGestureRules.allowed[gesture]!.contains(action)
          ? action
          : TempleGestureRules.defaults[gesture]!;
    }

    return TempleGestureRules.defaults[gesture]!;
  }

  Future<void> setAction(TempleGesture gesture, GestureAction action) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(gesture.storageKey, action.wire);
  }
}
