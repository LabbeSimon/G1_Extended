import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/services/aicore.dart';
import 'package:g1_extended/services/assistant_questions.dart';
import 'package:g1_extended/services/assistant_service.dart';
import 'package:g1_extended/services/yes_no_service.dart';

/// The aicore plugin, played by a fake method channel: a status, then one
/// reply per generation (the last one again once they run out), or an error
/// thrown in its place.
class _FakeAiCore {
  String status = 'available';
  List<Object> replies = const ['OK.'];
  final List<Map<Object?, Object?>> generations = [];
  final List<String> cancelled = [];

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AiCore.channel, (call) async {
      switch (call.method) {
        case 'status':
          return status;
        case 'generate':
          generations.add(call.arguments as Map<Object?, Object?>);
          final reply =
              replies[(generations.length - 1).clamp(0, replies.length - 1)];
          if (reply is PlatformException) throw reply;
          return {'text': reply, 'finishReason': 0};
        case 'cancel':
          cancelled.add((call.arguments as Map)['id'] as String);
          return null;
      }
      return null;
    });
  }

  /// The conversation sent with generation [index], as (role, text).
  List<(String, String)> messages(int index) => [
        for (final m in generations[index]['messages'] as List)
          ((m as Map)['role'] as String, m['text'] as String),
      ];
}

PlatformException _genAi(int code) => PlatformException(
    code: 'genai', message: 'AICore said no', details: {'errorCode': code});

Map<String, dynamic> _claudeSays(String text) => {
      'stop_reason': 'end_turn',
      'content': [
        {'type': 'text', 'text': text},
      ],
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final assistant = AssistantService.singleton;
  final defaultAsker = assistant.askWearer;
  late _FakeAiCore aiCore;

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'speech_model_id': 'vosk-model-small-fr-0.22',
      'assistant_provider': 'aicore',
    });
    FlutterSecureStorage.setMockInitialValues({});
    assistant.forgetThread();
    aiCore = _FakeAiCore()..install();
  });

  tearDown(() {
    assistant.askWearer = defaultAsker;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AiCore.channel, null);
  });

  /// Runs [body] with Claude answering [replies] in turn, and returns its
  /// requests.
  Future<List<Map<String, dynamic>>> withClaude(
    List<Map<String, dynamic>> replies,
    Future<void> Function() body,
  ) async {
    final requests = <Map<String, dynamic>>[];
    await http.runWithClient(body, () => MockClient((request) async {
          requests.add(jsonDecode(request.body) as Map<String, dynamic>);
          final reply =
              replies[(requests.length - 1).clamp(0, replies.length - 1)];
          return http.Response(jsonEncode(reply), 200,
              headers: {'content-type': 'application/json; charset=utf-8'});
        }));
    return requests;
  }

  group('Reading what the on-device model wrote', () {
    OnDeviceReply parse(String raw) => OnDeviceReply.parse(raw);

    test('an ASK line is a question for the wearer', () {
      expect((parse('ASK: Paris, en France ?') as OnDeviceQuestion).question,
          'Paris, en France ?');
    });

    test('markdown, quotes and a lead-in around it are dropped', () {
      expect(
          (parse('Je vérifie.\n**ASK:** « Celui du salon ? »')
                  as OnDeviceQuestion)
              .question,
          'Celui du salon ?');
    });

    test('a missing question mark is added', () {
      expect((parse('ASK: Do you mean Paris') as OnDeviceQuestion).question,
          'Do you mean Paris?');
    });

    test('anything else is the answer, without a copied label', () {
      expect((parse('Il fait 12 °C.') as OnDeviceAnswer).text,
          'Il fait 12 °C.');
      expect((parse('Answer: Il fait 12 °C.') as OnDeviceAnswer).text,
          'Il fait 12 °C.');
      expect((parse('**Réponse :** Oui.') as OnDeviceAnswer).text, 'Oui.');
    });

    test('an empty ASK is dropped and the rest read as the answer', () {
      expect((parse('ASK:\nIl fait beau.') as OnDeviceAnswer).text,
          'Il fait beau.');
    });

    test('"ask" in a sentence is not a question for the wearer', () {
      expect(parse('You can ask: the shop opens at 9.'), isA<OnDeviceAnswer>());
    });
  });

  group('The system instruction', () {
    test('short, with the lens, the language and how to ask', () {
      final system = AssistantService.onDeviceSystemPrompt(
        base: AssistantService.defaultPrompt,
        language: 'fr',
      );
      expect(system, contains('Answer in French, in under 160 characters'));
      expect(system, contains('ASK: <one short question in French, under 94 '
          'characters>'));
      expect(system, contains('Never "A or B?"'));
      expect(system, startsWith(AssistantService.defaultPrompt));
      // Google advises under 150 words for a system instruction.
      expect(system.split(RegExp(r'\s+')).length, lessThan(150));
    });

    test('a narrow lens lowers the limit below 160', () {
      final system = AssistantService.onDeviceSystemPrompt(
          base: '', language: 'en', width: 300, lines: 2);
      expect(system, isNot(contains('160 characters')));
      expect(system, contains('Answer in English'));
    });

    test('out of questions, it is told to answer', () {
      final system = AssistantService.onDeviceSystemPrompt(
          base: '', language: 'fr', mayAsk: false);
      expect(system, isNot(contains('ASK:')));
      expect(system, contains('answer now'));
    });
  });

  group('AICore failures', () {
    test('error codes become something the wearer can act on', () {
      expect(AiCore.problemFor(30), AiCoreProblem.background);
      expect(AiCore.problemFor(9), AiCoreProblem.busy);
      expect(AiCore.problemFor(27), AiCoreProblem.quota);
      expect(AiCore.problemFor(12), AiCoreProblem.tooLong);
      expect(AiCore.problemFor(15), AiCoreProblem.refused);
      expect(AiCore.problemFor(604), AiCoreProblem.needsUpdate);
      expect(AiCore.problemFor(-101), AiCoreProblem.needsUpdate);
      expect(AiCore.problemFor(8), AiCoreProblem.unavailable);
      expect(AiCore.problemFor(12345), AiCoreProblem.failed);
    });

    test('a plugin error carries its code', () {
      final e = AiCore.exceptionFor(_genAi(30));
      expect(e.problem, AiCoreProblem.background);
      expect(e.errorCode, 30);
      expect(AiCore.exceptionFor(PlatformException(code: 'cancelled')).problem,
          AiCoreProblem.cancelled);
      expect(AiCore.exceptionFor(PlatformException(code: 'failed')).problem,
          AiCoreProblem.failed);
    });

    test('no plugin at all reads as unavailable', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(AiCore.channel, null);
      expect(await AiCore.instance.status(), AiCoreStatus.unavailable);
    });
  });

  group('The plugin channel', () {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    Future<void> fromPlatform(String method, Object args) =>
        messenger.handlePlatformMessage(
          AiCore.channel.name,
          AiCore.channel.codec.encodeMethodCall(MethodCall(method, args)),
          (_) {},
        );

    test('a generation streams its chunks, then answers whole', () async {
      messenger.setMockMethodCallHandler(AiCore.channel, (call) async {
        final args = call.arguments as Map;
        expect(args['stream'], isTrue);
        expect(args['messages'], [
          {'role': 'user', 'text': 'Bonjour'},
        ]);
        await fromPlatform('chunk', {'id': args['id'], 'text': 'Bon'});
        await fromPlatform('chunk', {'id': args['id'], 'text': 'jour.'});
        return {'text': 'Bonjour.'};
      });
      final chunks = <String>[];
      final text = await AiCore.instance.generate(
        system: 'S',
        messages: const [(fromModel: false, text: 'Bonjour')],
        onChunk: chunks.add,
      );
      expect(chunks, ['Bon', 'jour.']);
      expect(text, 'Bonjour.');
    });

    test('a download reports its progress', () async {
      messenger.setMockMethodCallHandler(AiCore.channel, (call) async {
        expect(call.method, 'download');
        await fromPlatform('downloadProgress', {'downloaded': 0, 'total': 100});
        await fromPlatform(
            'downloadProgress', {'downloaded': 100, 'total': 100});
        return true;
      });
      final seen = <(int, int)>[];
      await AiCore.instance.download(onProgress: (d, t) => seen.add((d, t)));
      expect(seen, [(0, 100), (100, 100)]);
    });

    test('a generation past its time is cancelled', () async {
      messenger.setMockMethodCallHandler(AiCore.channel, (call) async {
        if (call.method == 'cancel') {
          aiCore.cancelled.add((call.arguments as Map)['id'] as String);
          return null;
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
        return {'text': 'Trop tard.'};
      });
      await expectLater(
        AiCore.instance.generate(
          system: 'S',
          messages: const [(fromModel: false, text: 'Q')],
          timeout: const Duration(milliseconds: 10),
        ),
        throwsA(isA<AiCoreException>()
            .having((e) => e.problem, 'problem', AiCoreProblem.timeout)),
      );
      await pumpEventQueue();
      expect(aiCore.cancelled, hasLength(1));
    });
  });

  group('Choosing the on-device model', () {
    test('it is stored and read back', () async {
      expect(await assistant.provider(), AssistantProvider.onDevice);
      await assistant.setProvider(AssistantProvider.claude);
      expect(await assistant.provider(), AssistantProvider.claude);
      await assistant.setProvider(AssistantProvider.onDevice);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('assistant_provider'), 'aicore');
    });

    test('needs no key, only a phone AICore supports', () async {
      expect(await assistant.hasCredentials(), isTrue);
      aiCore.status = 'downloadable';
      expect(await assistant.hasCredentials(), isTrue,
          reason: 'the lens then says to download the model');
      aiCore.status = 'unavailable';
      expect(await assistant.hasCredentials(), isFalse);
    });

    test('on a phone without it, Claude allowed to stand in is enough',
        () async {
      aiCore.status = 'unavailable';
      FlutterSecureStorage.setMockInitialValues(
          {'assistant_api_key': 'sk-ant-test'});
      expect(await assistant.hasCredentials(), isFalse,
          reason: 'the fallback is off by default');
      await assistant.setClaudeFallback(true);
      expect(await assistant.hasCredentials(), isTrue);
    });

    test('a question goes to the on-device model, never to Claude', () async {
      FlutterSecureStorage.setMockInitialValues(
          {'assistant_api_key': 'sk-ant-test'});
      await assistant.setClaudeFallback(true);
      aiCore.replies = ['Lima.'];
      late AssistantResult outcome;
      final requests = await withClaude([_claudeSays('Claude.')], () async {
        outcome = await assistant.ask('Capitale du Pérou ?');
      });
      expect((outcome as AssistantAnswer).text, 'Lima.');
      expect(requests, isEmpty);

      final sent = aiCore.generations.single;
      expect(sent['system'], contains('Answer in French'));
      expect(sent['maxOutputTokens'], AssistantService.onDeviceMaxTokens);
      expect(aiCore.messages(0), [('user', 'Capitale du Pérou ?')]);
    });

    test('a follow-up carries the earlier exchange', () async {
      aiCore.replies = ['Lima.', 'Environ 10 millions.'];
      await assistant.ask('Capitale du Pérou ?');
      await assistant.ask('Et sa population ?');
      expect(aiCore.messages(1), [
        ('user', 'Capitale du Pérou ?'),
        ('model', 'Lima.'),
        ('user', 'Et sa population ?'),
      ]);
    });
  });

  group('Questions to the wearer', () {
    test('one question, the answer sent back, then the reply', () async {
      final asked = <String>[];
      final progress = <String>[];
      assistant.askWearer = (question, {head = true}) async {
        asked.add(question);
        return const YesNoResult(YesNoAnswer.yes, YesNoSource.voice);
      };
      aiCore.replies = ['ASK: Paris, en France ?', 'Il y fait 12 °C.'];

      final outcome = await assistant.ask('Quel temps à Paris ?',
          onProgress: progress.add);

      expect(asked, ['Paris, en France ?']);
      expect(progress, ['Paris, en France ?\nOui…']);
      expect((outcome as AssistantAnswer).text, 'Il y fait 12 °C.');
      expect(aiCore.messages(1), [
        ('user', 'Quel temps à Paris ?'),
        ('model', 'ASK: Paris, en France ?'),
        ('user', 'The wearer answered: yes'),
      ]);
    });

    test('no answer: nothing is done, and the model is not asked again',
        () async {
      assistant.askWearer = (_, {head = true}) async => null;
      aiCore.replies = ['ASK: J\'éteins le salon ?', 'C\'est fait.'];
      final outcome = await assistant.ask('Éteins le salon');
      expect((outcome as AssistantAnswer).text,
          'No answer, nothing was confirmed.');
      expect(aiCore.generations, hasLength(1));
    });

    test('a failing yes/no channel reads as no answer', () async {
      assistant.askWearer =
          (_, {head = true}) async => throw StateError('glasses gone');
      aiCore.replies = ['ASK: On y va ?', 'Parti.'];
      final outcome = await assistant.ask('Lance le minuteur');
      expect((outcome as AssistantAnswer).text,
          'No answer, nothing was confirmed.');
    });

    test('at most three, one at a time, then it must answer', () async {
      var asked = 0;
      assistant.askWearer = (_, {head = true}) async {
        asked++;
        return const YesNoResult(YesNoAnswer.no, YesNoSource.voice);
      };
      aiCore.replies = ['ASK: A ?', 'ASK: B ?', 'ASK: C ?', 'Tant pis.'];
      final outcome = await assistant.ask('Choisis pour moi');
      expect((outcome as AssistantAnswer).text, 'Tant pis.');
      expect(asked, WearerQuestions.maxPerRequest);
      expect(aiCore.generations, hasLength(4));
      expect(aiCore.generations.last['system'], contains('answer now'));
      expect(aiCore.generations.first['system'], contains('ASK:'));
    });

    test('a model that will not stop asking fails, and Claude does not '
        'start over', () async {
      FlutterSecureStorage.setMockInitialValues(
          {'assistant_api_key': 'sk-ant-test'});
      await assistant.setClaudeFallback(true);
      assistant.askWearer = (_, {head = true}) async =>
          const YesNoResult(YesNoAnswer.no, YesNoSource.voice);
      aiCore.replies = ['ASK: Encore ?'];
      late AssistantResult outcome;
      final requests = await withClaude([_claudeSays('Claude.')], () async {
        outcome = await assistant.ask('Boucle');
      });
      expect((outcome as AssistantFailure).reason,
          AiCoreProblem.keptAsking.lensText);
      expect(requests, isEmpty);
    });

    test('an open question is not put to the wearer', () async {
      var asked = 0;
      assistant.askWearer = (_, {head = true}) async {
        asked++;
        return const YesNoResult(YesNoAnswer.yes, YesNoSource.voice);
      };
      aiCore.replies = ['ASK: Quelle ville ?', 'Précisez la ville.'];
      final outcome = await assistant.ask('Quel temps ?');
      expect(asked, 0);
      expect((outcome as AssistantAnswer).text, 'Précisez la ville.');
      expect(aiCore.messages(1).last.$2, startsWith('Not asked'));
    });

    test('a question too long for the lens is never cut, nor asked',
        () async {
      var asked = 0;
      assistant.askWearer = (_, {head = true}) async {
        asked++;
        return const YesNoResult(YesNoAnswer.yes, YesNoSource.voice);
      };
      final long = List.filled(40, 'vraiment').join(' ');
      aiCore.replies = ['ASK: Tu veux $long ?', 'Bon.'];
      await assistant.ask('Question');
      expect(asked, 0);
      expect(aiCore.messages(1).last.$2,
          contains(YesNoRefusal.tooLong.explanation));
    });

    test('a request the wearer moved on from asks them nothing', () async {
      var asked = 0;
      assistant.askWearer = (_, {head = true}) async {
        asked++;
        return const YesNoResult(YesNoAnswer.yes, YesNoSource.temple);
      };
      aiCore.replies = ['ASK: On éteint ?'];
      final outcome =
          await assistant.ask('Éteins', isCurrent: () => false);
      expect(asked, 0);
      expect((outcome as AssistantFailure).reason,
          YesNoRefusal.superseded.explanation);
    });
  });

  group('When AICore cannot answer', () {
    Future<void> allowClaude() async {
      FlutterSecureStorage.setMockInitialValues(
          {'assistant_api_key': 'sk-ant-test'});
      await assistant.setClaudeFallback(true);
    }

    test('the lens says to download the model, without Claude', () async {
      aiCore.status = 'downloadable';
      final outcome = await assistant.ask('Bonjour');
      expect((outcome as AssistantFailure).reason,
          AiCoreProblem.notDownloaded.lensText);
      expect(aiCore.generations, isEmpty);
    });

    test('a key alone does not send the question to Claude', () async {
      FlutterSecureStorage.setMockInitialValues(
          {'assistant_api_key': 'sk-ant-test'});
      aiCore.replies = [_genAi(AiCore.backgroundUseBlocked)];
      late AssistantResult outcome;
      final requests = await withClaude([_claudeSays('Claude.')], () async {
        outcome = await assistant.ask('Bonjour');
      });
      expect(requests, isEmpty);
      expect((outcome as AssistantFailure).reason,
          'On-device AI only answers while the app is open');
    });

    test('refused in the background, Claude answers instead', () async {
      await allowClaude();
      aiCore.replies = [_genAi(AiCore.backgroundUseBlocked)];
      late AssistantResult outcome;
      final requests = await withClaude([_claudeSays('Bonjour !')], () async {
        outcome = await assistant.ask('Bonjour');
      });
      expect((outcome as AssistantAnswer).text, 'Bonjour !');
      expect(requests, hasLength(1));
      expect((requests.single['messages'] as List).single['content'],
          'Bonjour');
    });

    test('model missing, Claude answers instead', () async {
      await allowClaude();
      aiCore.status = 'unavailable';
      final requests = await withClaude([_claudeSays('Claude.')], () async {
        final outcome = await assistant.ask('Bonjour');
        expect((outcome as AssistantAnswer).text, 'Claude.');
      });
      expect(requests, hasLength(1));
      expect(aiCore.generations, isEmpty);
    });

    test('an empty answer counts as a failure', () async {
      await allowClaude();
      aiCore.replies = ['   '];
      final requests = await withClaude([_claudeSays('Claude.')], () async {
        final outcome = await assistant.ask('Bonjour');
        expect((outcome as AssistantAnswer).text, 'Claude.');
      });
      expect(requests, hasLength(1));
    });

    test('allowed but no key: the lens says why', () async {
      await assistant.setClaudeFallback(true);
      aiCore.replies = [_genAi(AiCore.busyCode)];
      final outcome = await assistant.ask('Bonjour');
      expect((outcome as AssistantFailure).reason,
          AiCoreProblem.busy.lensText);
    });

    test('once the wearer was asked, Claude does not start over', () async {
      await allowClaude();
      var asked = 0;
      assistant.askWearer = (_, {head = true}) async {
        asked++;
        return const YesNoResult(YesNoAnswer.yes, YesNoSource.voice);
      };
      aiCore.replies = ['ASK: Paris ?', _genAi(AiCore.busyCode)];
      late AssistantResult outcome;
      final requests = await withClaude([_claudeSays('Claude.')], () async {
        outcome = await assistant.ask('Quel temps ?');
      });
      expect(asked, 1);
      expect(requests, isEmpty);
      expect((outcome as AssistantFailure).reason,
          AiCoreProblem.busy.lensText);
    });
  });
}
