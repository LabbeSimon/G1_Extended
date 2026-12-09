import 'package:g1_extended/models/g1/hash_commands.dart';

/// The last check before a frame is written to a temple.
///
/// Every write goes through [Glass.sendData], and [Glass.sendData] asks
/// [refusal] first. A frame it refuses is not sent at all.
abstract final class CommandGuard {
  /// Why [frame] must not be sent, or null when it may.
  static String? refusal(List<int> frame) {
    if (frame.isEmpty) return null;

    // Text is neutralized before it is encoded (HashCommands.neutralize),
    // but a header byte that happens to be 0x23 could still start a
    // sequence with the text after it, and binary payloads (bitmaps) are
    // not text at all. Such a frame is dropped rather than run.
    final sequence = HashCommands.searchedSequenceIn(frame);
    if (sequence != null) {
      return 'the firmware would run it as the debug command "$sequence"';
    }
    return null;
  }
}
