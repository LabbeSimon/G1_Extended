import 'package:g1_extended/models/g1/command_routing.dart';
import 'package:g1_extended/models/g1/commands.dart';
import 'package:g1_extended/models/g1/text.dart';

/// Whether the text screen of `4E` is known to be up on the lens.
///
/// Verified in emulation of the firmware 1.6.6 and of the one of
/// 2024-11-14: a `4E` message that opens the text screen while both
/// temples follow each other is not drawn. Both lenses show the firmware's
/// own "Even AI listening…" page instead, and keep it until the next `4E`
/// message. Neither the gap between the left and the right writes (0.12 to
/// 0.7 s) nor waiting for the left temple's answer changes that. A second
/// message, sent once the right temple has answered the first, is drawn on
/// both lenses. Sent a second or more after the left, the right temple
/// draws the first message alone: the left one has closed its screen by
/// then. On the 2024-11-14 firmware a first message with
/// [TextStatus.complete] opens nothing at all.
///
/// So a text that may find the screen closed goes after an opener (see
/// [TextMessage.opener]), and one that follows a text still up does not.
/// This tracker says which: it sees every frame the app sends and the
/// events the glasses send, and answers "up" only when nothing since the
/// last text could have closed it. When it cannot tell, the answer is
/// "not up", which costs one short message and never a lost page.
class TextScreenTracker {
  TextScreenTracker({DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;

  /// Set while a text is up; null when it is not, or may not be.
  DateTime? _upSince;

  /// When the glasses will have closed a text sent with
  /// [TextStatus.complete]; null for a text they keep up.
  DateTime? _closesAt;

  /// The glasses close a [TextStatus.complete] text about eight seconds
  /// after its last message (analysed in the firmware 1.6.6). Past this,
  /// it is taken as closed.
  static const Duration completeLifetime = Duration(seconds: 5);

  /// Events that leave the lens as it is: a single tap (reported, nothing
  /// done on the glasses) and the values the glasses report on their own
  /// (charging, batteries, automatic brightness).
  static const Set<int> _harmlessEvents = {0x01, 0x09, 0x0A, 0x0E, 0x0F, 0x12};

  int _contentVersion = 0;
  DateTime? _contentAt;

  /// Counts the frames that put something on the lens or may take it from
  /// a text: every `4E` message, notifications, images, navigation, the
  /// dashboard. Whoever drew last reads it back after drawing; a different
  /// count later means something else has been on the lens since.
  int get contentVersion => _contentVersion;

  /// When the last of those was sent; null before the first.
  DateTime? get lastContentAt => _contentAt;

  void _content() {
    _contentVersion++;
    _contentAt = _clock();
  }

  bool get isUp {
    if (_upSince == null) return false;
    final closesAt = _closesAt;
    if (closesAt != null && !_clock().isBefore(closesAt)) {
      _upSince = null;
      return false;
    }
    return true;
  }

  /// [frame] was sent; [ok] tells whether every temple it goes to took it.
  void sent(List<int> frame, {required bool ok}) {
    if (frame.isEmpty) return;
    final command = frame[0];
    if (command == Commands.SEND_RESULT) {
      if (!TextMessage.endsPage(frame)) return;
      _content();
      final status = frame.length > 4 ? frame[4] & 0xF0 : 0;
      if (!ok || status < TextStatus.showing || status == _networkError) {
        _down();
        return;
      }
      _upSince = _clock();
      _closesAt = status == TextStatus.complete
          ? _upSince!.add(completeLifetime)
          : null;
      return;
    }
    if (_leavesTextAlone(frame)) return;
    _content();
    _down();
  }

  /// The glasses sent `F5 code`.
  void event(int code) {
    if (_harmlessEvents.contains(code)) return;
    // F5 00 is sent whenever a screen closes; the others (head up, a hold,
    // silent mode, wear, the case) can put another screen in its place.
    _down();
  }

  /// The link dropped: whatever was up, nothing says it still is.
  void reset() => _down();

  static const int _networkError = 0x60;

  void _down() {
    _upSince = null;
    _closesAt = null;
  }

  /// Frames that cannot take the lens from a text: reads (`29`–`45`), the
  /// heartbeat `25`, the microphone `0E`, brightness `01`, and what the
  /// right temple runs or relays without a screen of its own (head-up
  /// angle, pitch, settings). Anything else may, and is counted as closing
  /// it.
  static bool _leavesTextAlone(List<int> frame) {
    final command = frame[0];
    if (command >= 0x29 && command <= 0x45) return true;
    if (command == Commands.HEARTBEAT ||
        command == Commands.OPEN_MIC ||
        command == Commands.BRIGHTNESS) {
      return true;
    }
    return switch (CommandRouting.routeFor(frame)) {
      TempleRoute.rightOnly || TempleRoute.rightRelayed => true,
      _ => false,
    };
  }
}
