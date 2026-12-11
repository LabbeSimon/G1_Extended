import 'dart:typed_data';

/// The glasses' double-tap shortcut: what a double tap does on the idle
/// lens. Written by `26 06 00 seq 05 f`, read by `3F 05`.
///
/// Analysed in the firmware 1.6.6: on the idle lens (nothing open, silent
/// mode off) a double tap with the shortcut set to 1, 2, 3 or 5 sends
/// `F5 20` from the touched temple and does nothing else, then ignores the
/// touchpad for two seconds; 4 opens the dashboard on the glasses, 0 does
/// nothing, and neither sends anything. The value is kept in flash. Only
/// the right temple (the master) applies `26 … 05` and passes it on to the
/// left one; the left one echoes the frame and changes nothing. `3F 05`
/// answers `3F 05 C9 f`.
abstract final class DoubleTapShortcutProtocol {
  static const int setCommand = 0x26;
  static const int getCommand = 0x3F;
  static const int sub = 0x05;

  /// The value this app sets to receive `F5 20`. Any of 1, 2, 3 and 5 does
  /// the same on the glasses; 1 is "navigate" for the official app, which
  /// starts nothing on it and only answers with a failure frame, so it is
  /// the one that does the least if that app is used again later.
  static const int toPhone = 1;

  /// The values for which the glasses send `F5 20`.
  static const Set<int> reachingPhone = {1, 2, 3, 5};

  /// The highest value the glasses accept.
  static const int maxValue = 5;

  static Uint8List set({required int seq, required int value}) =>
      Uint8List.fromList([setCommand, 0x06, 0x00, seq & 0xFF, sub, value]);

  static Uint8List get() => Uint8List.fromList([getCommand, sub]);

  /// The answer to [sent]: `26 06 00 seq 05 C9|CA`.
  static bool isSetReply(List<int> reply, Uint8List sent) =>
      reply.length >= 6 &&
      reply[0] == setCommand &&
      reply[3] == sent[3] &&
      reply[4] == sub;

  static bool setAccepted(List<int> reply) => reply[5] == 0xC9;

  static bool isGetReply(List<int> reply) =>
      reply.length >= 4 && reply[0] == getCommand && reply[1] == sub;

  /// The value read, or null when the glasses refused or it is out of range.
  static int? valueOf(List<int> reply) =>
      isGetReply(reply) && reply[2] == 0xC9 && reply[3] <= maxValue
          ? reply[3]
          : null;
}
