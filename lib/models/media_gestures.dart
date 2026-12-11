import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/models/g1/state_event.dart';
import 'package:g1_extended/models/media_session.dart';
import 'package:g1_extended/models/temple_gestures.dart';

/// Which touchpad events drive the player, and how.
///
/// Two gestures, and only these two, because they are the only ones the
/// glasses hand to the phone without acting on them (analysed in the
/// firmware 1.6.6):
///
/// - The double-tap shortcut (F5 20), sent from the idle lens when a
///   shortcut is set on the glasses. Its action is chosen in settings
///   (`gesture_double_tap_shortcut`).
/// - A single tap while the now-playing card is on the lens. The card is a
///   text page the phone sent with status 0x30, then 0x50 while it is kept
///   or 0x40 when it shows for eight seconds: on such a page
///   the temple that was touched reports the tap (F5 01) and the glasses do
///   nothing else with it. So on the card, left is the previous track and
///   right the next. With status 0x70 or 0x71 the taps would no longer be
///   reported. Off the card a tap is never sent at all: it turns the
///   dashboard page, moves to the next notification, or does nothing.
///
/// Everything else — the plain double tap that closes a screen, the triple
/// tap for silent mode, the holds for Even AI and quick notes — is never
/// answered here, whatever the settings say.
abstract final class MediaGestureRules {
  static MediaCommand? commandFor({
    required int event,
    required GlassSide side,
    required bool cardOnLens,
    required bool cardTaps,
    required GestureAction shortcut,
  }) {
    if (event == StateEvent.doubleTapShortcut.id) {
      return shortcut.mediaCommand;
    }
    if (event == StateEvent.touchbarSingleTap.id && cardOnLens && cardTaps) {
      return side == GlassSide.left
          ? MediaCommand.previous
          : MediaCommand.next;
    }
    return null;
  }

  /// True when [event] could ever concern the player, so the caller can
  /// skip reading settings for everything else.
  static bool mayConcern(int event) =>
      event == StateEvent.doubleTapShortcut.id ||
      event == StateEvent.touchbarSingleTap.id;
}
