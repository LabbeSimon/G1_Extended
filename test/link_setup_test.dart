import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:g1_extended/models/g1/command_guard.dart';
import 'package:g1_extended/models/g1/link_setup.dart';

void main() {
  group('4D, the frame that lets a temple send', () {
    test('is 4D FB, as the official app writes it', () {
      expect(LinkSetup.buildInit(), [0x4D, 0xFB]);
    });

    test('is answered 4D C9', () {
      expect(LinkSetup.isInitReply([0x4D, 0xC9, 0, 0]), isTrue);
      expect(LinkSetup.isInitReply([0x4D, 0xCA]), isFalse);
      expect(LinkSetup.isInitReply([0x4E, 0x4E, 0x00]), isFalse);
    });

    test('passes the guard', () {
      expect(CommandGuard.refusal(LinkSetup.buildInit()), isNull);
    });

    test('a low MTU alone would leave the glasses silent', () {
      expect(LinkSetup.mtuEnablesNotifications(99), isFalse);
      expect(LinkSetup.mtuEnablesNotifications(100), isTrue);
    });
  });

  group('MTU', () {
    test('the app never asks for the one that switches work mode', () {
      expect(LinkSetup.forbiddenMtu, 498);
      expect(LinkSetup.isSafeRequest(LinkSetup.requestedMtu), isTrue);
      expect(LinkSetup.isSafeRequest(498), isFalse);
      // And high enough to open the temple's notifications by itself.
      expect(LinkSetup.mtuEnablesNotifications(LinkSetup.requestedMtu), isTrue);
    });

    test('every MTU request in the app is the LinkSetup one', () {
      for (final entity in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final source = entity.readAsStringSync();
        for (final call in RegExp(r'requestMtu\(([^)]*)\)').allMatches(source)) {
          expect(call.group(1), 'LinkSetup.requestedMtu',
              reason: '${entity.path}: ${call.group(0)}');
        }
      }
    });

    test('the glasses are connected without the plugin\'s own MTU request',
        () {
      final source = File('lib/models/g1/glass.dart').readAsStringSync();
      final connect = RegExp(r'device\.connect\(([^;]*)\);').firstMatch(source);
      expect(connect, isNotNull);
      expect(connect!.group(1), contains('mtu: null'));
    });

    test('setup asks for the MTU, then writes 4D', () {
      final source = File('lib/models/g1/glass.dart').readAsStringSync();
      final setup = source.indexOf('Future<void> _runConnectionSetup()');
      final mtu = source.indexOf('requestMtu(', setup);
      final init = source.indexOf('_sendInit(', setup);
      expect(mtu, greaterThan(setup));
      expect(init, greaterThan(mtu));
    });
  });
}
