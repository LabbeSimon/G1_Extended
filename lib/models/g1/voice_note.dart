import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:g1_extended/models/g1/commands.dart';

class NoteSubCommands {
  static const int REQUEST_AUDIO_INFO = 0x01;
  static const int REQUEST_AUDIO_DATA = 0x02;
  //static const int CREATE_UPDATE_DELETE_NOTE = 0x03; // used for text
  static const int DELETE_AUDIO_STREAM = 0x04;
  static const int DELETE_ALL = 0x05;
}

class VoiceNote {
  int index;
  int? timestamp;
  int? crc;

  VoiceNote({
    required this.index,
    this.timestamp,
    this.crc,
  });

  /// Asks the right temple which recordings its flash holds. The answer has
  /// the layout of a 0x21 announcement, under 0x1E.
  static Uint8List buildListCommand(int syncid) {
    return Uint8List.fromList([
      Commands.QUICK_NOTE_ADD,
      0x06,
      0x00,
      syncid % 255,
      NoteSubCommands.REQUEST_AUDIO_INFO,
      0x01,
    ]);
  }

  Uint8List buildFetchCommand(int syncid) {
    return Uint8List.fromList([
      Commands.QUICK_NOTE_ADD,
      0x06,
      0x00,
      syncid,
      NoteSubCommands.REQUEST_AUDIO_DATA,
      index
    ]);
  }

  /// The glasses hold four recordings, ids 1 to 4. Analysed in firmware
  /// 1.6.6, a delete (04) with any id from 5 up erases all of them, so no
  /// other id is ever sent one.
  bool get isDeletable => index >= 1 && index <= 4;

  /// Deletes this recording. Check [isDeletable] first.
  Uint8List buildDeleteCommand(int syncid) {
    if (!isDeletable) {
      throw ArgumentError.value(index, 'index', 'not a recording id (1-4)');
    }
    return Uint8List.fromList([
      Commands.QUICK_NOTE_ADD,
      0x06,
      0x00,
      syncid,
      NoteSubCommands.DELETE_AUDIO_STREAM,
      index
    ]);
  }
}

/// Reassembles the audio of one voice note fetched with 0x1E sub 0x02.
///
/// A download arrives as a run of packets
/// `1E len len ? 02 total(LE16) index(LE16) id payload…`. They are kept by
/// their index and joined in order once [total] of them have been counted —
/// which is how the official Even app decides a transfer is done. It never
/// trusts an index to be the last one, only the running count, so a dropped
/// or reordered packet cannot end the transfer early.
///
/// Analysed in firmware 1.6.6: the chunks carry at most 190 bytes, are not
/// acknowledged, and are numbered from 1 to `total`. The crc the list gives
/// for a recording is the standard CRC-32 (zlib) of exactly the bytes the
/// download carries, so [isIntact] can tell a whole transfer from one with
/// a hole or a repeat counted in its place.
class VoiceNoteDownload {
  VoiceNoteDownload(this.id);

  /// The flash id this download asked for. Packets carrying any other id are
  /// not ours and are ignored.
  final int id;

  final Map<int, List<int>> _chunks = {};
  int _total = 0;
  int _received = 0;

  /// Audio the official app drops from the start of every recording: 400
  /// bytes is 200 ms of LC3, the sound of the touch that begins it.
  static const int leadingBytesToDrop = 400;

  /// Header before the audio payload: command, two length bytes, a byte the
  /// app ignores, sub-command, total (LE16), index (LE16), id.
  static const int _headerLength = 10;

  int get total => _total;
  int get received => _received;

  bool get isComplete => _total > 0 && _received >= _total;

  /// Takes one 0x1E packet. Returns true when it was a chunk of this
  /// download — the id has to match and the layout has to hold.
  bool add(List<int> packet) {
    if (packet.length <= _headerLength ||
        packet[0] != Commands.QUICK_NOTE_ADD ||
        packet[4] != NoteSubCommands.REQUEST_AUDIO_DATA ||
        packet[9] != id) {
      return false;
    }

    final total = packet[5] | (packet[6] << 8);
    final index = packet[7] | (packet[8] << 8);
    if (total == 0) return false;

    _total = total;
    _chunks[index] = packet.sublist(_headerLength);
    // Every accepted packet advances the count, duplicates included, exactly
    // as the official app counts them.
    _received++;
    return true;
  }

  /// Every chunk, indices 1 to [total], arrived.
  bool get isWhole {
    if (_total == 0 || _chunks.length != _total) return false;
    for (var index = 1; index <= _total; index++) {
      if (!_chunks.containsKey(index)) return false;
    }
    return true;
  }

  /// The chunks joined in order, exactly as the glasses stored them.
  Uint8List get bytes {
    final ordered = _chunks.keys.toList()..sort();
    final out = BytesBuilder(copy: false);
    for (final key in ordered) {
      out.add(_chunks[key]!);
    }
    return out.takeBytes();
  }

  /// CRC-32 (zlib) of [bytes].
  int get crc => getCrc32(bytes);

  /// Whether the transfer is whole and, when the list gave one, matches
  /// [expectedCrc].
  bool isIntact(int? expectedCrc) {
    if (!isWhole) return false;
    return expectedCrc == null || crc == expectedCrc;
  }

  /// The joined audio with the opening click removed, as the official app
  /// stores it. Empty until at least one packet has arrived.
  Uint8List get audio {
    final out = bytes;
    if (out.length > leadingBytesToDrop) {
      return Uint8List.sublistView(out, leadingBytesToDrop);
    }
    return out;
  }
}

class VoiceNoteNotification {
  Uint8List data;
  List<VoiceNote> entries = [];

  VoiceNoteNotification(this.data) {
    /*
     0 21 
     1 2a = packet length (42)
     2 00 = null
     3 07 = sync id
     4 01 = unknown
     5 04 = num of notes
     6 01 = index
       9a a1 7a 67 = timestamp32
       77 0a 84 bb = crc32
       
       02 
       23 a2 7a 67 
       a9 73 5a a5 
       
       03 
       18 a3 7a 67 
       f1 8f 9e 2c 
       
       04 
       7a a3 7a 67 
       de ef 2a 85
     */
    // 0x21 is the glasses announcing a recording; 0x1E is their answer to a
    // list request. Both carry the same list.
    if (data[0] != Commands.QUICK_NOTE && data[0] != Commands.QUICK_NOTE_ADD) {
      throw Exception('Invalid command');
    }
    if (data.length < 6) throw Exception('Invalid data length');
    if (data[4] != 0x01) throw Exception('Invalid subcommand');
    int length = data[1] + (data[2] << 8);

    double numNotesLength = (length - 6) / 9;
    if (numNotesLength % 1 != 0) throw Exception('Invalid data length');
    int numNotes = data[5];
    if (numNotes != numNotesLength) throw Exception('Invalid data length');

    for (int i = 0; i < numNotes; i++) {
      int index = data[6 + i * 9];
      List<int> timestampBytes = data.sublist(7 + i * 9, 11 + i * 9);
      int timestamp = timestampBytes[0] +
          (timestampBytes[1] << 8) +
          (timestampBytes[2] << 16) +
          (timestampBytes[3] << 24);

      List<int> crcBytes = data.sublist(11 + i * 9, 15 + i * 9);
      int crc = crcBytes[0] +
          (crcBytes[1] << 8) +
          (crcBytes[2] << 16) +
          (crcBytes[3] << 24);

      entries.add(VoiceNote(index: index, timestamp: timestamp, crc: crc));
    }
  }
}
