import 'package:g1_extended/models/g1/hash_commands.dart';
import 'package:g1_extended/models/g1/notification.dart';

/// The only dangerous commands the app sends, each from one place.
enum ExplicitCommand {
  /// `47`, from the confirmed "Unpair" of the Device information screen.
  unpair,
}

/// A command the glasses carry out with a lasting or destructive effect.
class DangerousCommand {
  const DangerousCommand(this.name, this.effect, this.example, this.matches,
      {this.explicit});

  /// How the protocol notes write it.
  final String name;

  /// What the glasses do with it (firmware 1.6.6, analysed).
  final String effect;

  /// One frame of this kind, for the tests.
  final List<int> example;

  /// Whether a frame is one. [text] is the frame up to its first zero
  /// byte, which is how the firmware reads `#` commands.
  final bool Function(List<int> frame, String text) matches;

  /// The one path allowed to send it, if any.
  final ExplicitCommand? explicit;
}

/// The last check before a frame is written to a temple.
///
/// Every write goes through [Glass.sendData], and [Glass.sendData] asks
/// [refusal] first. A frame it refuses is not sent at all.
abstract final class CommandGuard {
  static bool _sub(List<int> f, int command, int sub) =>
      f[0] == command && f.length > 4 && f[4] == sub;

  /// Commands the app refuses to send, per the firmware 1.6.6 (analysed).
  static final List<DangerousCommand> dangerous = [
    DangerousCommand(
      '17',
      'erases 1.19 MiB of the external flash and switches work mode',
      [0x17],
      (f, _) => f[0] == 0x17,
    ),
    DangerousCommand(
      '26 05 00 seq 01',
      'resets all user data, unpairs every device and restarts',
      [0x26, 0x05, 0x00, 0x01, 0x01],
      (f, _) => _sub(f, 0x26, 0x01),
    ),
    DangerousCommand(
      '26 06 00 seq 04 g',
      'rewrites the factory sector',
      [0x26, 0x06, 0x00, 0x01, 0x04, 0x10],
      (f, _) => _sub(f, 0x26, 0x04),
    ),
    DangerousCommand(
      '47',
      'unpairs every device and disconnects',
      [0x47],
      (f, _) => f[0] == 0x47,
      explicit: ExplicitCommand.unpair,
    ),
    DangerousCommand(
      '#c',
      'runs 47: unpairs every device and disconnects',
      '#c'.codeUnits,
      (_, t) => t == '#c',
    ),
    // Wherever they are in the frame, whatever its command byte. Text is
    // neutralized before it is encoded (HashCommands.neutralize), but a
    // header byte that happens to be 0x23 could still start one with the
    // text after it, and binary payloads (bitmaps) are not text at all.
    DangerousCommand(
      '#cmd@N@V, #1@ to #5@',
      'runs any command N, the ones above included, or a debug command',
      '#cmd@23@0'.codeUnits,
      (f, _) => HashCommands.searchedSequenceIn(f) != null,
    ),
    DangerousCommand(
      '#h1, #h2',
      'rewrites the factory sector; #h2 first erases both temples\' addresses',
      '#h2'.codeUnits,
      (_, t) => t.startsWith('#h') && t.length > 2,
    ),
    DangerousCommand(
      '#b',
      'changes the channel between the temples, rewrites the factory sector',
      '#b'.codeUnits,
      (_, t) => t.startsWith('#b'),
    ),
    DangerousCommand(
      '#o',
      'overwrites the factory IMU reference, rewrites the factory sector',
      '#o'.codeUnits,
      (_, t) => t.startsWith('#o'),
    ),
    DangerousCommand(
      '#s',
      'switches the work mode',
      '#s'.codeUnits,
      (_, t) => t.startsWith('#s'),
    ),
    DangerousCommand(
      '#d',
      'switches the work mode',
      '#d1'.codeUnits,
      (_, t) => t.startsWith('#d'),
    ),
    DangerousCommand(
      '#r',
      'restarts the temple',
      '#r'.codeUnits,
      (_, t) => t.startsWith('#r'),
    ),
    DangerousCommand(
      '#j',
      'initialises or releases the flash drivers',
      '#j1'.codeUnits,
      (_, t) => t.startsWith('#j'),
    ),
  ];

  /// The `#` commands the app may send: they only read.
  static const Set<String> readOnlyHashCommands = {
    '#p', // pitch
    '#t', // build string
    '#v', // battery figures
    '#y', // brightness level
    '#g', // radio counters
    '#k', // ADC reading
  };

  /// Why [frame] must not be sent, or null when it may.
  ///
  /// [allow] lets the one caller entitled to a dangerous command send it;
  /// it opens nothing else.
  static String? refusal(List<int> frame, {ExplicitCommand? allow}) {
    if (frame.isEmpty) return null;
    final text = String.fromCharCodes(_cString(frame));

    for (final command in dangerous) {
      if (!command.matches(frame, text)) continue;
      if (command.explicit != null && command.explicit == allow) continue;
      return '${command.name}: ${command.effect}';
    }

    // Any other frame starting with # is a firmware debug command too:
    // only the ones that merely read are let through.
    if (frame[0] == 0x23 && !readOnlyHashCommands.contains(text)) {
      return '"$text" is not one of the read-only # commands';
    }

    // The firmware reads four id bytes after 4C whatever the length, and
    // takes them from the previous command when they are missing.
    if (frame[0] == ClearNotification.command && frame.length < 5) {
      return '4C without its 4-byte notification id';
    }
    return null;
  }

  /// The frame as the firmware's `#` hook reads it: up to the first zero
  /// byte, within its 256-byte copy.
  static List<int> _cString(List<int> frame) {
    final end = frame.length < 256 ? frame.length : 256;
    final zero = frame.indexOf(0);
    return frame.sublist(0, zero >= 0 && zero < end ? zero : end);
  }
}
