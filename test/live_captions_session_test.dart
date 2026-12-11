import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/models/g1/translate.dart';
import 'package:g1_extended/services/glasses_microphone.dart';
import 'package:g1_extended/services/live_captions_session.dart';

/// Live captions on the translation screen, as the firmware 1.6.6 draws it
/// (analysed, and verified in emulation with speech in the emulated
/// microphone and the emulated head tilted): one text in one box. From and
/// to the same language, the 0F text whatever the head does, and 0D never;
/// translating, 0D head level and 0F head up.
void main() {
  late List<List<int>> sent;
  late DateTime now;

  setUp(() {
    sent = [];
    now = DateTime(2026, 12, 11, 12);
    LensStrings.use(LensLanguage.french);
  });
  tearDown(() => LensStrings.use(LensLanguage.english));

  CaptionsSession session({
    String from = 'fr',
    String to = 'fr',
    CaptionsTranslate? translate,
    CaptionsSend? send,
  }) =>
      CaptionsSession(
        display: Translate(
          fromLanguage: TranslateLanguages.forCode(from),
          toLanguage: TranslateLanguages.forCode(to),
        ),
        from: from,
        to: to,
        send: send ??
            (frame) async {
              sent.add(frame);
              return true;
            },
        translate: translate,
        clock: () => now,
      );

  String textOf(List<int> frame) => utf8.decode(frame.sublist(7));
  List<String> texts(int command) =>
      [for (final f in sent) if (f[0] == command) textOf(f)];

  group('Same language', () {
    test('what is heard goes to 0F, the text the lens draws, and never 0D',
        () async {
      final s = session()..start(tick: false);
      await s.heard('bonjour simon');
      await s.idle;

      expect(texts(0x0F), ['bonjour simon']);
      expect(texts(0x0D), isEmpty);
    });

    test('a closed sentence stays above the one being spoken', () async {
      final s = session()..start(tick: false);
      await s.heard('bonjour simon', isFinal: true);
      await s.idle;
      await s.heard('ceci est un essai');
      await s.idle;

      expect(s.transcript, 'bonjour simon ceci est un essai');
      expect(texts(0x0F).last, Translate.layout(s.transcript));
    });

    test('Home Assistant\'s hearing of a sentence takes Vosk\'s place',
        () async {
      final s = session()..start(tick: false);
      await s.heard('l\'état calcul du serveur', isFinal: true);
      await s.heard('et puis');
      await s.heard('l\'état actuel du serveur',
          isFinal: true, revises: 'l\'état calcul du serveur');
      await s.idle;

      expect(s.transcript, 'l\'état actuel du serveur et puis');
      expect(texts(0x0F).last, Translate.layout(s.transcript));
      expect(s.report.revisions, 1);
      expect(s.report.sentences, 1, reason: 'a revision is not a sentence');

      // A sentence no longer in the transcript is not brought back.
      await s.heard('autre chose', isFinal: true, revises: 'disparu');
      expect(s.transcript, 'l\'état actuel du serveur et puis');
    });

    test('partials pile up while a write waits: only the latest goes out',
        () async {
      final gate = Completer<void>();
      final s = session(send: (frame) async {
        sent.add(frame);
        if (sent.length == 1) await gate.future;
        return true;
      })
        ..start(tick: false);

      await s.heard('un');
      await s.heard('un deux');
      await s.heard('un deux trois');
      gate.complete();
      await s.idle;

      expect(texts(0x0F), ['un', 'un deux trois']);
    });
  });

  group('Translating', () {
    test('the original to 0F (head up), the translation to 0D (head level)',
        () async {
      final s = session(
        from: 'en',
        to: 'fr',
        translate: (text) async => 'bonjour',
      )..start(tick: false);
      await s.heard('hello');
      await s.idle;

      expect(texts(0x0F), ['hello']);
      expect(texts(0x0D), ['bonjour']);
      expect(s.report.translations, 1);
    });

    test('no translation to be had: the original goes to 0D as well',
        () async {
      final s = session(
        from: 'en',
        to: 'fr',
        translate: (text) async => null,
      )..start(tick: false);
      await s.heard('hello');
      await s.idle;

      expect(texts(0x0D), ['hello']);
      expect(s.report.translationFailures, 1);
    });

    test('a translation that throws is a failure, not a lost caption',
        () async {
      final s = session(
        from: 'en',
        to: 'fr',
        translate: (text) async => throw StateError('no model'),
      )..start(tick: false);
      await s.heard('hello');
      await s.idle;

      expect(texts(0x0D), ['hello']);
    });
  });

  group('Lens messages', () {
    test('no audio after five seconds: said in the text the lens draws, once',
        () async {
      final s = session()..start(tick: false);
      now = now.add(const Duration(seconds: 4));
      s.check();
      await s.idle;
      expect(sent, isEmpty);

      now = now.add(const Duration(seconds: 2));
      s.check();
      s.check();
      await s.idle;

      expect(texts(0x0F),
          [Translate.layout(LensText.captionsNoAudio.text)]);
      expect(s.report.lensMessages, ['captionsNoAudio']);
    });

    test('translating, a message goes to both texts', () async {
      final s = session(from: 'en', to: 'fr')..start(tick: false);
      now = now.add(const Duration(seconds: 6));
      s.check();
      await s.idle;

      final message = Translate.layout(LensText.captionsNoAudio.text);
      expect(texts(0x0F), [message]);
      expect(texts(0x0D), [message]);
    });

    test('audio but nothing recognised: the lens says the microphone works',
        () async {
      final s = session()..start(tick: false);
      for (var i = 0; i < 11; i++) {
        now = now.add(const Duration(seconds: 1));
        s.audio(packets: 10, pcmBytes: 32000);
        s.check();
      }
      await s.idle;

      expect(texts(0x0F),
          [Translate.layout(LensText.captionsNothingHeard.text)]);
    });

    test('audio that stops is said too, and a text replaces the message',
        () async {
      final s = session()..start(tick: false);
      s.audio(packets: 10, pcmBytes: 32000);
      await s.heard('bonjour');
      now = now.add(const Duration(seconds: 6));
      s.check();
      await s.idle;
      expect(texts(0x0F).last,
          Translate.layout(LensText.captionsNoAudio.text));

      s.audio(packets: 10, pcmBytes: 32000);
      await s.heard('bonjour simon');
      await s.idle;
      expect(texts(0x0F).last, 'bonjour simon');
    });

    test('a refused microphone is said at once', () async {
      final s = session()..start(tick: false);
      s.microphone(MicrophoneState.refused);
      await s.idle;

      expect(texts(0x0F),
          [Translate.layout(LensText.captionsNoAudio.text)]);
      expect(s.report.microphone, 'refused');
    });

    test('every message fits the caption box', () {
      for (final message in [
        LensText.captionsNoAudio,
        LensText.captionsNothingHeard,
      ]) {
        for (final language in LensLanguage.values) {
          final laid =
              Translate.layout(LensStrings.textIn(language, message));
          expect(laid.split('\r').length,
              lessThanOrEqualTo(Translate.maxLines),
              reason: '${language.name} ${message.name}');
        }
      }
    });
  });

  group('Report', () {
    test('counts the microphone, the audio, the text and the frames, never '
        'the words', () async {
      SharedPreferences.setMockInitialValues({});
      final s = session(from: 'en', to: 'fr', translate: (t) async => 'salut')
        ..start(tick: false);
      s.microphone(MicrophoneState.opening);
      now = now.add(const Duration(milliseconds: 700));
      s.microphone(MicrophoneState.live);
      s.audio(packets: 3, pcmBytes: 9600);
      await s.heard('hello there', isFinal: true);
      await s.idle;
      s.close();

      final json = s.report.toJson();
      expect(json['microphoneLive'], isTrue);
      expect(json['firstAudioAfterMs'], 700);
      expect(json['audioPackets'], 3);
      expect(json['texts'], 1);
      expect(json['sentences'], 1);
      expect(json['longestTextChars'], 'hello there'.length);
      expect(json['framesSent'], {'0F': 1, '0D': 1});
      final encoded = jsonEncode(json);
      expect(encoded.contains('hello'), isFalse);
      expect(encoded.contains('salut'), isFalse);

      await CaptionsReportStore.save(s.report);
      expect((await CaptionsReportStore.load())!['audioPackets'], 3);
    });

    test('nothing is written once closed', () async {
      final s = session()..start(tick: false);
      s.close();
      await s.heard('bonjour');
      now = now.add(const Duration(seconds: 30));
      s.check();
      await s.idle;

      expect(sent, isEmpty);
    });
  });
}
