import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:g1_extended/models/g1/bmp.dart';
import 'package:g1_extended/models/g1/command_routing.dart';
import 'package:g1_extended/models/g1/dashboard_panel.dart';
import 'package:g1_extended/models/g1/glasses_settings.dart';
import 'package:g1_extended/models/g1/navigation.dart';
import 'package:g1_extended/models/g1/note.dart';
import 'package:g1_extended/models/g1/notification.dart';
import 'package:g1_extended/models/g1/teleprompter.dart';
import 'package:g1_extended/models/g1/text.dart';
import 'package:g1_extended/models/g1/translate.dart';
import 'package:g1_extended/services/lens_emulator.dart';
import 'package:g1_extended/services/teleprompter_tracker.dart';

/// Analysed in the firmware 1.6.6: a frame over 256 bytes is dropped on
/// arrival, with no answer. A write cannot exceed the MTU this app asks for
/// (251) less three either. No builder may produce one, whatever it is fed.
void main() {
  const limit = CommandRouting.maxFrameLength;
  const write = 248;

  final latin = List.generate(400, (i) => 'mot$i').join(' ');
  final accented = 'é' * 600;
  final chinese = '你好世界' * 150;

  void fits(Iterable<List<int>> frames, {int max = limit, String? what}) {
    for (final frame in frames) {
      expect(frame.length, lessThanOrEqualTo(max), reason: what);
    }
  }

  group('text 0x4E', () {
    for (final (name, text) in [
      ('latin', latin),
      ('accented', accented),
      ('chinese', chinese),
    ]) {
      test('$name text, at every line width', () {
        for (final width in [20, 25, 40]) {
          final message = TextMessage(text, charactersPerLine: width);
          fits(message.constructSendText(), max: write, what: '$name $width');
          fits(message.constructStreamingText(),
              max: write, what: '$name $width streaming');
        }
      });
    }

    test('a page too long for one frame goes in numbered pieces that '
        'reassemble into the page', () {
      final packets =
          TextMessage(chinese, charactersPerLine: 40).constructStreamingText();
      expect(packets.length, greaterThan(1));
      for (var i = 0; i < packets.length; i++) {
        expect(packets[i][2], packets.length);
        expect(packets[i][3], i);
      }
      expect(TextMessage.endsPage(packets.first), isFalse);
      expect(TextMessage.endsPage(packets.last), isTrue);

      final emulator = LensEmulator();
      for (final packet in packets) {
        emulator.consume(packet);
      }
      final page = utf8.decode([
        for (final packet in packets) ...packet.sublist(TextMessage.headerLength),
      ]);
      expect(emulator.state.text, page);
    });

    test('a page of Latin text is still one frame', () {
      final packets =
          TextMessage(latin, charactersPerLine: 40).constructSendText();
      expect(packets.every(TextMessage.endsPage), isTrue);
    });
  });

  test('notifications 0x4B', () async {
    final chunks = await G1Notification(
      ncsNotification: NCSNotification(
        msgId: 1,
        action: 0,
        type: 0,
        appIdentifier: 'org.example',
        title: chinese,
        subtitle: '',
        message: chinese,
        displayName: 'Example',
      ),
    ).constructNotification();
    fits(chunks, max: write);
  });

  group('quick notes 0x1E', () {
    test('a long note is cut to fit, between characters', () {
      for (final text in [latin, accented, chinese]) {
        final frame =
            Note(noteNumber: 1, name: chinese, text: text).buildAddCommand();
        expect(frame.length, lessThanOrEqualTo(Note.maxFrameLength));
        // The single length byte matches what is really there.
        final nameLength = frame[11];
        final textLength = frame[12 + nameLength];
        expect(12 + nameLength + 2 + textLength, frame.length);
        final body = frame.sublist(14 + nameLength);
        expect(() => utf8.decode(body), returnsNormally);
        expect(utf8.decode(body), endsWith('…'));
      }
    });

    test('a short note is left alone', () {
      final frame = Note(noteNumber: 2, name: 'Shopping', text: 'milk, eggs')
          .buildAddCommand();
      expect(utf8.decode(frame.sublist(frame.length - 10)), 'milk, eggs');
    });
  });

  group('teleprompter 0x09', () {
    for (final (name, script) in [
      ('latin', latin),
      ('chinese', chinese),
    ]) {
      test('$name script, wrapped as the teleprompter screen wraps it', () {
        final lines = [
          for (final line in ScriptLines.wrap(script, width: 36)) line.text,
        ];
        for (final top in [0, 3, lines.length - 2]) {
          final packets = TeleprompterProtocol.screenPackets(lines, top);
          for (var i = 0; i < packets.length; i++) {
            fits([
              TeleprompterProtocol.screen(
                seq: 1,
                packetCount: packets.length,
                packetIndex: i + 1,
                progress: 50,
                text: packets[i],
              ),
            ], max: write);
          }
        }
      });
    }

    test('Latin keeps the official three-then-two split', () {
      final lines = [
        for (final line in ScriptLines.wrap(latin, width: 36)) line.text,
      ];
      expect(TeleprompterProtocol.screenPackets(lines, 0), hasLength(2));
    });
  });

  test('navigation 0x0A', () {
    fits([
      NavigationProtocol.route(
        seq: 1,
        icon: 3,
        remainingTime: chinese,
        remainingDistance: chinese,
        roadName: chinese,
        nextDirectionDistance: chinese,
        speed: chinese,
      ),
    ]);
  });

  test('translation 0x0D / 0x0F', () {
    final translate = Translate(
      fromLanguage: TranslateLanguages.ENGLISH,
      toLanguage: TranslateLanguages.FRENCH,
    );
    fits(translate.buildOriginalCommand(chinese));
    fits(translate.buildTranslatedCommand(chinese));
  });

  test('dashboard news 0x06', () {
    fits(DashboardNews.write(
      mode: DashboardMode.dual,
      slot: 1,
      card: NewsCard(source: chinese, text: chinese),
    ));
  });

  test('bitmap 0x15, its first packet included', () {
    final first = BmpPacket(seq: 0, data: List.filled(194, 0)).build()
      ..insertAll(2, [0x00, 0x1c, 0x00, 0x00]);
    fits([first, BmpPacket(seq: 1, data: List.filled(194, 0)).build()]);
  });
}
