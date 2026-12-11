import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/models/media_session.dart';
import 'package:g1_extended/models/now_playing_card.dart';
import 'package:g1_extended/models/speech_model.dart';
import 'package:g1_extended/models/yes_no.dart';
import 'package:g1_extended/services/assistant_questions.dart';
import 'package:g1_extended/services/notification_history.dart';
import 'package:g1_extended/services/open_meteo_weather_service.dart';
import 'package:g1_extended/services/voice_command_runner.dart';
import 'package:g1_extended/services/vosk_model_manager.dart';
import 'package:g1_extended/utils/glasses_text.dart';
import 'package:g1_extended/utils/lens_font.dart';
import 'package:g1_extended/utils/lens_layout.dart';

/// Values as long as the ones the app fills in, or longer.
const Map<String, Object> _samples = {
  'slot': 4,
  'message': 'OK, à tout de suite',
  'who': 'Jean-Baptiste',
  'number': '+33612345678',
  'model': 'claude-haiku-4-5-20251001',
  'status': 503,
  'state': 'En pause',
  'source': 'YouTube Music',
  'count': 59,
  'scripts': 'devanagari ou géorgien',
  'how': 'à voix haute · appui D · tête levée',
};

Set<String> _placeholders(String text) => RegExp(r'\{([a-zA-Z]+)\}')
    .allMatches(text)
    .map((m) => m.group(1)!)
    .toSet();

/// Each name in [LensText.weekdays] and [LensText.months] is its own value.
const Set<LensText> _lists = {LensText.weekdays, LensText.months};

void main() {
  tearDown(() => LensStrings.use(LensLanguage.english));

  group('Every text', () {
    test('exists in both languages, and nothing else does', () {
      for (final language in LensLanguage.values) {
        final table = LensStrings.tables[language]!;
        expect(table.keys.toSet(), LensText.values.toSet(),
            reason: language.name);
        for (final entry in table.entries) {
          expect(entry.value.trim(), isNotEmpty,
              reason: '${language.name} ${entry.key.name}');
        }
      }
    });

    test('has the same values to fill in both languages', () {
      for (final key in LensText.values) {
        expect(
          _placeholders(LensStrings.textIn(LensLanguage.french, key)),
          _placeholders(LensStrings.textIn(LensLanguage.english, key)),
          reason: key.name,
        );
      }
    });

    test('has every value filled by the samples', () {
      for (final key in LensText.values) {
        for (final name in _placeholders(
            LensStrings.textIn(LensLanguage.english, key))) {
          expect(_samples, contains(name), reason: key.name);
        }
      }
    });

    test('is French in French', () {
      var different = 0;
      for (final key in LensText.values) {
        if (LensStrings.textIn(LensLanguage.french, key) !=
            LensStrings.textIn(LensLanguage.english, key)) {
          different++;
        }
      }
      // Only the script names that are the same word in both may match.
      expect(different, greaterThan(LensText.values.length - 3));
    });

    test('names seven days and twelve months', () {
      for (final language in LensLanguage.values) {
        LensStrings.use(language);
        expect(LensText.weekdays.text.split(' '), hasLength(7));
        expect(LensText.months.text.split(' '), hasLength(12));
      }
    });
  });

  group('What the lens can draw', () {
    test('every character is in the built-in font', () {
      for (final language in LensLanguage.values) {
        for (final entry in LensStrings.tables[language]!.entries) {
          for (final rune in entry.value.runes) {
            if (rune == 0x0A) continue;
            expect(LensFont.isBuiltIn(rune), isTrue,
                reason: '${language.name} ${entry.key.name}: '
                    '${String.fromCharCode(rune)} (U+'
                    '${rune.toRadixString(16).toUpperCase()})');
          }
        }
      }
    });

    test('GlassesText.prepare leaves the texts as they are', () {
      for (final language in LensLanguage.values) {
        for (final entry in LensStrings.tables[language]!.entries) {
          final filled = LensStrings.fillIn(entry.value, _samples);
          expect(GlassesText.prepare(filled), filled,
              reason: '${language.name} ${entry.key.name}');
        }
      }
    });

    test('no œ and no no-break space in the French', () {
      for (final text in LensStrings.tables[LensLanguage.french]!.values) {
        expect(text, isNot(matches(RegExp('[œŒ   ]'))),
            reason: text);
      }
    });

    test('each text fits its zone, measured as the app measures it', () {
      for (final language in LensLanguage.values) {
        for (final key in LensText.values) {
          final text =
              LensStrings.fillIn(LensStrings.textIn(language, key), _samples);
          final values = _lists.contains(key) ? text.split(' ') : [text];
          for (final value in values) {
            final lines = LensLayout.wrap(value, key.zone.width);
            expect(lines.length, lessThanOrEqualTo(key.zone.lines),
                reason: '${language.name} ${key.name}: $lines');
            for (final line in lines) {
              expect(LensFont.measure(line), lessThanOrEqualTo(key.zone.width),
                  reason: '${language.name} ${key.name}: "$line"');
            }
          }
        }
      }
    });

    test('a line written with its own breaks keeps them', () {
      // The hint note breaks its lines itself, for a box the app does not
      // lay out: no line may need a second one.
      for (final language in LensLanguage.values) {
        final text = LensStrings.textIn(language, LensText.templeHint);
        for (final line in text.split('\n')) {
          expect(LensFont.fits(line, LensZone.note.width), isTrue,
              reason: '${language.name}: "$line"');
        }
      }
    });
  });

  group('The language', () {
    test('is French for any code that starts with fr', () {
      for (final code in ['fr', 'fr_FR', 'fr-CA', 'FR', ' fr ']) {
        expect(LensLanguage.of(code), LensLanguage.french, reason: code);
      }
    });

    test('is English for everything else', () {
      for (final code in ['en', 'en_US', 'de', 'es', '', 'C.UTF-8']) {
        expect(LensLanguage.of(code), LensLanguage.english, reason: code);
      }
    });

    test('is the speech model chosen in Settings → Voice', () async {
      SharedPreferences.setMockInitialValues(
          {'speech_model_id': SpeechModel.french.id});
      expect(await LensStrings.load(), LensLanguage.french);
      expect(LensText.heardYes.text, 'Oui');

      SharedPreferences.setMockInitialValues(
          {'speech_model_id': SpeechModel.english.id});
      expect(await LensStrings.load(), LensLanguage.english);
      expect(LensText.heardYes.text, 'Yes');
    });

    test('is read again from storage, where another isolate set it',
        () async {
      SharedPreferences.setMockInitialValues(
          {'speech_model_id': SpeechModel.english.id});
      expect(await LensStrings.load(), LensLanguage.english);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('speech_model_id', SpeechModel.french.id);
      expect(await LensStrings.load(), LensLanguage.french);
      expect((await VoskModelManager.chosen()).language, 'fr');
    });

    test('without a model chosen, is the phone\'s', () async {
      SharedPreferences.setMockInitialValues({});
      expect((await LensStrings.load()).code,
          (await VoskModelManager.chosen()).language);
    });

    test('a value with nothing to fill it is left as it is', () {
      expect(LensStrings.fillIn('{a} {b}', {'a': 1}), '1 {b}');
    });
  });

  group('In French on the lens', () {
    setUp(() => LensStrings.use(LensLanguage.french));

    test('the yes/no hints', () {
      expect(YesNoPrompt.hintLines(width: LensLayout.textWidth), [
        'Oui : à voix haute · appui D · tête levée',
        'Non : à voix haute · appui G',
      ]);
      expect(
        YesNoPrompt.hintLines(width: LensLayout.textWidth, headShake: true),
        [
          'Oui : à voix haute · appui D · tête levée',
          'Non : à voix haute · appui G · tête secouée',
        ],
      );
      for (final width in [180, 220, 260, 300]) {
        final hints = YesNoPrompt.hintLines(width: width);
        expect(hints.first, startsWith('Oui : voix/'), reason: '$width');
        expect(hints.last, startsWith('Non : voix/'), reason: '$width');
      }
      expect(YesNoPrompt.hintLines(width: 300),
          ['Oui : voix/appui D/tête levée', 'Non : voix/appui G']);
      expect(YesNoPrompt.hintLine(width: LensLayout.textWidth),
          'Dites oui/non · D oui · G non · tête levée');
    });

    test('a question keeps its hints on one page', () {
      for (final width in [LensLayout.textWidth - 64, LensLayout.textWidth]) {
        final page = YesNoPrompt.layout(
          'On éteint toutes les lumières du salon et de la cuisine avant '
          'de partir ce soir, comme hier et avant-hier ?',
          width: width,
          headShake: true,
        ).split('\n');
        expect(page.length, lessThanOrEqualTo(LensLayout.linesPerScreen));
        expect(page.last, contains(RegExp('oui|Non :')));
        for (final line in page) {
          expect(LensFont.fits(line, width), isTrue, reason: line);
        }
      }
    });

    test('what was heard', () {
      const yes = YesNoResult(YesNoAnswer.yes, YesNoSource.voice);
      expect(WearerQuestions.progressText('On éteint ?', yes),
          'On éteint ?\nOui…');
      expect(WearerQuestions.progressText('On éteint ?', null),
          'On éteint ?\nPas de réponse…');
      expect(YesNoRefusal.silentMode.lensText, startsWith('Les lunettes'));
      // The assistant is still told in English.
      expect(YesNoRefusal.silentMode.explanation, startsWith('The glasses'));
    });

    test('the music card', () {
      expect(NowPlayingCard.statusLine(MediaPlayback.paused, 'Spotify'),
          'En pause sur Spotify');
      expect(NowPlayingCard.statusLine(MediaPlayback.playing, null),
          'Lecture');
    });

    test('dates, the weather and the notification history', () {
      final friday = DateTime(2026, 12, 11, 9, 30);
      expect(LensStrings.weekday(friday), 'ven.');
      expect(LensStrings.month(friday), 'déc.');
      expect(
        VoiceCommandRunner.formatForecast([
          DailyForecast(date: friday, weatherCode: 3, high: 9.4, low: 2.6),
        ]),
        'ven. 3/9°',
      );
      expect(
        WeatherData(
          temperature: 4,
          weatherCode: 3,
          isDay: true,
          latitude: 48.3,
          longitude: 4.1,
          timestamp: friday,
        ).description,
        'Couvert',
      );
      final notification = RecalledNotification(
        app: 'Signal',
        title: 'Marie',
        body: 'On y va ?',
        at: friday,
      );
      expect(
        notification.forGlasses(
            now: friday.add(const Duration(minutes: 5))),
        startsWith('Signal · il y a 5 min'),
      );
    });

    test('a script the lens cannot draw', () {
      expect(GlassesText.prepare('مرحبا بالعالم'),
          'Les lunettes ne savent pas afficher cette écriture (arabe)');
    });

    test('Claude and Home Assistant failures', () {
      expect(LensText.claudeModelForbidden.fill({'model': 'claude-x'}),
          'Cette clé API n\'a pas accès à claude-x');
      expect(LensText.houseStatus.fill({'status': 500}),
          'Home Assistant a répondu 500.');
    });
  });
}
