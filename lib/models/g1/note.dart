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

  Uint8List buildAddCommand() {
    Uint8List nameBytes = Uint8List.fromList(HashCommands.encode(name));
    Uint8List textBytes = Uint8List.fromList(HashCommands.encode(text));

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
