import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/models/g1/device_information.dart';
import 'package:g1_extended/models/g1/glass.dart';

void main() {
  /// A 20-byte block as the temple broadcasts it.
  List<int> block(int flag, String serial) {
    final bytes = [flag, ...serial.codeUnits];
    return [...bytes, ...List.filled(20 - bytes.length, 0)];
  }

  /// The same block as flutter_blue_plus hands it over: the first two bytes
  /// folded into a little-endian company id.
  Map<int, List<int>> asPlugin(List<int> raw) =>
      {raw[0] | (raw[1] << 8): raw.sublist(2)};

  group('GlassesAdvertisement', () {
    test('reads the side flag and the serial', () {
      expect(
        GlassesAdvertisement.decode(block(0x01, 'S100LCBC260009')),
        (side: GlassSide.right, serial: 'S100LCBC260009'),
      );
      expect(
        GlassesAdvertisement.decode(block(0x02, 'S100LCBC260009'))?.side,
        GlassSide.left,
      );
    });

    test('puts the company id back in front, low byte first', () {
      expect(GlassesAdvertisement.reassemble(0x5302, [0x31, 0x30]),
          [0x02, 0x53, 0x31, 0x30]);
    });

    test('decodes what flutter_blue_plus reports', () {
      final plugin = asPlugin(block(0x02, 'S100LCBC260009'));
      // The flag and the "S" ended up in the company id.
      expect(plugin.keys.single, 0x5302);
      expect(
        GlassesAdvertisement.fromManufacturerData(plugin),
        (side: GlassSide.left, serial: 'S100LCBC260009'),
      );
    });

    test('reads bytes 1 to 17 and nothing after', () {
      final raw = [0x01, ...'ABCDEFGHIJKLMNOPQ'.codeUnits, 0x52, 0x53];
      expect(GlassesAdvertisement.decode(raw)?.serial, 'ABCDEFGHIJKLMNOPQ');
    });

    test('drops control characters, keeps everything else', () {
      final raw = block(0x01, 'S100\u0007LCBC 26\u007F0009');
      expect(GlassesAdvertisement.decode(raw)?.serial, 'S100LCBC 260009');
    });

    test('ignores blocks that are not a temple\'s', () {
      expect(GlassesAdvertisement.decode(block(0x03, 'S100')), isNull);
      expect(GlassesAdvertisement.decode(block(0x01, 'S100').sublist(0, 19)),
          isNull);
      expect(GlassesAdvertisement.decode(block(0x01, '')), isNull);
      expect(
        GlassesAdvertisement.fromManufacturerData({0x004C: [0x02, 0x15]}),
        isNull,
      );
    });

    test('says which temple the serial number comes from', () {
      expect(GlassesAdvertisement.shown(left: 'S100L', right: 'S100R'),
          (label: 'Serial number · left', serial: 'S100L'));
      expect(GlassesAdvertisement.shown(right: 'S100R'),
          (label: 'Serial number · right', serial: 'S100R'));
      expect(GlassesAdvertisement.shown(),
          (label: 'Serial number', serial: null));
    });

    test('names the pair like the official app', () {
      expect(GlassesAdvertisement.displayName('S100LCBC260009'),
          'Even G1 S100LCBC260009');
      expect(GlassesAdvertisement.displayName('S100'), 'Even G1');
      expect(GlassesAdvertisement.displayName(null), 'Even G1');
    });
  });

  group('FirmwareVersion', () {
    // 2C, status, battery, second byte, voltage, current, temperature,
    // then the master's triplet and the slave's, padded to 20 bytes.
    final reply = [
      0x2C, 0x66, 0x64, 0x64, 0xEF, 0x80, 0x19,
      1, 6, 5, //
      1, 6, 4, //
      0, 0, 0, 0, 0, 0, 0,
    ];

    test('asks with the Android form of the request', () {
      expect(FirmwareVersion.buildCommand(), [0x2C, 0x01]);
    });

    test('reads the master at 7 to 9 and the slave at 10 to 12', () {
      final versions = FirmwareVersion.fromDeviceInfo(reply);
      expect(versions?.master, '1.6.5');
      expect(versions?.slave, '1.6.4');
    });

    test('treats 0.0.0 as unknown', () {
      final noSlave = [...reply]..setRange(10, 13, [0, 0, 0]);
      expect(FirmwareVersion.fromDeviceInfo(noSlave)?.slave, isNull);
      expect(FirmwareVersion.fromDeviceInfo(noSlave)?.master, '1.6.5');
      final blank = [...reply]..setRange(7, 13, [0, 0, 0, 0, 0, 0]);
      expect(FirmwareVersion.fromDeviceInfo(blank), isNull);
    });

    test('refuses short replies and other commands', () {
      expect(FirmwareVersion.fromDeviceInfo(reply.sublist(0, 12)), isNull);
      expect(FirmwareVersion.fromDeviceInfo([0x34, ...reply.skip(1)]), isNull);
    });

    test('pulls the version out of the build string', () {
      expect(
        FirmwareVersion.fromBuildString(
          'net build time: 2024-12-28, app build time 2024-12-28, '
          'ver 1.4.5, JBD DeviceID 4010',
        ),
        '1.4.5',
      );
      expect(FirmwareVersion.fromBuildString('no version here'), isNull);
      expect(FirmwareVersion.fromBuildString(null), isNull);
    });

    test('describes master and slave in one line, never as left and right',
        () {
      expect(FirmwareVersion.describe(master: '1.6.5', slave: '1.6.5'),
          'V 1.6.5');
      expect(FirmwareVersion.describe(slave: '1.6.5'), 'V 1.6.5');
      expect(FirmwareVersion.describe(master: '1.6.5', slave: '1.6.4'),
          'Master V 1.6.5 · Slave V 1.6.4');
      expect(FirmwareVersion.describe(), isNull);
    });

    test('build strings, which each temple gives of itself, keep the side',
        () {
      expect(FirmwareVersion.describeTemples(left: '1.6.6', right: '1.6.6'),
          'V 1.6.6');
      expect(FirmwareVersion.describeTemples(left: '1.6.4', right: '1.6.5'),
          'L V 1.6.4 · R V 1.6.5');
      expect(FirmwareVersion.describeTemples(), isNull);
    });
  });

  test('Unpair is the bare command byte', () {
    expect(Unpair.buildCommand(), [0x47]);
  });
}
