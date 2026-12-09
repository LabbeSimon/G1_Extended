import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:g1_extended/models/g1/command_guard.dart';
import 'package:g1_extended/models/g1/glasses_settings.dart';
import 'package:g1_extended/models/g1/notification.dart';

void main() {
  group('frames the firmware would take for a # command', () {
    test('a header byte 0x23 followed by text is refused', () {
      // Chunk 0x23 of a notification whose text happens to go on "1@".
      final frame = [0x4B, 0x01, 0x30, 0x23, ...utf8.encode('1@gmail.com')];
      expect(CommandGuard.refusal(frame), isNotNull);
    });

    test('binary payloads holding a sequence are refused', () {
      final bitmap = [0x15, 0x05, ...'\x01#cmd@71@0\x02'.codeUnits];
      expect(CommandGuard.refusal(bitmap), isNotNull);
    });

    test('a sequence after the first zero byte is harmless', () {
      final frame = [0x4E, 0x01, 0x01, 0x00, ...utf8.encode('#cmd@71@0')];
      expect(CommandGuard.refusal(frame), isNull);
    });

    test('ordinary commands pass', () {
      expect(CommandGuard.refusal([0x2C, 0x01]), isNull);
      expect(CommandGuard.refusal(HeadPitch.buildCommand()), isNull);
      expect(CommandGuard.refusal([0x25, 0x06, 0x00, 0x01, 0x04, 0x01]),
          isNull);
    });
  });

  group('4C, clearing a notification', () {
    test('carries the id on four bytes, most significant first', () {
      expect(ClearNotification.build(0x01020304), [0x4C, 1, 2, 3, 4]);
      expect(ClearNotification.build(7), [0x4C, 0, 0, 0, 7]);
    });

    test('is refused without its id', () {
      expect(CommandGuard.refusal([0x4C]), isNotNull);
      expect(CommandGuard.refusal([0x4C, 0, 0, 7]), isNotNull);
      expect(CommandGuard.refusal(ClearNotification.build(7)), isNull);
    });
  });

  group('the guard sits on the only write path', () {
    test('Glass.sendData asks the guard before writing', () {
      final source = File('lib/models/g1/glass.dart').readAsStringSync();
      final send = source.indexOf('Future<bool> sendData(');
      final guard = source.indexOf('CommandGuard.refusal(', send);
      final write = source.indexOf('uartTx!.write(', send);
      expect(send, greaterThan(0));
      expect(guard, greaterThan(send));
      expect(write, greaterThan(guard));
    });

    test('no other code writes to a characteristic', () {
      final writers = <String>[];
      for (final entity in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final source = entity.readAsStringSync();
        // flutter_blue_plus writes take a withoutResponse flag; nothing
        // else in the app does.
        if (RegExp(r'\.write\([^;]*withoutResponse').hasMatch(source) ||
            RegExp(r'uartTx\??!?\.write\(').hasMatch(source)) {
          writers.add(entity.path.replaceAll('\\', '/'));
        }
      }
      expect(writers, ['lib/models/g1/glass.dart']);
    });
  });
}
