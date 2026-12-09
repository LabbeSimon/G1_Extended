import 'package:g1_extended/models/g1/glass.dart';

/// Which temple, or temples, a frame goes to.
///
/// Analysed in the firmware 1.6.6: the right temple is the master, the left
/// one the slave. Each temple handles what the phone writes to it on its
/// own, and no frame from the phone is ever replayed to the other temple:
/// the master only forwards the state of its screen, and a handful of
/// settings, over the link between the two.
enum TempleRoute {
  /// Content drawn on the lens. Both temples, the left first, then the
  /// right, whose answer is waited for before the next frame.
  ///
  /// Each temple stores the content and its packet number. The master then
  /// tells the slave which packet to show, and the slave drops that order
  /// when it has not received the same packet itself: sent to the right
  /// alone, the content shows on one eye only.
  display,

  /// Notifications, `0x4B`. The left temple at least; both work.
  ///
  /// The left one takes a notification in and hands it to the right one,
  /// which confirms it to both. A notification that reaches the right temple
  /// alone does not go through that handshake. The left is written first,
  /// and only its write decides success.
  notification,

  /// Settings the right temple applies and relays to the left: dashboard
  /// start mode (`08` sub 3), double tap and long press actions (`26` sub 5
  /// and 7), language (`3D`).
  ///
  /// The left temple answers them with an echo and applies nothing, so its
  /// answer would confirm nothing. Right only.
  rightRelayed,

  /// What only the right temple runs: the IMU (`#p`, head-up angle `0B` and
  /// its read-back `32`, horizontal pitch `10`), the voice recordings
  /// (`1E` sub 1, 2, 4, 5, 6) and the dashboard lock `50`. Right only.
  rightOnly,

  /// Handled by each temple on its own link, with no relay: reads, battery,
  /// silent mode, brightness, wear detection, unpairing `47`, upgrade
  /// preparation `17`, DFU flags `4A`, exit `18`, files `15`/`16`/`20`.
  /// Every temple, order indifferent; both writes decide success.
  each,
}

extension TempleRouteSides on TempleRoute {
  /// The temples written to, in order.
  List<GlassSide> get sides => switch (this) {
        TempleRoute.display ||
        TempleRoute.notification ||
        TempleRoute.each =>
          const [GlassSide.left, GlassSide.right],
        TempleRoute.rightRelayed ||
        TempleRoute.rightOnly =>
          const [GlassSide.right],
      };

  /// The temples whose write must succeed for the send to count.
  Set<GlassSide> get required => switch (this) {
        TempleRoute.notification => const {GlassSide.left},
        TempleRoute.rightRelayed ||
        TempleRoute.rightOnly =>
          const {GlassSide.right},
        TempleRoute.display ||
        TempleRoute.each =>
          const {GlassSide.left, GlassSide.right},
      };

  /// Whether the right temple's answer is waited for before returning.
  bool get waitsForRightReply => this == TempleRoute.display;
}

/// The one routing table of the app. Every frame sent to "the glasses"
/// without a side goes through [routeFor].
abstract final class CommandRouting {
  /// The longest frame the firmware 1.6.6 accepts. Longer ones are dropped
  /// on arrival, without an answer.
  static const int maxFrameLength = 256;

  static const int _hash = 0x23;
  static const int _pitch = 0x70; // 'p'

  /// Content drawn on the lens: dashboard `06`, teleprompter `09`/`24`,
  /// navigation `0A`, translation `0D`/`0F`/`1C`, onboarding `1F`,
  /// dashboard state `22`, text `4E`, transcription `52`/`53`, Even AI
  /// `54`–`56`. Quick notes `1E` are content too, see [routeFor].
  static const Set<int> _display = {
    0x06,
    0x09,
    0x0A,
    0x0D,
    0x0F,
    0x1C,
    0x1F,
    0x22,
    0x24,
    0x4E,
    0x52,
    0x53,
    0x54,
    0x55,
    0x56,
  };

  /// Notifications and the dismissal of their banner.
  static const Set<int> _notification = {0x4B, 0x4C};

  /// Dashboard start mode `08`, language `3D`. `26` depends on its sub.
  static const Set<int> _rightRelayed = {0x08, 0x3D};

  /// `26` sub-commands relayed by the master: double tap 5, long press 7.
  static const Set<int> _rightRelayed26 = {0x05, 0x07};

  /// Head-up angle `0B` and its read `32`, horizontal pitch `10`, dashboard
  /// lock `50`.
  static const Set<int> _rightOnly = {0x0B, 0x10, 0x32, 0x50};

  /// `1E` sub-commands that put a quick note on the lens; the others ask
  /// for, fetch or delete voice recordings, which only the right holds.
  static const Set<int> _quickNoteDisplay = {0x03, 0x07, 0x08, 0x09, 0x0A};

  static TempleRoute routeFor(List<int> frame) {
    if (frame.isEmpty) return TempleRoute.each;
    final command = frame[0];
    int? sub(int at) => frame.length > at ? frame[at] : null;

    if (command == _hash) {
      return sub(1) == _pitch ? TempleRoute.rightOnly : TempleRoute.each;
    }
    if (command == 0x1E) {
      return _quickNoteDisplay.contains(sub(4))
          ? TempleRoute.display
          : TempleRoute.rightOnly;
    }
    if (command == 0x26) {
      return _rightRelayed26.contains(sub(4))
          ? TempleRoute.rightRelayed
          : TempleRoute.each;
    }
    if (_display.contains(command)) return TempleRoute.display;
    if (_notification.contains(command)) return TempleRoute.notification;
    if (_rightRelayed.contains(command)) return TempleRoute.rightRelayed;
    if (_rightOnly.contains(command)) return TempleRoute.rightOnly;
    return TempleRoute.each;
  }

  /// Which answer from the right temple is the answer to [frame].
  ///
  /// Usually any frame starting with the same command. `1E` carries the
  /// voice recordings too, so the sub-command must match as well, or a
  /// quick-note write would take the answer to a recording list.
  static bool Function(List<int> reply)? replyMatcher(List<int> frame) {
    if (frame.isNotEmpty && frame[0] == 0x1E && frame.length > 4) {
      final sub = frame[4];
      return (reply) => reply.length > 4 && reply[4] == sub;
    }
    return null;
  }
}
