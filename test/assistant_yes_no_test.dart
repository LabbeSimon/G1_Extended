import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/services/assistant_questions.dart';
import 'package:g1_extended/services/assistant_service.dart';
import 'package:g1_extended/services/yes_no_service.dart';
import 'package:g1_extended/utils/lens_layout.dart';

/// Claude's side of a conversation, one response per request.
Map<String, dynamic> _asks(String question, {String id = 'toolu_1'}) => {
      'stop_reason': 'tool_use',
      'content': [
        {
          'type': 'tool_use',
          'id': id,
          'name': WearerQuestions.toolName,
          'input': {'question': question},
        },
      ],
    };

Map<String, dynamic> _says(String text) => {
      'stop_reason': 'end_turn',
      'content': [
        {'type': 'text', 'text': text},
      ],
    };

void main() {
  final assistant = AssistantService.singleton;
  final defaultAsker = assistant.askWearer;

  setUp(() {
    SharedPreferences.setMockInitialValues(
        {'speech_model_id': 'vosk-model-small-fr-0.22'});
    FlutterSecureStorage.setMockInitialValues(
        {'assistant_api_key': 'sk-ant-test'});
    assistant.forgetThread();
  });

  tearDown(() {
    assistant.askWearer = defaultAsker;
    LensStrings.use(LensLanguage.english);
  });

  /// Runs [body] against a fake Claude that answers with [replies] in turn
  /// (the last one again once they run out) and records every request.
  Future<List<Map<String, dynamic>>> talk(
    List<Map<String, dynamic>> replies,
    Future<void> Function() body,
  ) async {
    final requests = <Map<String, dynamic>>[];
    await http.runWithClient(body, () => MockClient((request) async {
          requests.add(jsonDecode(request.body) as Map<String, dynamic>);
          final reply = replies[(requests.length - 1).clamp(0, replies.length - 1)];
          return http.Response(jsonEncode(reply), 200,
              headers: {'content-type': 'application/json; charset=utf-8'});
        }));
    return requests;
  }

  group('The request', () {
    test('offers the yes/no tool, one call at a time', () {
      final body = AssistantService.claudeRequest(
        model: 'claude-haiku-4-5',
        system: 'S',
        messages: const [],
        mayAsk: true,
      );
      final tools = body['tools'] as List;
      expect(tools.single['name'], 'ask_yes_no');
      expect((tools.single['input_schema'] as Map)['required'], ['question']);
      expect(body['tool_choice'],
          {'type': 'auto', 'disable_parallel_tool_use': true});
    });

    test('out of questions, the tool stays declared but may not be used', () {
      final body = AssistantService.claudeRequest(
        model: 'claude-haiku-4-5',
        system: 'S',
        messages: const [],
        mayAsk: false,
      );
      expect(body['tools'], isNotEmpty);
      expect(body['tool_choice'], {'type': 'none'});
    });

    test('the system prompt says how to ask, in the wearer\'s language',
        () async {
      final system = await assistant.claudeSystemPrompt();
      expect(system, contains('call ask_yes_no'));
      expect(system, contains('under 94 characters, in French'));
      expect(system, contains('never "A or B?"'));
      expect(system, contains('"no answer"'));
      expect(system, contains('The wearer speaks French'));
      expect(system, contains('5 lines of about 47 characters'));
    });
  });

  group('A question to the wearer and back', () {
    for (final (result, expected, heard) in [
      // What the lens says is in French: French is the speech model chosen.
      (const YesNoResult(YesNoAnswer.yes, YesNoSource.voice), 'yes', 'Oui'),
      (const YesNoResult(YesNoAnswer.no, YesNoSource.head), 'no', 'Non'),
      (null, 'no answer', 'Pas de réponse'),
    ]) {
      test('answered "$expected"', () async {
        final asked = <String>[];
        final progress = <String>[];
        assistant.askWearer = (question, {head = true}) async {
          asked.add(question);
          return result;
        };

        late AssistantResult outcome;
        final requests = await talk(
          [_asks('Éteindre la lumière du salon ?'), _says('C\'est fait.')],
          () async => outcome = await assistant.ask('Éteins le salon',
              onProgress: progress.add),
        );

        expect(asked, ['Éteindre la lumière du salon ?']);
        expect(progress, ['Éteindre la lumière du salon ?\n$heard…']);
        expect((outcome as AssistantAnswer).text, 'C\'est fait.');

        expect(requests, hasLength(2));
        final messages = requests[1]['messages'] as List;
        expect(messages.map((m) => m['role']), ['user', 'assistant', 'user']);
        expect((messages[1]['content'] as List).single['type'], 'tool_use');
        expect(messages[2]['content'], [
          {
            'type': 'tool_result',
            'tool_use_id': 'toolu_1',
            'content': expected,
          },
        ]);
      });
    }

    test('the whole exchange goes along with the next question', () async {
      assistant.askWearer = (_, {head = true}) async =>
          const YesNoResult(YesNoAnswer.yes, YesNoSource.temple);
      final requests = await talk(
        [_asks('Paris, en France ?'), _says('Il y fait 12 °C.'),
          _says('Demain, 14 °C.')],
        () async {
          await assistant.ask('Quel temps à Paris ?');
          await assistant.ask('Et demain ?');
        },
      );
      final last = requests.last['messages'] as List;
      expect(last.map((m) => m['role']),
          ['user', 'assistant', 'user', 'assistant', 'user']);
      expect(last[3]['content'], 'Il y fait 12 °C.');
      expect(last[4]['content'], 'Et demain ?');
    });

    test('only the exchanges of the last five minutes go along', () async {
      var clock = DateTime(2026, 12, 9, 12);
      assistant.now = () => clock;
      addTearDown(() => assistant.now = DateTime.now);

      final requests = await talk([_says('Réponse.')], () async {
        for (final minute in [0, 4, 8, 12]) {
          clock = DateTime(2026, 12, 9, 12, minute);
          await assistant.ask('Question $minute');
        }
      });
      final last = (requests.last['messages'] as List)
          .where((m) => m['role'] == 'user')
          .map((m) => m['content'])
          .toList();
      // Asked at 12 min: the one from 8 is four minutes old, the ones from
      // 0 and 4 are not sent, though the thread never went quiet.
      expect(last, ['Question 8', 'Question 12']);
    });

    test('a request the wearer moved on from asks them nothing', () async {
      var asked = 0;
      assistant.askWearer = (_, {head = true}) async {
        asked++;
        return const YesNoResult(YesNoAnswer.yes, YesNoSource.temple);
      };
      late AssistantResult outcome;
      final requests = await talk([_asks('On éteint ?')], () async {
        outcome = await assistant.ask('Éteins', isCurrent: () => false);
      });
      expect(asked, 0);
      expect(requests, hasLength(1));
      expect((outcome as AssistantFailure).reason,
          YesNoRefusal.superseded.lensText);
    });

    test('stops asking after three questions and makes it answer', () async {
      var asked = 0;
      assistant.askWearer = (_, {head = true}) async {
        asked++;
        return const YesNoResult(YesNoAnswer.no, YesNoSource.voice);
      };
      final requests = await talk(
        [_asks('A ?', id: 'a'), _asks('B ?', id: 'b'), _asks('C ?', id: 'c'),
          _says('Tant pis.')],
        () async {
          final outcome = await assistant.ask('Choisis pour moi');
          expect((outcome as AssistantAnswer).text, 'Tant pis.');
        },
      );
      expect(asked, WearerQuestions.maxPerRequest);
      expect(requests.last['tool_choice'], {'type': 'none'});
    });

    test('a model that will not stop asking fails cleanly, thread untouched',
        () async {
      assistant.askWearer = (_, {head = true}) async => null;
      late AssistantResult outcome;
      await talk([_asks('Encore ?')],
          () async => outcome = await assistant.ask('Boucle'));
      expect(outcome, isA<AssistantFailure>());

      // Nothing of the failed exchange is sent with the next question.
      final requests = await talk([_says('Oui.')],
          () async => assistant.ask('Autre chose'));
      expect((requests.single['messages'] as List), hasLength(1));
    });

    test('a failing yes/no channel reads as no answer', () async {
      assistant.askWearer = (_, {head = true}) async => throw StateError('glasses gone');
      final requests = await talk(
          [_asks('On y va ?'), _says('Rien n\'a été fait.')],
          () async => assistant.ask('Lance le minuteur'));
      final result = ((requests[1]['messages'] as List)[2]['content'] as List)
          .single as Map;
      expect(result['content'], 'no answer');
    });

    test('a call to an unknown tool gets an error result, not silence',
        () async {
      final requests = await talk([
        {
          'stop_reason': 'tool_use',
          'content': [
            {'type': 'tool_use', 'id': 'x', 'name': 'web_search', 'input': {}},
          ],
        },
        _says('Je ne peux pas chercher.'),
      ], () async => assistant.ask('Cherche'));
      final result = ((requests[1]['messages'] as List)[2]['content'] as List)
          .single as Map;
      expect(result['is_error'], isTrue);
      expect(result['tool_use_id'], 'x');
    });

    test('a question too long for the lens is never cut, nor asked',
        () async {
      final asked = <String>[];
      assistant.askWearer = (question, {head = true}) async {
        asked.add(question);
        return const YesNoResult(YesNoAnswer.yes, YesNoSource.temple);
      };
      final requests = await talk([
        _asks('Voulez-vous vraiment ${'très ' * 60}longtemps ?'),
        _says('D\'accord.')
      ], () async => assistant.ask('?'));
      expect(asked, isEmpty);
      final result = ((requests[1]['messages'] as List)[2]['content'] as List)
          .single as Map;
      expect(result['is_error'], isTrue);
      expect(result['content'], YesNoRefusal.tooLong.explanation);
    });

    test('a question that fits is shown whole', () async {
      final asked = <String>[];
      assistant.askWearer = (question, {head = true}) async {
        asked.add(question);
        return null;
      };
      // Four lines of 472 pixels, the most a question may take.
      final question = '${'word ' * 29}ok?';
      await talk([_asks(question), _says('D\'accord.')],
          () async => assistant.ask('?'));
      expect(asked.single, question);
      expect(LensLayout.wrap(asked.single, LensLayout.textWidth).length,
          lessThanOrEqualTo(WearerQuestions.questionLines));
    });

    test('a question the glasses refuse to show is an error for Claude',
        () async {
      assistant.askWearer =
          (_, {head = true}) async => throw const YesNoNotAsked(YesNoRefusal.tooLong);
      final requests = await talk(
          [_asks('On y va ?'), _says('Rien n\'a été fait.')],
          () async => assistant.ask('Lance le minuteur'));
      final result = ((requests[1]['messages'] as List)[2]['content'] as List)
          .single as Map;
      expect(result['is_error'], isTrue);
    });
  });

  group('The tool\'s pieces', () {
    test('the result says yes, no or no answer', () {
      expect(
          WearerQuestions.resultText(
              const YesNoResult(YesNoAnswer.yes, YesNoSource.voice)),
          'yes');
      expect(
          WearerQuestions.resultText(
              const YesNoResult(YesNoAnswer.no, YesNoSource.temple)),
          'no');
      expect(WearerQuestions.resultText(null), 'no answer');
    });

    test('a call without a question carries none', () {
      expect(WearerQuestions.questionFrom({'question': '  '}), isNull);
      expect(WearerQuestions.questionFrom(null), isNull);
      expect(WearerQuestions.questionFrom({'question': ' Oui ? '}), 'Oui ?');
    });

    test('tool calls are found among other blocks', () {
      final calls = AssistantService.toolCallsIn({
        'content': [
          {'type': 'text', 'text': 'Je vérifie.'},
          {'type': 'tool_use', 'id': 't', 'name': 'ask_yes_no', 'input': {}},
        ],
      });
      expect(calls.single['id'], 't');
    });
  });
}
