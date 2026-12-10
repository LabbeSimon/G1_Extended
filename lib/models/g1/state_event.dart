/// The events the glasses send without being asked.
///
/// Everything spontaneous arrives under command 0xF5 with a sub-code. The
/// table started from the official app's (1.6.5, see
/// docs/protocol/transport.md) and is checked against the glasses' own
/// firmware, analysed in version 1.6.6: which sub-codes it can send and
/// what rides in the frame. Naming an event is not the same as acting on
/// it; the receiver decides which of them are worth a behaviour.
enum StateEvent {
  /// Not only the double tap. Analysed in the firmware 1.6.6, the glasses
  /// send it whenever they close an open screen: on a double tap, but also
  /// when taken off or put away, every second while silent mode is on, on
  /// an out-of-range temperature, a low battery, the end of their Even AI
  /// screen. See ScreenCloseCause.
  touchbarDoubleTap(0x00, 'Screen closed (double tap or glasses)'),

  /// Sent only from a few screens: the phone's text pages (status 0x30 to
  /// 0x60), the teleprompter, the head-angle calibration, onboarding. Never
  /// from the dashboard, a notification or the idle lens.
  touchbarSingleTap(0x01, 'Single tap'),
  headUp(0x02, 'Head up'),
  headDown(0x03, 'Head down'),

  /// The triple tap, or the glasses turning silent mode on by themselves
  /// when the temperature leaves its range.
  silentModeOn(0x04, 'Silent mode on (triple tap or temperature)'),

  /// The triple tap while in silent mode.
  silentModeOff(0x05, 'Silent mode off'),
  /// 0x06 and 0x07 are estimates: the glasses have no wear sensor. They
  /// judge from the strength of the radio link between the two temples,
  /// which the head in between weakens (analysed in the firmware 1.6.6).
  /// Judged not worn, they switch the touchpad off. Not sent again after a
  /// reconnection; read back with `2B` (see GlassMode).
  glassesWorn(0x06, 'Worn, estimated'),
  glassesRemoved(0x07, 'Not worn, estimated'),
  inCaseLidOpen(0x08, 'In the case, lid open'),
  chargingState(0x09, 'Charging state'),
  glassesBattery(0x0A, 'Glasses battery'),
  inCaseLidClosed(0x0B, 'In the case, lid closed'),
  caseCharging(0x0E, 'Case charging'),
  caseBattery(0x0F, 'Case battery'),

  /// Named by the official app; firmware 1.6.6 never sends it.
  headUpEnded(0x10, 'Head-up display ended'),

  /// Sent each time the link between the two temples is complete again,
  /// before any other state — not only at the first pairing.
  blePaired(0x11, 'Link ready'),

  /// The master temple's automatic brightness level, 0 to 42, in byte 2.
  autoBrightness(0x12, 'Auto brightness level'),
  onboardingDashboardStart(0x13, 'Onboarding: dashboard begins'),
  onboardingDashboardEnd(0x14, 'Onboarding: dashboard ends'),
  onboardingNotificationStart(0x15, 'Onboarding: notification begins'),
  onboardingNotificationEnd(0x16, 'Onboarding: notification ends'),
  touchbarHoldStart(0x17, 'Hold start'),
  touchbarHoldEnd(0x18, 'Hold end'),

  /// Only during onboarding.
  touchbarDoubleTapContinue(0x19, 'Double tap to continue'),
  dashboardOpened(0x1E, 'Dashboard opened'),

  /// May come without a 0x1E before it.
  dashboardClosed(0x1F, 'Dashboard closed'),
  doubleTapShortcut(0x20, 'Double tap shortcut');

  const StateEvent(this.id, this.label);

  final int id;
  final String label;

  /// Sub-codes no code path of firmware 1.6.6 sends.
  ///
  /// Other firmware might, and the official app and the community name
  /// some of them, so they are tolerated — logged like any other, never an
  /// error — but nothing in the app should wait for one.
  static const Set<int> notSentBy166 = {
    0x0C,
    0x0D,
    0x10,
    0x1A,
    0x1B,
    0x1C,
    0x1D,
  };

  /// The event a sub-code names, or null when nobody has named it yet.
  ///
  /// Null is a real answer here. An unnamed sub-code is something the
  /// firmware does that no one has accounted for — worth reporting, never
  /// worth guessing.
  static StateEvent? fromId(int id) {
    for (final event in StateEvent.values) {
      if (event.id == id) return event;
    }
    return null;
  }

  /// How it reads in a log or a debug list.
  static String describe(int id) {
    final event = fromId(id);
    final hex = '0x${id.toRadixString(16).padLeft(2, '0').toUpperCase()}';
    final name = event == null ? 'Unnamed $hex' : '${event.label} ($hex)';
    return notSentBy166.contains(id) ? '$name, not sent by 1.6.6' : name;
  }
}

/// One `F5` frame, read.
///
/// Analysed in the firmware 1.6.6: every event leaves the glasses as 21
/// bytes, `F5 <code> <value>` followed by eighteen zeros. Only five codes
/// carry a value in byte 2 — the charging state (0x09), the glasses'
/// battery (0x0A), the case charging (0x0E), the case battery (0x0F) and
/// the auto brightness level (0x12). For every other code byte 2 is zero
/// and means nothing.
///
/// Shorter frames are still read, for other firmware and for tests: a frame
/// is only refused when it is not an event at all.
class StateEventFrame {
  const StateEventFrame(this.code, [this.value]);

  /// The length of every event frame in firmware 1.6.6.
  static const int length = 21;

  static const int command = 0xF5;

  /// The codes whose byte 2 carries a value.
  static const Set<int> codesWithValue = {0x09, 0x0A, 0x0E, 0x0F, 0x12};

  /// A 0x09 that went through the firmware's outgoing queue carries this
  /// byte instead of the charging state, and says nothing about charging.
  static const int queuedMarker = 0xCB;

  final int code;

  /// Byte 2 for the codes that carry one, when the frame holds it; null
  /// otherwise, a queued 0x09 included.
  final int? value;

  StateEvent? get event => StateEvent.fromId(code);

  static StateEventFrame? parse(List<int> data) {
    if (data.length < 2 || data[0] != command) return null;
    final code = data[1];
    int? value;
    if (codesWithValue.contains(code) && data.length > 2) {
      value = data[2];
      if (code == 0x09 && value == queuedMarker) value = null;
    }
    return StateEventFrame(code, value);
  }

  @override
  String toString() => value == null
      ? StateEvent.describe(code)
      : '${StateEvent.describe(code)}: $value';
}
