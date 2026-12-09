import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/models/g1/state_event.dart';
import 'package:g1_extended/models/media_session.dart';
import 'package:g1_extended/models/temple_gestures.dart';

/// Which touchpad events drive the player, and how.
///
/// Two gestures, and only these two, because they are the only ones the
/// firmware does not already spend:
///
/// - The double-tap shortcut (F5 20), which the glasses hand to the phone by
///   design. Its action is chosen in settings (`gesture_double_tap_shortcut`).
/// - A single tap while the now-playing card is on the lens. The card is the
///   phone's own text screen: there, the glasses report taps rather than act
///   on them — the official app uses them to page its answers, left back,
///   right forward. So on the card, left is the previous track and right the
///   next. Off the card the same tap is the firmware's (dashboard pages, the
///   notification list), and it is left strictly alone.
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
