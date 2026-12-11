import 'dart:typed_data';

/// Command bytes for the G1 settings surface.
///
/// Values and ranges come from `Even Realities G1 BLE Protocol.txt`.
/// Everything here is a pure builder or parser: no I/O, so it is testable
/// without a pair of glasses on the desk.
abstract final class SettingsCommands {
  static const int dashboard = 0x06;

  static const int setBrightness = 0x01;
  static const int getBrightness = 0x29;

  static const int setSilentMode = 0x03;
  static const int getSilentMode = 0x2B;

  static const int setHeadUpAngle = 0x0B;
  static const int getHeadUpAngle = 0x32;

  static const int setDisplayPosition = 0x26;
  static const int getDisplayPosition = 0x3B;

  static const int setWearDetection = 0x27;
  static const int getWearDetection = 0x3A;

  static const int clearScreen = 0x18;

  /// Settings and flow control, with a subcommand in byte 3.
  static const int flow = 0x10;

  /// Sent as part of the calibration handshake. Purpose unclear beyond that.
  static const int calibrationPrelude = 0x39;

  /// Documented as "Send Dashboard Lock", and used by calibration to stop
  /// the dashboard redrawing over the prompt.
  static const int dashboardLock = 0x50;
  static const int deviceInfo = 0x23;
  static const int timeSinceBoot = 0x37;

  /// Reads the serial number of the temple it is sent to.
  static const int getSerial = 0x34;

  static const int responseSuccess = 0xC9;
  static const int responseFailure = 0xCA;
}

/// Screen brightness, and whether the glasses adjust it themselves.
class BrightnessSetting {
  /// Raw protocol range. 0x2A is the brightest the hardware accepts.
  static const int maxLevel = 0x2A;

  final int level;
  final bool auto;

  const BrightnessSetting({required this.level, required this.auto});

  /// Brightness as a 0.0 - 1.0 fraction, for sliders.
  double get fraction => level / maxLevel;

  static BrightnessSetting fromFraction(double value, {required bool auto}) =>
      BrightnessSetting(
        level: (value.clamp(0.0, 1.0) * maxLevel).round(),
        auto: auto,
      );

  /// `01 <level> <auto>` — send to the right arm.
  Uint8List buildSetCommand() => Uint8List.fromList([
        SettingsCommands.setBrightness,
        level.clamp(0, maxLevel),
        auto ? 0x01 : 0x00,
      ]);

  static Uint8List buildGetCommand() =>
      Uint8List.fromList([SettingsCommands.getBrightness]);

  /// Response is `29 65 <level> <auto>`.
  static BrightnessSetting? parseResponse(List<int> data) {
    if (data.length < 4 || data[0] != SettingsCommands.getBrightness) {
      return null;
    }
    return BrightnessSetting(
      level: data[2].clamp(0, maxLevel),
      auto: data[3] == 0x01,
    );
  }
}

/// The angle you have to look up before the display wakes.
class HeadUpAngle {
  /// Degrees. The protocol accepts 0x00 - 0x3C.
  static const int maxDegrees = 0x3C;

  final int degrees;

  /// The second byte of `0B`, 0 to 2. Analysed in the firmware 1.6.6, it
  /// moves the threshold (about −3.5° at 0, none at 1, +7° at 2) and is
  /// saved in flash with the angle. Null when the glasses did not say; 1,
  /// the factory value, is then what is written.
  final int? level;

  const HeadUpAngle(this.degrees, {this.level});

  static const int defaultLevel = 0x01;

  /// `0B <angle> <level>` — send to the right arm.
  Uint8List buildSetCommand() => Uint8List.fromList([
        SettingsCommands.setHeadUpAngle,
        degrees.clamp(0, maxDegrees),
        level ?? defaultLevel,
      ]);

  static Uint8List buildGetCommand() =>
      Uint8List.fromList([SettingsCommands.getHeadUpAngle]);

  /// Response is `32 <status> <angle> <level>`: the angle at byte 2 and
  /// the level of [level] at byte 3 (analysed in the firmware 1.6.6).
  static HeadUpAngle? parseResponse(List<int> data) {
    if (data.length < 3 || data[0] != SettingsCommands.getHeadUpAngle) {
      return null;
    }
    final level = data.length > 3 && data[3] <= 2 ? data[3] : null;
    return HeadUpAngle(data[2].clamp(0, maxDegrees), level: level);
  }
}

/// Where the text sits in the lens: how high, and how far away it looks.
class DisplayPosition {
  static const int minHeight = 0;
  static const int maxHeight = 8;
  static const int minDepth = 1;
  static const int maxDepth = 9;

  final int height;
  final int depth;

  const DisplayPosition({required this.height, required this.depth});

  /// `26 08 00 <seq> 02 <preview> <height> <depth>` — right arm.
  ///
  /// The glasses reject the setting unless a [preview] command comes first:
  /// send `preview: true`, let the wearer look, then send `preview: false`
  /// to commit. Without the commit the display stays on permanently.
  Uint8List buildSetCommand({required int sequence, required bool preview}) =>
      Uint8List.fromList([
        SettingsCommands.setDisplayPosition,
        0x08,
        0x00,
        sequence & 0xFF,
        0x02,
        preview ? 0x01 : 0x00,
        height.clamp(minHeight, maxHeight),
        depth.clamp(minDepth, maxDepth),
      ]);

  static Uint8List buildGetCommand() =>
      Uint8List.fromList([SettingsCommands.getDisplayPosition]);

  /// Response is `3B <status> <height> <depth>`. The official app reads the
  /// two values without looking at the status byte.
  static DisplayPosition? parseResponse(List<int> data) {
    if (data.length < 4 || data[0] != SettingsCommands.getDisplayPosition) {
      return null;
    }
    return DisplayPosition(
      height: data[2].clamp(minHeight, maxHeight),
      depth: data[3].clamp(minDepth, maxDepth),
    );
  }
}

/// Whether the glasses notice they have been taken off.
abstract final class WearDetection {
  /// `27 <enable>` — both arms.
  static Uint8List buildSetCommand(bool enabled) => Uint8List.fromList([
        SettingsCommands.setWearDetection,
        enabled ? 0x01 : 0x00,
      ]);

  static Uint8List buildGetCommand() =>
      Uint8List.fromList([SettingsCommands.getWearDetection]);

  /// Response is `3A <status> <enabled>`, enabled being 0x01 or 0xFF.
  static bool? parseResponse(List<int> data) {
    if (data.length < 3 || data[0] != SettingsCommands.getWearDetection) {
      return null;
    }
    return data[2] == 0x01 || data[2] == 0xFF;
  }
}

/// Silent mode mutes the display entirely.
abstract final class SilentMode {
  static const int _on = 0x0C;
  static const int _off = 0x0A;

  /// `03 0C 00` to enable, `03 0A 00` to disable — both arms. The official
  /// app always sends the third byte.
  ///
  /// The answer says nothing: per the firmware 1.6.6 (analysed) it is
  /// `03 C9` every time, a mode the glasses refuse included. Whether the
  /// mode took is read back with [buildGetCommand].
  static Uint8List buildSetCommand(bool enabled) => Uint8List.fromList([
        SettingsCommands.setSilentMode,
        enabled ? _on : _off,
        0x00,
      ]);

  static Uint8List buildGetCommand() =>
      Uint8List.fromList([SettingsCommands.getSilentMode]);

  /// Response is `2B 69 <0C|0A> ...`.
  static bool? parseResponse(List<int> data) {
    if (data.length < 3 || data[0] != SettingsCommands.getSilentMode) {
      return null;
    }
    return data[2] == _on;
  }
}

/// Firmware build string and uptime, for the device information screen.
abstract final class DeviceInfo {
  /// `23 74` — the reply is raw ASCII with no header.
  static Uint8List buildFirmwareCommand() =>
      Uint8List.fromList([SettingsCommands.deviceInfo, 0x74]);

  static Uint8List buildUptimeCommand() =>
      Uint8List.fromList([SettingsCommands.timeSinceBoot]);

  /// Pulls the printable part out of the firmware reply, which starts with a
  /// few binary bytes before the "net build time: ..." text.
  static String? parseFirmware(List<int> data) {
    final text = String.fromCharCodes(
      data.where((b) => b >= 0x20 && b < 0x7F),
    ).trim();
    return text.isEmpty ? null : text;
  }

  /// True when a frame is the `23 74` reply: it has no header, so it is
  /// recognised by its text ("net build time: ..., ver 1.4.5, ...").
  static bool isFirmwareReply(List<int> data) {
    // 0xF4 frames are the glasses' own debug log, which is text too.
    if (data.isEmpty || data[0] == 0xF4) return false;
    final text = parseFirmware(data);
    return text != null && (text.contains('build') || text.contains('ver '));
  }

  /// Response is `37 <status> <uint32 little endian seconds>`: the official
  /// app reads bytes 2 to 5. A five-byte reply, as in the community
  /// document's example, carries the value at 1 to 4.
  static Duration? parseUptime(List<int> data) {
    if (data.length < 5 || data[0] != SettingsCommands.timeSinceBoot) {
      return null;
    }
    final at = data.length >= 6 ? 2 : 1;
    final seconds = data[at] |
        (data[at + 1] << 8) |
        (data[at + 2] << 16) |
        (data[at + 3] << 24);
    return Duration(seconds: seconds);
  }
}

/// The head's pitch, read on demand with `#p` (`23 70`).
///
/// Per the analysed firmware (1.6.6): the temple answers with a 20-byte
/// frame holding the NUL-terminated text `pitch: <n>`, n being the pitch
/// its IMU fusion currently holds, in hundredths of a degree. Nothing else
/// is in the frame — no command byte, no status — so the reply is
/// recognised by its text, like the `23 74` one. The answer does not
/// depend on any display mode, and asking changes nothing on the glasses.
///
/// Only the master computes the pitch, and analysed in the firmware 1.6.6
/// the master is the right temple: it is the one that advertises itself as
/// `_R_`. So ask the right first (the left one's value, if it answers, does
/// not follow the head). Not established: which way is positive (the
/// detection must not care).
abstract final class HeadPitch {
  static const int _p = 0x70;

  static Uint8List buildCommand() =>
      Uint8List.fromList([SettingsCommands.deviceInfo, _p]);

  static final List<int> _prefix = 'pitch: '.codeUnits;

  /// The pitch is an arcsine: it cannot leave ±90°. Anything beyond is not
  /// a pitch reply, whatever it looks like.
  static const int limit = 9000;

  /// Hundredths of a degree, or null when [data] is not a whole `#p` reply.
  ///
  /// Whole means the number ends on the NUL the firmware writes after it:
  /// the longest possible text, `pitch: -2147483648`, still leaves room for
  /// it in the 20 bytes, so a frame without one was cut short and its
  /// number may have lost digits. Bytes after the NUL are not read.
  static int? parse(List<int> data) {
    if (data.length <= _prefix.length) return null;
    for (var i = 0; i < _prefix.length; i++) {
      if (data[i] != _prefix[i]) return null;
    }
    var at = _prefix.length;
    final negative = data[at] == 0x2D; // '-'
    if (negative) at++;
    final digitsFrom = at;
    var value = 0;
    while (at < data.length && data[at] >= 0x30 && data[at] <= 0x39) {
      value = value * 10 + (data[at] - 0x30);
      // Past the limit already: no need to keep reading a runaway number.
      if (value > limit) return null;
      at++;
    }
    if (at == digitsFrom) return null;
    if (at >= data.length || data[at] != 0x00) return null;
    return negative ? -value : value;
  }

  /// True when a frame is a `#p` reply, for the receiver's next-frame path.
  static bool isReply(List<int> data) => parse(data) != null;
}

/// The serial number each temple carries, as the official app reads it.
abstract final class TempleSerial {
  /// `34`, sent to one temple at a time: the reply does not say which one
  /// answered.
  static Uint8List buildCommand() =>
      Uint8List.fromList([SettingsCommands.getSerial]);

  /// Response is `34 <status> <16 bytes of serial>`. The official app turns
  /// bytes 2 to 17 into text without looking at the status; padding and
  /// control bytes are dropped here so an unset serial reads as null.
  static String? parseResponse(List<int> data) {
    if (data.length < 3 || data[0] != SettingsCommands.getSerial) return null;
    final end = data.length < 18 ? data.length : 18;
    final text = String.fromCharCodes(
      data.sublist(2, end).where((b) => b >= 0x20 && b < 0x7F),
    ).trim();
    return text.isEmpty ? null : text;
  }
}

/// Wipes whatever is currently on the lens.
abstract final class ClearScreen {
  static Uint8List buildCommand() =>
      Uint8List.fromList([SettingsCommands.clearScreen]);
}


/// How the glasses lay out their dashboard.
///
/// The original code carried this as three opaque byte arrays. Decoded against
/// the protocol they are `06 07 00 <seq> 06 <mode> <pane>`: the dashboard
/// command, a total length of seven, a pad, a sequence number, the "set mode"
/// subcommand, then the layout and the pane that fills it.
enum DashboardMode {
  full(0x00, 'Full'),
  dual(0x01, 'Dual'),
  minimal(0x02, 'Minimal');

  const DashboardMode(this.id, this.label);

  final int id;
  final String label;

  /// Minimal has no room for a second pane, so the choice is hidden there.
  bool get hasSecondaryPane => this != DashboardMode.minimal;
}

/// What fills the second pane on the Full and Dual layouts.
enum DashboardPane {
  notes(0x00, 'Notes'),
  stock(0x01, 'Stock graph'),
  news(0x02, 'News'),
  calendar(0x03, 'Calendar'),
  navigation(0x04, 'Navigation'),
  empty(0x05, 'Empty');

  const DashboardPane(this.id, this.label);

  final int id;
  final String label;
}

/// Builds the dashboard layout command.
abstract final class DashboardLayoutCommand {
  /// Total packet length, counted by the protocol including the header.
  static const int _length = 0x07;

  static Uint8List build({
    required DashboardMode mode,
    required DashboardPane pane,
    required int sequence,
  }) {
    return Uint8List.fromList([
      SettingsCommands.dashboard,
      _length,
      0x00, // pad
      sequence & 0xFF,
      0x06, // subcommand: set dashboard mode
      mode.id,
      // Zero when the mode has no second pane, not the "empty" pane id.
      //
      // The official app's captured commands end in 0x00 for minimal, and
      // those bytes are the authority here — the protocol was read off the
      // wire, not from a specification. Sending 0x05 was a guess that
      // looked more expressive and matched nothing.
      mode.hasSecondaryPane ? pane.id : 0x00,
    ]);
  }
}


/// The head-up angle is measured from a reference the wearer sets: the
/// position their head is in when looking straight ahead.
///
/// Without it, "display wakes at 30 degrees" means thirty degrees from
/// whatever the glasses last decided was level, which drifts with how they
/// sit on a face. Calibrating is what makes the angle setting mean anything.
///
/// Frames as analysed in the firmware 1.6.6: `10 07 00 <seq> 02 <a> <b>`.
/// Byte 3 is a sequence number the glasses copy back into their answer,
/// not a sub-command; the sub-command is byte 4. With a = 1 the calibration
/// screen opens, and only when b = 1 as well is the head's current pitch
/// recorded as the base, and saved. a = 0 closes it. Each frame is answered
/// `10 06 00 <seq> 02 C9`.
///
/// The app used to replay `10 07 00 0C 02 01 00` then `10 07 00 05 02 00
/// 00`, the 0x0C and 0x05 taken for sub-commands: the screen opened and
/// closed, and the base never changed. The `10 06 00 0D 02 C9` it waited
/// for as the wearer's confirmation is the answer to a frame numbered
/// 0x0D, which it never sent.
abstract final class ZeroCalibration {
  static const int _sub = 0x02;

  /// `39 05 00 5f 01` — sent to both arms first, as the official app does.
  static Uint8List buildPrelude() => Uint8List.fromList(
        [SettingsCommands.calibrationPrelude, 0x05, 0x00, 0x5F, 0x01],
      );

  /// `50 06 00 00 01 01` — holds the dashboard still so it does not paint
  /// over the calibration prompt.
  static Uint8List buildDashboardLock() => Uint8List.fromList(
        [SettingsCommands.dashboardLock, 0x06, 0x00, 0x00, 0x01, 0x01],
      );

  static Uint8List _frame(int sequence, int open, int record) =>
      Uint8List.fromList([
        SettingsCommands.flow,
        0x07,
        0x00,
        sequence & 0xFF,
        _sub,
        open,
        record,
      ]);

  /// `10 07 00 <seq> 02 01 00`: the prompt goes up, nothing is recorded.
  static Uint8List buildOpen(int sequence) => _frame(sequence, 0x01, 0x00);

  /// `10 07 00 <seq> 02 01 01`: the current pitch becomes the base.
  static Uint8List buildRecord(int sequence) => _frame(sequence, 0x01, 0x01);

  /// `10 07 00 <seq> 02 00 00`: closes the calibration.
  static Uint8List buildClose(int sequence) => _frame(sequence, 0x00, 0x00);

  /// True when [data] is the glasses taking the frame numbered [sequence]:
  /// `10 06 00 <seq> 02 C9`.
  static bool isAccepted(List<int> data, int sequence) =>
      data.length >= 6 &&
      data[0] == SettingsCommands.flow &&
      data[3] == (sequence & 0xFF) &&
      data[4] == _sub &&
      data[5] == SettingsCommands.responseSuccess;

  /// The wearer's tap on the touchpad: while the calibration screen is up,
  /// a single tap does nothing on the glasses but send `F5 01`.
  static bool isWearerTap(List<int> data) =>
      data.length >= 2 && data[0] == 0xF5 && data[1] == 0x01;
}
