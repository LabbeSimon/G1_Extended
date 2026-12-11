import 'dart:convert';
import 'dart:typed_data';

import 'package:g1_extended/models/g1/commands.dart';
import 'package:g1_extended/models/g1/hash_commands.dart';

class NoteConstants {
  static const int FIXED_BYTE = 0x00;
  static const int FIXED_BYTE_2 = 0x01;
}

// NoteSupportedIcons class is used to store the supported icons in notes as observed
// to be supported in the official ER app.
class NoteSupportedIcons {
  static const String CHECKBOX = '☐';
  static const String CHECK = '​✓';
}

class Note {
  int noteNumber;
  final String name;
  final String text;

  /// Revision byte the glasses use to tell one write from the next.
  ///
  /// It used to be derived from the clock, which wraps every 256 seconds:
  /// two notes written a few minutes apart could carry the same value, or the
  /// newer one a lower value than the older. Whichever way the firmware
  /// resolves that, the result looks like slots vanishing at random. A
  /// counter that only ever moves forward removes the ambiguity.
  final int? revision;

  Note({
    required this.noteNumber,
    required this.name,
    required this.text,
    this.revision,
  }) {
    if (noteNumber < 1 || noteNumber > 4) {
      throw ArgumentError('Note number must be between 1 and 4');
    }
  }

  Uint8List _getFixedBytes() {
    return Uint8List.fromList([0x03, 0x01, 0x00, 0x01, 0x00]);
  }

  int _getVersioningByte() => (revision ?? 0) & 0xFF;

  int _calculatePayloadLength(Uint8List nameBytes, Uint8List textBytes) {
    List<int> components = [
      1, // Fixed byte
      1, // Versioning byte
      _getFixedBytes().length, // Fixed bytes sequence
      1, // Note number
      1, // Fixed byte 2
      1, // Title length
      nameBytes.length, // Title bytes
      1, // Text length
      1, // Fixed byte after text length
      textBytes.length, // Text bytes
      2, // Final bytes
    ];
    return components.reduce((a, b) => a + b);
  }

  /// The frame is fourteen bytes plus the name and the text.
  static const int _overhead = 14;

  /// The longest frame a note may be. The firmware 1.6.6 drops anything
  /// over 256 bytes (analysed), and a write cannot exceed the MTU of 251
  /// this app asks for, less three: 248. The length byte is a single byte
  /// too, which a longer note used to wrap round.
  static const int maxFrameLength = 248;

  static const int maxNameBytes = 64;

  /// Cuts [value] to at most [maxBytes] of UTF-8, between characters, with
  /// an ellipsis when anything was cut.
  static Uint8List _fit(String value, int maxBytes) {
    final bytes = utf8.encode(value);
    if (bytes.length <= maxBytes) return Uint8List.fromList(bytes);
    const ellipsis = '…';
    final room = maxBytes - utf8.encode(ellipsis).length;
    final kept = StringBuffer();
    var used = 0;
    for (final rune in value.runes) {
      final size = utf8.encode(String.fromCharCode(rune)).length;
      if (used + size > room) break;
      kept.writeCharCode(rune);
      used += size;
    }
    return Uint8List.fromList(utf8.encode('$kept$ellipsis'));
  }

  Uint8List buildAddCommand() {
    // A long note is cut rather than sent whole: whole, it never arrived.
    // The `#` sequences the firmware would act on are broken first.
    Uint8List nameBytes = _fit(HashCommands.neutralize(name), maxNameBytes);
    Uint8List textBytes = _fit(HashCommands.neutralize(text),
        maxFrameLength - _overhead - nameBytes.length);

    int payloadLength = _calculatePayloadLength(nameBytes, textBytes);
    int versioningByte = _getVersioningByte();
    Uint8List fixedBytes = _getFixedBytes();

    List<int> command = [
          Commands.QUICK_NOTE_ADD,
          payloadLength & 0xFF,
          NoteConstants.FIXED_BYTE,
          versioningByte,
        ] +
        fixedBytes +
        [
          noteNumber,
          NoteConstants.FIXED_BYTE_2,
          nameBytes.length & 0xFF,
        ] +
        nameBytes +
        [
          textBytes.length & 0xFF,
          NoteConstants.FIXED_BYTE,
        ] +
        textBytes;

    return Uint8List.fromList(command);
  }

  Uint8List buildDeleteCommand() {
    return Uint8List.fromList([
      0x1E,
      0x10,
      0x00,
      0xE0,
      0x03,
      0x01,
      0x00,
      0x01,
      0x00,
      noteNumber,
      0x00,
      0x01,
      0x00,
      0x01,
      0x00,
      0x00,
    ]);
  }
}
