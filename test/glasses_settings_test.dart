import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/models/g1/glasses_settings.dart';

void main() {
  group('Brightness', () {
    test('builds a set command inside the protocol range', () {
      final command =
          const BrightnessSetting(level: 0x2A, auto: true).buildSetCommand();
      expect(command, [0x01, 0x2A, 0x01]);
    });

    test('clamps a level above the hardware maximum', () {
      final command =
          const BrightnessSetting(level: 200, auto: false).buildSetCommand();
      expect(command[1], BrightnessSetting.maxLevel);
    });

    test('converts a slider fraction to a protocol level', () {
      final setting = BrightnessSetting.fromFraction(0.5, auto: false);
      expect(setting.level, (BrightnessSetting.maxLevel * 0.5).round());
    });

    test('parses a get response', () {
      final setting = BrightnessSetting.parseResponse([0x29, 0x65, 0x15, 0x01]);
      expect(setting?.level, 0x15);
      expect(setting?.auto, isTrue);
    });

    test('rejects a response for a different command', () {
      expect(BrightnessSetting.parseResponse([0x2B, 0x65, 0x15, 0x01]), isNull);
    });
  });

  group('HeadUpAngle', () {
    test('builds a set command with the trailing level byte', () {
      expect(const HeadUpAngle(30).buildSetCommand(), [0x0B, 30, 0x01]);
    });

    test('clamps beyond 60 degrees', () {
      expect(const HeadUpAngle(200).buildSetCommand()[1],
          HeadUpAngle.maxDegrees);
    });

    test('keeps the level byte, read and written', () {
      final read = HeadUpAngle.parseResponse([0x32, 0x6D, 0x1E, 0x02]);
      expect(read?.level, 2);
      expect(read?.buildSetCommand(), [0x0B, 30, 0x02]);
      expect(HeadUpAngle.parseResponse([0x32, 0x6D, 0x1E])?.level, isNull);
    });

    test('reads the angle at byte 2, as the official app does', () {
      expect(HeadUpAngle.parseResponse([0x32, 0xC9, 0x1E, 0x01])?.degrees, 30);
    });

    test('does not take the level byte for the angle', () {
      expect(HeadUpAngle.parseResponse([0x32, 0xC9, 0x0F, 0x02])?.degrees, 15);
    });
  });

  group('DisplayPosition', () {
    test('preview and commit differ only by the preview byte', () {
      const position = DisplayPosition(height: 4, depth: 5);
      final preview = position.buildSetCommand(sequence: 7, preview: true);
      final commit = position.buildSetCommand(sequence: 7, preview: false);

      expect(preview[5], 0x01);
      expect(commit[5], 0x00);
      expect(preview.sublist(6), commit.sublist(6));
    });

    test('wraps the sequence number into a single byte', () {
      final command = const DisplayPosition(height: 1, depth: 1)
          .buildSetCommand(sequence: 300, preview: false);
      expect(command[3], 300 & 0xFF);
    });

    test('clamps height and depth to their documented ranges', () {
      final command = const DisplayPosition(height: 99, depth: 99)
          .buildSetCommand(sequence: 0, preview: false);
      expect(command[6], DisplayPosition.maxHeight);
      expect(command[7], DisplayPosition.maxDepth);
    });

    test('parses a get response', () {
      final position = DisplayPosition.parseResponse([0x3B, 0xC9, 0x03, 0x06]);
      expect(position?.height, 3);
      expect(position?.depth, 6);
    });

    test('reads the values whatever the status byte, as the official app does',
        () {
      expect(DisplayPosition.parseResponse([0x3B, 0x00, 0x03, 0x06])?.height, 3);
      expect(DisplayPosition.parseResponse([0x3C, 0xC9, 0x03, 0x06]), isNull);
    });
  });

  group('SilentMode', () {
    test('uses the documented on and off subcommands', () {
      expect(SilentMode.buildSetCommand(true), [0x03, 0x0C, 0x00]);
      expect(SilentMode.buildSetCommand(false), [0x03, 0x0A, 0x00]);
    });

    test('parses both states from a get response', () {
      expect(SilentMode.parseResponse([0x2B, 0x69, 0x0C, 0x06]), isTrue);
      expect(SilentMode.parseResponse([0x2B, 0x69, 0x0A, 0x08]), isFalse);
    });

    test('the state is read back with 2B, never taken from the 03 answer',
        () {
      // 03 is answered C9 whatever the glasses did (firmware 1.6.6).
      final service =
          File('lib/services/glasses_settings_service.dart').readAsStringSync();
      final set = service.indexOf('Future<bool?> setSilentMode(');
      expect(set, greaterThan(0));
      final body = service.substring(set, service.indexOf('\n  }\n', set));
      expect(body, contains('readSilentMode()'));
    });

    test('every silent mode write is the three-byte one', () {
      for (final entity in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        expect(entity.readAsStringSync().contains('[0x03, enabled'), isFalse,
            reason: entity.path);
      }
    });
  });

  group('WearDetection', () {
    test('builds enable and disable commands', () {
      expect(WearDetection.buildSetCommand(true), [0x27, 0x01]);
      expect(WearDetection.buildSetCommand(false), [0x27, 0x00]);
    });

    test('parses a get response', () {
      expect(WearDetection.parseResponse([0x3A, 0xC9, 0x01]), isTrue);
      expect(WearDetection.parseResponse([0x3A, 0xC9, 0xFF]), isTrue);
      expect(WearDetection.parseResponse([0x3A, 0xC9, 0x00]), isFalse);
    });
  });

  group('TempleSerial', () {
    test('asks with the bare command byte', () {
      expect(TempleSerial.buildCommand(), [0x34]);
    });

    test('reads the 16 bytes after the status', () {
      final reply = [0x34, 0xC9, ...'S110LABL0000123A'.codeUnits, 0x00];
      expect(TempleSerial.parseResponse(reply), 'S110LABL0000123A');
    });

    test('drops padding, and treats an unset serial as none', () {
      expect(
        TempleSerial.parseResponse([0x34, 0xC9, ...'S110'.codeUnits, 0, 0]),
        'S110',
      );
      expect(TempleSerial.parseResponse([0x34, 0xC9, 0, 0, 0, 0]), isNull);
    });

    test('ignores another command\'s reply', () {
      expect(TempleSerial.parseResponse([0x37, 0xC9, 0x41, 0x42]), isNull);
    });
  });

  group('DeviceInfo', () {
    test('reads the ASCII build string out of a binary reply', () {
      final payload = <int>[
        0x02, 0x03, 0x20, 0xcf, 0x00, 0xcb,
        ...'net build time: 2024-12-28, ver 1.4.5'.codeUnits,
        0x00, 0x00, 0x00,
      ];
      expect(DeviceInfo.parseFirmware(payload), contains('ver 1.4.5'));
    });

    test('recognises the headerless build string reply by its text', () {
      final payload = <int>[
        0x02, 0x03, 0x20, 0xcf, 0x00, 0xcb,
        ...'net build time: 2024-12-28, ver 1.4.5'.codeUnits,
      ];
      expect(DeviceInfo.isFirmwareReply(payload), isTrue);
      expect(DeviceInfo.isFirmwareReply([0x2C, 0x66, 0x64, 0x64]), isFalse);
      expect(DeviceInfo.isFirmwareReply([0x25, 0x06, 0x00, 0x01]), isFalse);
      // The debug log is text as well, but it is not the answer.
      expect(
        DeviceInfo.isFirmwareReply([0xF4, ...'build ver 1.4.5'.codeUnits]),
        isFalse,
      );
    });

    test('decodes uptime as little endian seconds', () {
      expect(
        DeviceInfo.parseUptime([0x37, 0x49, 0x1a, 0x00, 0x00]),
        const Duration(seconds: 0x1a49),
      );
    });

    test('skips the status byte when the reply carries one', () {
      expect(
        DeviceInfo.parseUptime([0x37, 0xC9, 0x49, 0x1a, 0x00, 0x00]),
        const Duration(seconds: 0x1a49),
      );
    });

  });

  group('DashboardLayoutCommand', () {
    test('reproduces the byte sequence the original code hard-coded', () {
      // Legacy constants were [0x06,0x07,0x00] + [seq,0x06,mode,pane].
      expect(
        DashboardLayoutCommand.build(
          mode: DashboardMode.full,
          pane: DashboardPane.notes,
          sequence: 0x08,
        ),
        [0x06, 0x07, 0x00, 0x08, 0x06, 0x00, 0x00],
      );
      expect(
        DashboardLayoutCommand.build(
          mode: DashboardMode.dual,
          pane: DashboardPane.notes,
          sequence: 0x1E,
        ),
        [0x06, 0x07, 0x00, 0x1E, 0x06, 0x01, 0x00],
      );
      expect(
        DashboardLayoutCommand.build(
          mode: DashboardMode.minimal,
          pane: DashboardPane.notes,
          sequence: 0x31,
        ),
        // The legacy DASHBOARD_MINIMAL ended in 0x00, and this test used
        // to claim 0x05 while calling itself a reproduction of those very
        // bytes — asserting a guess against a name that promised the
        // capture. The capture wins.
        [0x06, 0x07, 0x00, 0x31, 0x06, 0x02, 0x00],
      );
    });

    test('declares a length matching the packet it produces', () {
      final command = DashboardLayoutCommand.build(
        mode: DashboardMode.dual,
        pane: DashboardPane.calendar,
        sequence: 1,
      );
      expect(command[1], command.length);
    });

    test('zeroes the pane byte on minimal, which has no room for one', () {
      // Zero, matching what the official app was observed to send — not
      // the "empty" pane id, which was a guess that looked more expressive
      // and corresponded to nothing on the wire.
      final command = DashboardLayoutCommand.build(
        mode: DashboardMode.minimal,
        pane: DashboardPane.calendar,
        sequence: 1,
      );
      expect(command[6], 0x00);
    });

    test('the chosen pane survives in the modes that have one', () {
      // The counterpart to the rule above: zeroing must apply to minimal
      // alone, or choosing a pane would quietly do nothing.
      for (final mode in [DashboardMode.full, DashboardMode.dual]) {
        final command = DashboardLayoutCommand.build(
          mode: mode,
          pane: DashboardPane.calendar,
          sequence: 1,
        );
        expect(command[6], DashboardPane.calendar.id,
            reason: '$mode dropped the pane');
      }
    });

    test('wraps the sequence into a byte', () {
      final command = DashboardLayoutCommand.build(
        mode: DashboardMode.full,
        pane: DashboardPane.news,
        sequence: 260,
      );
      expect(command[3], 260 & 0xFF);
    });
  });

  group('ZeroCalibration', () {
    test('keeps the official prelude and dashboard lock', () {
      expect(ZeroCalibration.buildPrelude(), [0x39, 0x05, 0x00, 0x5F, 0x01]);
      expect(ZeroCalibration.buildDashboardLock(),
          [0x50, 0x06, 0x00, 0x00, 0x01, 0x01]);
    });

    test('byte 3 is the sequence, byte 4 the sub-command 02', () {
      expect(ZeroCalibration.buildOpen(0x21),
          [0x10, 0x07, 0x00, 0x21, 0x02, 0x01, 0x00]);
      expect(ZeroCalibration.buildClose(0x23),
          [0x10, 0x07, 0x00, 0x23, 0x02, 0x00, 0x00]);
      expect(ZeroCalibration.buildRecord(0x1FF)[3], 0xFF);
    });

    test('only the record frame ends in 01 01, which sets the base', () {
      expect(ZeroCalibration.buildRecord(0x22),
          [0x10, 0x07, 0x00, 0x22, 0x02, 0x01, 0x01]);
      expect(ZeroCalibration.buildOpen(0x22).last, 0x00);
      expect(ZeroCalibration.buildClose(0x22).last, 0x00);
    });

    test('declares a length matching each packet', () {
      for (final packet in [
        ZeroCalibration.buildPrelude(),
        ZeroCalibration.buildDashboardLock(),
        ZeroCalibration.buildOpen(1),
        ZeroCalibration.buildRecord(2),
        ZeroCalibration.buildClose(3),
      ]) {
        expect(packet[1], packet.length, reason: '$packet');
      }
    });

    test('an answer is matched on the sequence it echoes', () {
      expect(
        ZeroCalibration.isAccepted([0x10, 0x06, 0x00, 0x22, 0x02, 0xC9], 0x22),
        isTrue,
      );
      // The answer to the opening frame must not pass for the record's.
      expect(
        ZeroCalibration.isAccepted([0x10, 0x06, 0x00, 0x21, 0x02, 0xC9], 0x22),
        isFalse,
      );
      expect(
        ZeroCalibration.isAccepted([0x10, 0x06, 0x00, 0x22, 0x02, 0xCA], 0x22),
        isFalse,
      );
      expect(ZeroCalibration.isAccepted([0x10, 0x06], 0x22), isFalse);
    });

    test('the wearer confirms with a single tap, F5 01', () {
      expect(ZeroCalibration.isWearerTap([0xF5, 0x01]), isTrue);
      expect(ZeroCalibration.isWearerTap([0xF5, 0x00]), isFalse);
      expect(ZeroCalibration.isWearerTap([0x10, 0x01]), isFalse);
    });
  });

  group('Head pitch (#p)', () {
    /// A reply as the firmware sends it: the text, its NUL, then whatever
    /// was left in the 20-byte buffer.
    List<int> reply(String text, {int filler = 0x00}) {
      final bytes = [...text.codeUnits, 0x00];
      while (bytes.length < 20) {
        bytes.add(filler);
      }
      return bytes;
    }

    test('is the two ASCII bytes "#p"', () {
      expect(HeadPitch.buildCommand(), [0x23, 0x70]);
    });

    test('reads a positive pitch in hundredths of a degree', () {
      expect(HeadPitch.parse(reply('pitch: 1234')), 1234);
      expect(HeadPitch.parse(reply('pitch: 0')), 0);
    });

    test('reads a negative pitch', () {
      expect(HeadPitch.parse(reply('pitch: -275')), -275);
      expect(HeadPitch.parse(reply('pitch: -9000')), -9000);
    });

    test('does not read past the NUL', () {
      expect(HeadPitch.parse(reply('pitch: 42', filler: 0x37)), 42);
    });

    test('refuses a cut-off frame, whose number may have lost digits', () {
      // "pitch: 1234" cut after two digits would otherwise read as 0.12°.
      expect(HeadPitch.parse('pitch: 12'.codeUnits), isNull);
      expect(HeadPitch.parse('pitch: '.codeUnits), isNull);
      expect(HeadPitch.parse('pitc'.codeUnits), isNull);
      expect(HeadPitch.parse([...'pitch: -'.codeUnits, 0x00]), isNull);
      expect(HeadPitch.parse(const []), isNull);
    });

    test('refuses noise', () {
      expect(HeadPitch.parse(reply('pitch: 12a')), isNull);
      expect(HeadPitch.parse(reply('pitch: 1 2')), isNull);
      expect(HeadPitch.parse(reply('pitch: +12')), isNull);
      expect(HeadPitch.parse(reply('pitch:12')), isNull);
      expect(HeadPitch.parse(reply('Pitch: 12')), isNull);
      expect(HeadPitch.parse(reply(' pitch: 12')), isNull);
      // An arcsine never leaves ±90°.
      expect(HeadPitch.parse(reply('pitch: 9001')), isNull);
      expect(HeadPitch.parse(reply('pitch: -2147483648')), isNull);
    });

    test('is told apart from the other headerless replies', () {
      final pitch = reply('pitch: 310');
      expect(HeadPitch.isReply(pitch), isTrue);
      expect(DeviceInfo.isFirmwareReply(pitch), isFalse);

      final build = <int>[
        0x02, 0x03, 0x20, 0xcf, 0x00, 0xcb,
        ...'net build time: 2024-12-28, ver 1.4.5'.codeUnits,
      ];
      expect(HeadPitch.isReply(build), isFalse);
      // The glasses' debug log may well print the pitch: it is not a reply.
      expect(HeadPitch.isReply([0xF4, ...reply('pitch: 310')]), isFalse);
      // Nor is a heartbeat or a touchpad event.
      expect(HeadPitch.isReply([0x25, 0x06, 0x00, 0x01, 0x04, 0x01]), isFalse);
      expect(HeadPitch.isReply([0xF5, 0x02]), isFalse);
    });
  });
}
