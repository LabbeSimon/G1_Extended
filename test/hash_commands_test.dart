import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:g1_extended/models/g1/calendar.dart';
import 'package:g1_extended/models/g1/dashboard_panel.dart';
import 'package:g1_extended/models/g1/glasses_settings.dart';
import 'package:g1_extended/models/g1/hash_commands.dart';
import 'package:g1_extended/models/g1/navigation.dart';
import 'package:g1_extended/models/g1/note.dart';
import 'package:g1_extended/models/g1/notification.dart';
import 'package:g1_extended/models/g1/teleprompter.dart';
import 'package:g1_extended/models/g1/text.dart';
import 'package:g1_extended/models/g1/translate.dart';

/// Text that would drive the glasses if it reached them unchanged: the
/// firmware (analysed, 1.6.6) runs `#1@`…`#5@` and `#cmd@` wherever they
/// appear in a frame.
const List<String> trapped = [
  'Code: #cmd@71@0',
  'see #cmd@23@0 now',
  '#1@title@message',
  'a#2@1',
  'b #3@4',
  '#4@9 and #5@1@2',
  'end with #cmd@',
];

/// True when [bytes] holds a searched-for sequence anywhere, zero bytes or
/// not: stricter than the firmware, which stops at the first zero.
bool holdsSequence(List<int> bytes) {
  final text = latin1.decode(bytes.map((b) => b & 0xFF).toList());
  return HashCommands.searchedAnywhere.any(text.contains);
}

void expectClean(Iterable<List<int>> frames, String what) {
  final all = <int>[];
  for (final frame in frames) {
    expect(holdsSequence(frame), isFalse, reason: '$what: a frame holds one');
    expect(HashCommands.searchedSequenceIn(frame), isNull, reason: what);
    all.addAll(frame);
  }
  // Glued back together, as a sequence cut between two packets would be.
  expect(holdsSequence(all), isFalse, reason: '$what: across packets');
}

void main() {
  group('neutralize', () {
    test('breaks every sequence the firmware searches for', () {
      for (final sequence in HashCommands.searchedAnywhere) {
        final out = HashCommands.neutralize('x${sequence}9');
        expect(out.contains(sequence), isFalse, reason: sequence);
        expect(out, 'x# ${sequence.substring(1)}9');
      }
    });

    test('keeps the # and adds one ASCII space, drawn by the built-in font',
        () {
      final bytes = HashCommands.encode('#cmd@71@0');
      expect(bytes, '# cmd@71@0'.codeUnits);
      // One byte: no packet boundary can cut it in half.
      expect(HashCommands.separator.codeUnits, [0x20]);
    });

    test('is stable when applied twice', () {
      const text = 'a #cmd@1@0 b #3@4';
      final once = HashCommands.neutralize(text);
      expect(HashCommands.neutralize(once), once);
    });

    test('leaves any other # alone', () {
      const plain = '#hashtag, #1 priority, C# and #6@x, #CMD@1';
      expect(HashCommands.neutralize(plain), plain);
    });

    test('breaks back-to-back sequences', () {
      final out = HashCommands.neutralize('#cmd@#1@#cmd@');
      for (final s in HashCommands.searchedAnywhere) {
        expect(out.contains(s), isFalse);
      }
    });
  });

  group('what the firmware would intercept', () {
    test('a sequence anywhere in a binary frame', () {
      final frame = [0x4B, 0x01, 0x03, 0x01, ...utf8.encode('xx#cmd@71@0')];
      expect(HashCommands.firmwareWouldIntercept(frame), '#cmd@');
    });

    test('nothing after the first zero byte', () {
      final frame = [0x4B, 0x01, 0x03, 0x00, ...utf8.encode('#cmd@71@0')];
      expect(HashCommands.firmwareWouldIntercept(frame), isNull);
    });

    test('two-letter commands only at the start of a frame', () {
      expect(HashCommands.firmwareWouldIntercept('#p'.codeUnits), '#p');
      expect(HashCommands.firmwareWouldIntercept([0x4E, ...'#p'.codeUnits]),
          isNull);
    });

    test('#c only as the whole frame', () {
      expect(HashCommands.firmwareWouldIntercept('#c'.codeUnits), '#c');
      expect(HashCommands.firmwareWouldIntercept('#cx'.codeUnits), isNull);
    });

    test('a sequence cut between two frames is two harmless frames', () {
      expect(HashCommands.searchedSequenceIn([0x4B, 1, 2, 1, ...'ab#cm'.codeUnits]),
          isNull);
      expect(HashCommands.searchedSequenceIn([0x4B, 1, 2, 2, ...'d@71@0'.codeUnits]),
          isNull);
    });

    test('the unprotected notification would have been run', () {
      // What the app sent before: the JSON as is, chunk 1 onwards with no
      // zero byte before the text.
      final json = utf8.encode('{"message":"#cmd@71@0"}');
      expect(HashCommands.searchedSequenceIn([0x4B, 1, 2, 1, ...json]), '#cmd@');
    });
  });

  group('every text builder', () {
    NCSNotification notification(String message) => NCSNotification(
          msgId: 7,
          appIdentifier: 'org.example',
          title: message,
          subtitle: message,
          message: message,
          displayName: message,
        );

    test('notifications (0x4B), sequences cut at every chunk boundary',
        () async {
      for (final text in trapped) {
        // Shift the text one byte at a time so that, somewhere, the
        // sequence straddles the 176-byte chunk boundary.
        for (var pad = 0; pad < 200; pad += 7) {
          final chunks = await G1Notification(
            ncsNotification: notification('${'x' * pad}$text'),
          ).constructNotification();
          expectClean(chunks, 'notification "$text" +$pad');
        }
      }
    });

    test('text and AI answers (0x4E)', () {
      for (final text in trapped) {
        final message = TextMessage('${'word ' * 60}$text ${'more ' * 60}');
        expectClean(message.constructSendText(), 'text "$text"');
        expectClean([message.constructStreamingText()], 'stream "$text"');
      }
    });

    test('notes (0x1E)', () {
      for (final text in trapped) {
        final note = Note(noteNumber: 1, name: text, text: text);
        expectClean([note.buildAddCommand()], 'note "$text"');
      }
    });

    test('teleprompter (0x09)', () {
      for (final text in trapped) {
        expectClean([
          TeleprompterProtocol.start(
            seq: 1,
            packetCount: 2,
            packetIndex: 1,
            mode: TeleprompterMode.values.first,
            progress: 0,
            text: text,
          ),
          TeleprompterProtocol.screen(
            seq: 2,
            packetCount: 2,
            packetIndex: 2,
            progress: 50,
            text: text,
          ),
        ], 'teleprompter "$text"');
      }
    });

    test('navigation (0x0A)', () {
      for (final text in trapped) {
        expectClean([
          NavigationProtocol.route(
            seq: 1,
            icon: 1,
            remainingTime: text,
            remainingDistance: text,
            roadName: text,
            nextDirectionDistance: text,
            speed: text,
          ),
          NavigationProtocol.arrive(seq: 2, text: text),
        ], 'navigation "$text"');
      }
    });

    test('translation and captions (0x0D, 0x0F)', () {
      for (final text in trapped) {
        final tr = Translate(
          fromLanguage: TranslateLanguages.FRENCH,
          toLanguage: TranslateLanguages.ENGLISH,
        );
        final long = '${'mot ' * 50}$text';
        expectClean([
          ...tr.buildOriginalCommand(long),
          ...tr.buildTranslatedCommand(long),
        ], 'translation "$text"');
      }
    });

    test('calendar (0x06)', () {
      for (final text in trapped) {
        expectClean([
          CalendarItem(name: text, time: text, location: text)
              .constructDashboardCalendarItem(),
        ], 'calendar "$text"');
      }
    });

    test('dashboard cards (news, Spotify, custom cards)', () {
      for (final text in trapped) {
        expectClean(
          DashboardNews.write(
            mode: DashboardMode.dual,
            slot: 1,
            card: NewsCard(source: text, text: '${'x' * 150}$text'),
          ),
          'card "$text"',
        );
      }
    });
  });
}
