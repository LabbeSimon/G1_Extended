import 'package:g1_extended/models/g1/state_event.dart';

/// Where the glasses judge themselves to be, as they last said.
///
/// Analysed in the firmware 1.6.6: there is no wear sensor. Each temple
/// estimates "worn" from the strength of the radio link between the two
/// temples, which the head in between weakens; folded, the antennas are
/// close and the link is strong. "In the case" comes from the case's own
/// reader, the lid from the case. So [worn] and [notWorn] are estimates,
/// and the screens say so. When they are judged not worn (after 3 s; 60 s
/// while something is displayed), the touchpad is switched off.
enum WearState {
  worn(0x06),
  notWorn(0x07),
  inCaseLidOpen(0x08),
  inCaseLidClosed(0x0B);

  const WearState(this.code);

  /// The F5 sub-code that reports it, also byte 3 of the `2B` reply.
  final int code;

  bool get inCase => this == inCaseLidOpen || this == inCaseLidClosed;

  static WearState? fromCode(int code) {
    for (final state in values) {
      if (state.code == code) return state;
    }
    return null;
  }
}

/// Why the glasses closed what was on the lens, as far as can be told.
///
/// F5 00 is not only the double tap. Analysed in the firmware 1.6.6, the
/// glasses send it whenever they close an open screen: a double tap on it,
/// but also when they are taken off or put away, once a second for as long
/// as silent mode is on, when the temperature leaves its range (which also
/// turns silent mode on), on a low battery, at the end of their own Even AI
/// screen and on an order from the other temple. The frame says none of
/// this; what the app already knows sometimes does.
enum ScreenCloseCause {
  /// Silent mode is on: the glasses close whatever is shown, once a second.
  silentMode,

  /// The glasses are judged not worn, or are in the case.
  notWorn,

  /// Nothing rules the wearer out: most likely a double tap on what was
  /// shown, but also the cases the frame cannot tell apart from one.
  wearerOrOther;

  /// True when the glasses closed the screen on their own account, not on
  /// the wearer's: what the wearer was doing should be ended cleanly, not
  /// thrown away.
  bool get byTheGlasses => this != wearerOrOther;
}

/// The `2B` reply, analysed in the firmware 1.6.6: `2B 69 <mode> <state>`.
///
/// Byte 2 is the display mode, 0x0C in silent mode and 0x0A otherwise.
/// Byte 3 is the last wear or case state the temple reported (F5 06, 07, 08
/// or 0B). The glasses do not send that state again after a reconnection —
/// they only report a change — so this is how it is read back.
class GlassMode {
  const GlassMode({required this.silent, this.wear});

  static const int command = 0x2B;
  static const int _silent = 0x0C;
  static const int _normal = 0x0A;

  /// Null when byte 2 is neither known value.
  final bool? silent;

  /// Null when byte 3 is not a wear or case code (nothing reported yet).
  final WearState? wear;

  static List<int> buildCommand() => const [command];

  static GlassMode? parse(List<int> data) {
    if (data.length < 3 || data[0] != command) return null;
    final mode = data[2];
    return GlassMode(
      silent: mode == _silent ? true : (mode == _normal ? false : null),
      wear: data.length > 3 ? WearState.fromCode(data[3]) : null,
    );
  }

  @override
  String toString() => 'silent: $silent, wear: ${wear?.name}';
}

/// What the glasses last said about themselves: silent mode, wear, case.
///
/// Fed by every F5 event, by the app's own silent-mode command and by the
/// `2B` read after each connection. Lives in the isolate that holds the
/// glasses, with the receiver.
class GlassesState {
  GlassesState();

  static final GlassesState instance = GlassesState();

  bool? _silent;
  WearState? _wear;

  bool? get silent => _silent;
  WearState? get wear => _wear;

  void onEvent(int code) {
    if (code == StateEvent.silentModeOn.id) {
      _silent = true;
    } else if (code == StateEvent.silentModeOff.id) {
      _silent = false;
    } else {
      _wear = WearState.fromCode(code) ?? _wear;
    }
  }

  /// The app turned silent mode on or off itself (`03`). The glasses send
  /// no F5 04 / 05 for it.
  void onSilentSet(bool enabled) => _silent = enabled;

  void onModeRead(GlassMode mode) {
    _silent = mode.silent ?? _silent;
    _wear = mode.wear ?? _wear;
  }

  /// Forgets everything, on disconnection: the next connection reads it
  /// again.
  void reset() {
    _silent = null;
    _wear = null;
  }

  /// Why an F5 00 that just arrived closed the screen.
  ScreenCloseCause closeCause() {
    if (_silent == true) return ScreenCloseCause.silentMode;
    final wear = _wear;
    if (wear != null && wear != WearState.worn) return ScreenCloseCause.notWorn;
    return ScreenCloseCause.wearerOrOther;
  }
}
