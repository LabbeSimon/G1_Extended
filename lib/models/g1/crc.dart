import 'dart:typed_data';

import 'package:g1_extended/models/g1/commands.dart';
import 'package:g1_extended/utils/utils.dart';

class CrcPacket {
  final int command = Commands.CRC;
  final List<int> data;

  CrcPacket({
    required this.data,
  });

  List<int> build() {
    return [
      command,
      ...data,
    ];
  }
}

/// The checksum 0x16 carries for an image sent with 0x15.
///
/// Analysed in firmware 1.6.6: the glasses run a standard CRC-32 (zlib's)
/// over the four address bytes of the first packet and the image bytes,
/// nothing else — no opcode, no sequence number — and compare it, most
/// significant byte first. The app used to checksum the whole packets, so
/// every image was answered "wrong CRC"; it showed anyway, because 0x16
/// draws the image whatever the result.
abstract final class BmpCrc {
  /// Where an image is written: the address the first 0x15 packet carries.
  static const List<int> address = [0x00, 0x1C, 0x00, 0x00];

  /// The four bytes 0x16 carries for [bmp], most significant first.
  static List<int> of(List<int> bmp) {
    final crc = Crc32()
      ..add(Uint8List.fromList(address))
      ..add(Uint8List.fromList(bmp));
    final value = crc.close() & 0xFFFFFFFF;
    return [
      (value >> 24) & 0xFF,
      (value >> 16) & 0xFF,
      (value >> 8) & 0xFF,
      value & 0xFF,
    ];
  }
}
