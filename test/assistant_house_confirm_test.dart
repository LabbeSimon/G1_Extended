import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/services/assistant_questions.dart';
import 'package:g1_extended/services/assistant_service.dart';
import 'package:g1_extended/services/home_assistant_service.dart';
import 'package:g1_extended/services/yes_no_service.dart';
import 'package:g1_extended/utils/lens_layout.dart';

String _house(String speech, {bool? waiting}) => jsonEncode({
      'conversation_id': 'thread-1',
      if (waiting != null) 'continue_conversation': waiting,
      'response': {
        'speech': {
          'plain': {'speech': speech}
        }
      },
    });

void main() {
  final assistant = AssistantService.singleton;
  final defaultAsker = assistant.askWearer;

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'assistant_provider': 'ha',
      'assistant_ha_agent': 'conversation.claude',
      'home_assistant_enabled': true,
      'home_assistant_base_url': 'http://ha.local:8123',
      'speech_model_id': 'vosk-model-small-fr-0.22',
    });
    FlutterSecureStorage.setMockInitialValues(
        {'home_assistant_token': 'a-long-lived-token'});
    assistant.forgetThread();
  });

  tearDown(() {
    assistant.askWearer = defaultAsker;
    HomeAssistantService.clientFactory = null;
    LensStrings.use(LensLanguage.english);
  });

  /// A house that answers with [replies] in turn and records what it got.
  List<Map<String, dynamic>> house(List<String> replies) {
    final bodies = <Map<String, dynamic>>[];
    HomeAssistantService.clientFactory = () => MockClient((request) async {
          bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
          final reply = replies[(bodies.length - 1).clamp(0, replies.length - 1)];
          return http.Response(reply, 200,
              headers: {'content-type': 'application/json; charset=utf-8'});
        });
    return bodies;
  }

  group('Home Assistant asks for a confirmation', () {
    for (final (answer, word) in [
      (YesNoAnswer.yes, 'oui'),
      (YesNoAnswer.no, 'non'),
    ]) {
      test('the wearer\'s ${answer.name} goes back as "$word"', () async {
        final asked = <String>[];
        final progress = <String>[];
        assistant.askWearer = (question, {head = true}) async {
          asked.add(question);
          return YesNoResult(answer, YesNoSource.head);
        };
        final bodies = house([
          _house('Voulez-vous éteindre toutes les lumières ?', waiting: true),
          _house('Très bien.', waiting: false),
        ]);

        final outcome = await assistant.ask('Éteins tout',
            onProgress: progress.add);

        expect(asked, ['Voulez-vous éteindre toutes les lumières ?']);
        // In French on the lens: French is the speech model chosen.
        expect(progress.single, endsWith(answer == YesNoAnswer.yes
            ? '\nOui…'
            : '\nNon…'));
        expect(bodies, hasLength(2));
        expect(bodies[1]['text'], word);
        expect(bodies[1]['conversation_id'], 'thread-1');
        expect(bodies[1]['agent_id'], 'conversation.claude');
        expect((outcome as AssistantAnswer).text, 'Très bien.');
      });
    }

    test('no answer: nothing is sent, the thread stays open', () async {
      assistant.askWearer = (_, {head = true}) async => null;
      final bodies = house([
        _house('Faut-il aussi fermer les volets ?', waiting: true),
      ]);

      final outcome = await assistant.ask('Bonne nuit');
      expect(bodies, hasLength(1));
      expect((outcome as AssistantAnswer).text,
          'Pas de réponse, rien n\'est confirmé.');

      // Answering by voice afterwards still lands in the same thread.
      await assistant.ask('oui');
      expect(bodies[1]['conversation_id'], 'thread-1');
    });

    test('an open question is shown, not put to the yes/no service',
        () async {
      var asked = 0;
      assistant.askWearer = (_, {head = true}) async {
        asked++;
        return null;
      };
      house([_house('Quelle pièce ?', waiting: true)]);
      final outcome = await assistant.ask('Allume la lumière');
      expect(asked, 0);
      expect((outcome as AssistantAnswer).text, 'Quelle pièce ?');
    });

    test('an agent that expects no reply is not questioned', () async {
      var asked = 0;
      assistant.askWearer = (_, {head = true}) async {
        asked++;
        return null;
      };
      house([_house('Vous saviez que le salon est allumé ?', waiting: false)]);
      await assistant.ask('Quoi de neuf ?');
      expect(asked, 0);
    });

    test('a long answer keeps its question whole, the lead-in is cut',
        () async {
      const question = 'Voulez-vous toutes les éteindre ?';
      final asked = <String>[];
      assistant.askWearer = (shown, {head = true}) async {
        asked.add(shown);
        return const YesNoResult(YesNoAnswer.yes, YesNoSource.temple);
      };
      final bodies = house([
        _house(
            'J\'ai trouvé 5 lumières allumées : salon, cuisine, chambre, '
            'bureau, entrée, garage, cellier, buanderie, véranda, grenier, '
            'salle de bain, dressing, couloir, bibliothèque, atelier, '
            'abri de jardin et terrasse. $question',
            waiting: true),
        _house('C\'est fait.', waiting: false),
      ]);

      await assistant.ask('Éteins tout');

      final shown = asked.single;
      expect(shown, endsWith(question));
      expect(shown, startsWith('J\'ai trouvé'));
      expect(LensLayout.wrap(shown, LensLayout.textWidth).length,
          lessThanOrEqualTo(WearerQuestions.questionLines));
      expect(bodies[1]['text'], 'oui');
    });

    test('a question that does not fit alone is never asked nor confirmed',
        () async {
      var asked = 0;
      assistant.askWearer = (_, {head = true}) async {
        asked++;
        return const YesNoResult(YesNoAnswer.yes, YesNoSource.temple);
      };
      final bodies = house([
        _house(
            'Voulez-vous éteindre ${'la lampe du salon et ' * 12}le reste ?',
            waiting: true),
      ]);

      final outcome = await assistant.ask('Éteins tout');
      expect(asked, 0);
      expect(bodies, hasLength(1));
      expect((outcome as AssistantAnswer).text,
          YesNoRefusal.tooLong.lensText);

      // A "oui" dictated afterwards opens a new thread: it cannot confirm
      // the question nobody read.
      await assistant.ask('oui');
      expect(bodies[1]['conversation_id'], isNull);
    });

    test('a confirmation for the house is not taken from the head',
        () async {
      final heads = <bool>[];
      assistant.askWearer = (_, {head = true}) async {
        heads.add(head);
        return null;
      };
      house([_house('Je ferme le garage ?', waiting: true)]);
      await assistant.ask('Ferme tout');
      expect(heads, [false]);
    });

    test('a request the wearer moved on from confirms nothing', () async {
      var asked = 0;
      assistant.askWearer = (_, {head = true}) async {
        asked++;
        return const YesNoResult(YesNoAnswer.yes, YesNoSource.temple);
      };
      final bodies =
          house([_house('Je ferme le garage ?', waiting: true)]);
      final outcome =
          await assistant.ask('Ferme tout', isCurrent: () => false);
      expect(asked, 0);
      expect(bodies, hasLength(1));
      expect((outcome as AssistantAnswer).text,
          YesNoRefusal.superseded.lensText);
    });

    test('an older Home Assistant is judged on the wording', () {
      expect(
          AssistantService.wantsYesNo(
              const HaOk('Je ferme le garage ?')),
          isTrue);
      expect(AssistantService.wantsYesNo(const HaOk('C\'est fait.')), isFalse);
    });

    test('an agent that keeps asking is answered three times at most',
        () async {
      var asked = 0;
      assistant.askWearer = (_, {head = true}) async {
        asked++;
        return const YesNoResult(YesNoAnswer.yes, YesNoSource.voice);
      };
      house([_house('Vous confirmez ?', waiting: true)]);
      final outcome = await assistant.ask('Lance tout');
      expect(asked, WearerQuestions.maxPerRequest);
      expect((outcome as AssistantAnswer).text, 'Vous confirmez ?');
    });
  });

  group('Reading the response', () {
    test('continue_conversation is read when present', () {
      expect(
          HomeAssistantService.continueConversationFrom(
              _house('?', waiting: true)),
          isTrue);
      expect(HomeAssistantService.continueConversationFrom(_house('.')),
          isNull);
      expect(HomeAssistantService.continueConversationFrom('not json'),
          isNull);
    });
  });

  group('Telling a closed question from an open one', () {
    const closed = [
      'Voulez-vous éteindre toutes les lumières ?',
      'D\'accord. Je ferme aussi les volets ?',
      'Est-ce que je lance la musique ?',
      'Pour la cuisine, j\'allume le plafonnier ?',
      'Shall I turn off all the lights?',
      'Do you want the heating at 20 degrees?',
    ];
    const open = [
      'Quelle pièce ?',
      'À quelle heure ?',
      'Qu\'est-ce que je dois faire ?',
      'D\'accord, combien de minutes ?',
      'Le salon ou la cuisine ?',
      'Which room?',
      'Turn it on or off?',
      'C\'est fait.',
      'Lights are off. Anything else.',
    ];

    for (final text in closed) {
      test('"$text" is closed', () {
        expect(WearerQuestions.looksClosed(text), isTrue);
      });
    }
    for (final text in open) {
      test('"$text" is not', () {
        expect(WearerQuestions.looksClosed(text), isFalse);
      });
    }

    test('the reply word follows the dictation language', () {
      expect(WearerQuestions.replyWord(YesNoAnswer.yes, 'fr'), 'oui');
      expect(WearerQuestions.replyWord(YesNoAnswer.no, 'fr'), 'non');
      expect(WearerQuestions.replyWord(YesNoAnswer.yes, 'en'), 'yes');
      expect(WearerQuestions.replyWord(YesNoAnswer.no, 'de'), 'no');
    });
  });
}
