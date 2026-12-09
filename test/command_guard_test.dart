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

  group('dangerous commands', () {
    // The list from the firmware 1.6.6 notes, written out frame by frame so
    // that shrinking CommandGuard.dangerous cannot go unnoticed.
    final listed = <String, List<int>>{
      '17': [0x17],
      '26 05 00 seq 01': [0x26, 0x05, 0x00, 0x09, 0x01],
      '26 06 00 seq 04 g': [0x26, 0x06, 0x00, 0x09, 0x04, 0x20],
      '47': [0x47],
      '#c': '#c'.codeUnits,
      '#h2': '#h2'.codeUnits,
      '#h1': '#h1'.codeUnits,
      '#b': '#b'.codeUnits,
      '#b3': '#b3'.codeUnits,
      '#o': '#o'.codeUnits,
      '#s': '#s'.codeUnits,
      '#s1': '#s1'.codeUnits,
      '#d11': '#d11'.codeUnits,
      '#cmd@71@0': '#cmd@71@0'.codeUnits,
      '#cmd@23@0': '#cmd@23@0'.codeUnits,
      '#cmd@4@': '#cmd@4@'.codeUnits,
      '#r': '#r'.codeUnits,
      '#j1': '#j1'.codeUnits,
      '#2@1 in a text frame': [0x4E, 0x01, ...'x#2@1'.codeUnits],
    };

    test('are all refused', () {
      listed.forEach((name, frame) {
        expect(CommandGuard.refusal(frame), isNotNull, reason: name);
      });
    });

    test('each entry of the list refuses its own example', () {
      for (final command in CommandGuard.dangerous) {
        expect(CommandGuard.refusal(command.example), isNotNull,
            reason: command.name);
      }
    });

    test('47 passes only on the unpair path, and nothing else does', () {
      expect(CommandGuard.refusal([0x47], allow: ExplicitCommand.unpair),
          isNull);
      listed.forEach((name, frame) {
        if (name == '47') return;
        expect(CommandGuard.refusal(frame, allow: ExplicitCommand.unpair),
            isNotNull,
            reason: '$name must stay refused on the unpair path');
      });
    });

    test('other # commands pass only when they merely read', () {
      for (final read in ['#p', '#t', '#v', '#y', '#g', '#k']) {
        expect(CommandGuard.refusal(read.codeUnits), isNull, reason: read);
      }
      for (final other in ['#a', '#e', '#f', '#i5', '#u30', '#l', '#h', '#px']) {
        expect(CommandGuard.refusal(other.codeUnits), isNotNull, reason: other);
      }
    });

    test('settings that look close are not caught', () {
      // 26/02 display position, 26/05 double tap, 26/08 voice wake-up.
      expect(CommandGuard.refusal([0x26, 0x08, 0x00, 1, 0x02, 1, 4, 5]), isNull);
      expect(CommandGuard.refusal([0x26, 0x06, 0x00, 1, 0x05, 2]), isNull);
      expect(CommandGuard.refusal([0x26, 0x06, 0x00, 1, 0x08, 1]), isNull);
    });

    test('the unpair path is used once, in the confirmed unpair only', () {
      final users = <String>[];
      for (final entity in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final path = entity.path.replaceAll('\\', '/');
        if (path == 'lib/models/g1/command_guard.dart') continue;
        final source = entity.readAsStringSync();
        if (source.contains('ExplicitCommand.')) users.add(path);
      }
      expect(users, ['lib/services/glasses_settings_service.dart']);

      final service =
          File('lib/services/glasses_settings_service.dart').readAsStringSync();
      final unpair = service.indexOf('Future<void> unpair()');
      final end = service.indexOf('\n  }\n', unpair);
      final uses = 'ExplicitCommand.unpair'.allMatches(service).toList();
      expect(uses, isNotEmpty);
      for (final use in uses) {
        expect(use.start, inInclusiveRange(unpair, end),
            reason: 'ExplicitCommand.unpair outside unpair()');
      }

      // unpair() itself is only reached from the confirmation dialog.
      final callers = <String>[];
      for (final entity in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        if (entity.readAsStringSync().contains('.unpair()')) {
          callers.add(entity.path.replaceAll('\\', '/'));
        }
      }
      expect(callers, ['lib/screens/settings/device_information_screen.dart']);
      final screen = File(callers.single).readAsStringSync();
      final confirm = screen.indexOf('Future<void> _confirmUnpair()');
      final dialog = screen.indexOf('showDialog', confirm);
      final call = screen.indexOf('.unpair()', confirm);
      expect(dialog, greaterThan(confirm));
      expect(call, greaterThan(dialog));
    });

    test('no frame of them is built anywhere but the unpair builder', () {
      final builders = <String>[];
      for (final entity in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final path = entity.path.replaceAll('\\', '/');
        // The two files that list them in order to refuse them.
        if (path == 'lib/models/g1/command_guard.dart' ||
            path == 'lib/models/g1/hash_commands.dart') {
          continue;
        }
        final source = entity.readAsStringSync();
        if (RegExp(r'\[\s*0x(17|47)\s*[,\]]').hasMatch(source) ||
            RegExp(r"""['"]#(c|h\d|b|o|s|d|r|j)""").hasMatch(source)) {
          builders.add(path);
        }
      }
      expect(builders, ['lib/models/g1/device_information.dart']);
    });
  });
}
