import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/models/g1/crc.dart';

/// The 0x16 checksum as analysed in firmware 1.6.6: zlib's CRC-32 over the
/// address 00 1C 00 00 and the image, most significant byte first.
void main() {
  test('a known vector', () {
    // zlib.crc32(b"\x00\x1c\x00\x00" + b"123456789") == 0x2B9BCB77
    expect(BmpCrc.of('123456789'.codeUnits), [0x2B, 0x9B, 0xCB, 0x77]);
  });

  test('the address is part of it, the packets are not', () {
    // zlib.crc32(b"123456789") == 0xCBF43926: what the address changes.
    expect(BmpCrc.of('123456789'.codeUnits),
        isNot([0xCB, 0xF4, 0x39, 0x26]));
  });
}
