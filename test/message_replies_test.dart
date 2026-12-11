import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:notification_listener_service/notification_event.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/services/aicore.dart';
import 'package:g1_extended/services/assistant_questions.dart';
import 'package:g1_extended/services/assistant_service.dart';
import 'package:g1_extended/services/dictation_service.dart';
import 'package:g1_extended/services/message_replies.dart';
import 'package:g1_extended/services/voice_command_runner.dart';
import 'package:g1_extended/services/voice_commands.dart';
import 'package:g1_extended/services/yes_no_service.dart';

/// The message_replies plugin, played by a fake method channel: the
/// conversations it holds, and every reply it was asked to send.
class _FakePlugin {
  List<Map<String, Object?>> held = [];
  String status = 'sent';
  final List<Map<Object?, Object?>> sent = [];
  int captures = 0;

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(MessageReplies.channel, (call) async {
      switch (call.method) {
        case 'capture':
          captures++;
          return null;
        case 'list':
          return held;
        case 'send':
          sent.add(call.arguments as Map<Object?, Object?>);
          return status;
      }
      return null;
    });
  }
}

final DateTime _now = DateTime(2026, 12, 11, 18, 30);

Map<String, Object?> _held(
  String key,
  String conversation, {
  String app = 'WhatsApp',
  String text = 'Tu arrives quand ?',
  Duration ago = const Duration(minutes: 2),
  bool group = false,
  bool answered = false,
  String? sender,
}) =>
    {
      'key': key,
      'package': 'com.$app'.toLowerCase(),
      'app': app,
      'conversation': conversation,
      'sender': sender,
      'text': text,
      'group': group,
      'answered': answered,
      'at': _now.subtract(ago).millisecondsSinceEpoch,
    };

ReplyableMessage _message(Map<String, Object?> held) =>
    ReplyableMessage.fromMap(held)!;

const _yes = YesNoResult(YesNoAnswer.yes, YesNoSource.voice);
const _no = YesNoResult(YesNoAnswer.no, YesNoSource.temple);

/// The wearer, answering each question in turn with [answers] (the last
/// one again once they run out), and what they were asked.
class _Wearer {
  _Wearer(this.answers);
  final List<Object?> answers;
  final List<String> asked = [];
  final List<bool> head = [];

  Future<YesNoResult?> call(String question, {bool head = true}) async {
    asked.add(question);
    this.head.add(head);
    final answer = answers[(asked.length - 1).clamp(0, answers.length - 1)];
    if (answer is Exception) throw answer;
    return answer as YesNoResult?;
  }
}

Map<String, dynamic> _claudeCalls(String name, Map<String, dynamic> input,
        {String id = 'toolu_1'}) =>
    {
      'stop_reason': 'tool_use',
      'content': [
        {'type': 'tool_use', 'id': id, 'name': name, 'input': input},
      ],
    };

Map<String, dynamic> _claudeSays(String text) => {
      'stop_reason': 'end_turn',
      'content': [
        {'type': 'text', 'text': text},
      ],
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final replies = MessageReplies.singleton;
  final assistant = AssistantService.singleton;
  final defaultReplyAsker = replies.askWearer;
  final defaultAssistantAsker = assistant.askWearer;
  final defaultExcluded = replies.isExcluded;
  late _FakePlugin plugin;

  setUp(() {
    SharedPreferences.setMockInitialValues(
        {'speech_model_id': 'vosk-model-small-fr-0.22'});
    FlutterSecureStorage.setMockInitialValues({});
    LensStrings.use(LensLanguage.french);
    plugin = _FakePlugin()..install();
    replies.now = () => _now;
    assistant.now = () => _now;
    assistant.forgetThread();
  });

  tearDown(() {
    replies.askWearer = defaultReplyAsker;
    replies.now = DateTime.now;
    replies.isExcluded = defaultExcluded;
    assistant.askWearer = defaultAssistantAsker;
    assistant.now = DateTime.now;
    LensStrings.use(LensLanguage.english);
  });

  group('The confirmation', () {
    final marc = _message(_held('0|com.whatsapp|1|marc|0', 'Marc'));

    test('a yes sends the text shown, to the conversation shown', () async {
      final wearer = _Wearer([_yes]);
      replies.askWearer = wearer.call;

      final attempt =
          await replies.confirmAndSend(marc, "J'arrive dans 10 min.");

      expect(wearer.asked, ["À Marc : « J'arrive dans 10 min. » Envoyer ?"]);
      // Never the head: a nod is inferred, not said.
      expect(wearer.head, [false]);
      expect(plugin.sent, [
        {'key': '0|com.whatsapp|1|marc|0', 'text': "J'arrive dans 10 min."},
      ]);
      expect(attempt.sent, isTrue);
      expect(attempt.lensText, 'Envoyé à Marc');
    });

    for (final (label, answer, lens) in [
      ('a no', _no, 'Non envoyé.'),
      ('no answer', null, "Pas de réponse : rien n'est envoyé."),
      (
        'a question that could not be shown',
        const YesNoNotAsked(YesNoRefusal.silentMode),
        LensStrings.textIn(LensLanguage.french, LensText.questionSilentMode),
      ),
      ('a failure on the glasses', Exception('link lost'),
          "Pas de réponse : rien n'est envoyé."),
    ]) {
      test('$label sends nothing, and the lens says so', () async {
        replies.askWearer = _Wearer([answer]).call;

        final attempt = await replies.confirmAndSend(marc, "J'arrive");

        expect(plugin.sent, isEmpty);
        expect(attempt.sent, isFalse);
        expect(attempt.lensText, lens);
      });
    }

    test('a reply too long for the lens is not asked, and not sent',
        () async {
      final wearer = _Wearer([_yes]);
      replies.askWearer = wearer.call;

      final attempt = await replies.confirmAndSend(
          marc, List.filled(40, 'vraiment').join(' '));

      expect(attempt.outcome, ReplyOutcome.tooLong);
      expect(wearer.asked, isEmpty);
      expect(plugin.sent, isEmpty);
      expect(attempt.lensText, contains("rien n'est envoyé"));
    });

    test('a reply the lens cannot draw is not asked, and not sent', () async {
      final wearer = _Wearer([_yes]);
      replies.askWearer = wearer.call;

      final attempt = await replies.confirmAndSend(marc, 'مرحبا بك');

      expect(attempt.outcome, ReplyOutcome.notDisplayable);
      expect(wearer.asked, isEmpty);
      expect(plugin.sent, isEmpty);
    });

    test('what is sent is what the lens showed, emoji and œ included',
        () async {
      final wearer = _Wearer([_yes]);
      replies.askWearer = wearer.call;

      await replies.confirmAndSend(marc, '  Avec   plaisir 🙂 mon cœur  ');

      final text = plugin.sent.single['text'] as String;
      expect(wearer.asked.single, contains('« $text »'));
      expect(text, isNot(contains('œ')));
      expect(text, isNot(contains('  ')));
      expect(MessageReplies.sendable(text), text);
    });

    test('a group is named as one', () async {
      final wearer = _Wearer([_no]);
      replies.askWearer = wearer.call;
      final family = _message(_held('k', 'Famille', group: true));

      await replies.confirmAndSend(family, 'Ok');

      expect(wearer.asked.single, 'À Famille (groupe) : « Ok » Envoyer ?');
    });

    test('a message the app no longer answers: nothing sent, and said',
        () async {
      replies.askWearer = _Wearer([_yes]).call;
      plugin.status = 'gone';

      final attempt = await replies.confirmAndSend(marc, 'Ok');

      expect(attempt.sent, isFalse);
      expect(attempt.lensText, contains("rien n'est envoyé"));
    });
  });

  group('What is offered', () {
    test('newest first, at most five, none too old or excluded', () async {
      plugin.held = [
        for (var i = 0; i < 7; i++)
          _held('k$i', 'P$i', ago: Duration(minutes: i)),
        _held('old', 'Old', ago: const Duration(hours: 2)),
        _held('ex', 'Excluded', app: 'Signal'),
      ];
      replies.isExcluded = (package) => package == 'com.signal';

      final recent = await replies.recent();

      expect(recent.map((m) => m.key), ['k0', 'k1', 'k2', 'k3', 'k4']);
    });

    test('a notification that can be answered is captured on arrival',
        () async {
      await replies.remember(_event(canReply: true));
      await replies.remember(_event(canReply: false));
      expect(plugin.captures, 1);
    });

    test('an assistant sees who, which app, when and the text, no more', () {
      final described = MessageReplies.describe([
        _message(_held('0|com.whatsapp|1|+33612345678|10001', 'Marc')),
        _message(_held('k2', 'Famille',
            app: 'Signal', group: true, sender: 'Julie', answered: true,
            ago: const Duration(minutes: 12))),
      ], now: _now);

      expect(described,
          'm1 — Marc (WhatsApp), 2 min ago: "Tu arrives quand ?"\n'
          'm2 — Famille (group, Signal), from Julie, 12 min ago, already '
          'answered: "Tu arrives quand ?"');
      expect(described, isNot(contains('+336')));
      expect(described, isNot(contains('com.whatsapp')));
    });
  });

  group('A request read on the phone', () {
    test('parses whom and what', () {
      ReplyWords parse(String text) =>
          ReplyWords.parse(text, names: ['Marc Dupont', 'Julie']);

      var words = parse("Réponds à Marc que j'arrive dans 10 minutes");
      expect((words.name, words.text), ('Marc', "J'arrive dans 10 minutes"));
      words = parse("réponds à Marc Dupont j'arrive");
      expect((words.name, words.text), ('Marc Dupont', "J'arrive"));
      words = parse("réponds-lui que j'arrive");
      expect((words.name, words.text), (null, "J'arrive"));
      words = parse("dis-lui qu'il pleut");
      expect((words.name, words.text), (null, 'Il pleut'));
      words = parse('réponds à Paul que oui');
      expect((words.name, words.text), ('Paul', 'Oui'));
      words = parse('reply to Julie saying on my way');
      expect((words.name, words.text), ('Julie', 'On my way'));
      words = parse("j'arrive dans cinq minutes");
      expect((words.addressed, words.name, words.text),
          (false, null, "J'arrive dans cinq minutes"));
    });

    test('a name heard sends to that conversation, without a doubt',
        () async {
      plugin.held = [
        _held('julie', 'Julie', app: 'Messages',
            ago: const Duration(minutes: 1)),
        _held('marc', 'Marc'),
      ];
      final wearer = _Wearer([_yes]);
      replies.askWearer = wearer.call;

      final attempt = await replies
          .replyLocally("Réponds à Marc que j'arrive dans 10 minutes");

      expect(wearer.asked,
          ["À Marc : « J'arrive dans 10 minutes » Envoyer ?"]);
      expect(plugin.sent.single,
          {'key': 'marc', 'text': "J'arrive dans 10 minutes"});
      expect(attempt.lensText, 'Envoyé à Marc');
    });

    test('no name and several conversations: the recipient is asked first',
        () async {
      plugin.held = [
        _held('julie', 'Julie', app: 'Messages',
            ago: const Duration(minutes: 1)),
        _held('marc', 'Marc'),
      ];
      final wearer = _Wearer([_no, _yes, _yes]);
      replies.askWearer = wearer.call;

      await replies.replyLocally("réponds-lui que j'arrive");

      expect(wearer.asked, [
        'Répondre à Julie sur Messages ?',
        'Répondre à Marc sur WhatsApp ?',
        "À Marc : « J'arrive » Envoyer ?",
      ]);
      expect(plugin.sent.single, {'key': 'marc', 'text': "J'arrive"});
    });

    test('two conversations with the same name: the recipient is asked',
        () async {
      plugin.held = [
        _held('marc-sms', 'Marc', app: 'Messages',
            ago: const Duration(minutes: 1)),
        _held('marc-wa', 'Marc'),
      ];
      final wearer = _Wearer([_yes, _yes]);
      replies.askWearer = wearer.call;

      await replies.replyLocally('réponds à Marc que ok');

      expect(wearer.asked.first, 'Répondre à Marc sur Messages ?');
      expect(plugin.sent.single['key'], 'marc-sms');
    });

    test('no answer about the recipient: nothing more asked, nothing sent',
        () async {
      plugin.held = [_held('a', 'Julie'), _held('b', 'Marc')];
      final wearer = _Wearer([null]);
      replies.askWearer = wearer.call;

      final attempt = await replies.replyLocally('réponds que ok');

      expect(wearer.asked, hasLength(1));
      expect(plugin.sent, isEmpty);
      expect(attempt.lensText, "Pas de réponse : rien n'est envoyé.");
    });

    test('every recipient refused: nothing sent', () async {
      plugin.held = [_held('a', 'Julie'), _held('b', 'Marc')];
      replies.askWearer = _Wearer([_no]).call;

      final attempt = await replies.replyLocally('réponds que ok');

      expect(plugin.sent, isEmpty);
      expect(attempt.lensText, 'Non envoyé.');
    });

    test('nobody by that name, or nothing to answer: said, not sent',
        () async {
      final wearer = _Wearer([_yes]);
      replies.askWearer = wearer.call;

      var attempt = await replies.replyLocally('réponds à Marc que ok');
      expect(attempt.lensText, 'Aucun message récent auquel répondre');

      plugin.held = [_held('julie', 'Julie')];
      attempt = await replies.replyLocally('réponds à Marc que ok');
      expect(attempt.lensText, 'Aucun message récent de Marc');

      attempt = await replies.replyLocally('réponds à Julie');
      expect(attempt.outcome, ReplyOutcome.nothingToSay);

      expect(wearer.asked, isEmpty);
      expect(plugin.sent, isEmpty);
    });

    test('the "reply" voice command goes through the same confirmation',
        () async {
      plugin.held = [_held('marc', 'Marc')];
      replies.askWearer = _Wearer([_no]).call;

      final command = VoiceCommands.parse('réponds je suis en route')!;
      final line = await VoiceCommandRunner.singleton.run(command);

      expect(line, 'Non envoyé.');
      expect(plugin.sent, isEmpty);
    });
  });

  group('Claude', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({
        'speech_model_id': 'vosk-model-small-fr-0.22',
        'assistant_enabled': true,
        'assistant_provider': 'claude',
      });
      FlutterSecureStorage.setMockInitialValues(
          {'assistant_api_key': 'sk-ant-test'});
      plugin.held = [
        _held('julie', 'Julie', app: 'Messages',
            text: 'On mange à 20 h ?', ago: const Duration(minutes: 1)),
        _held('marc', 'Marc'),
      ];
    });

    Future<List<Map<String, dynamic>>> talk(
      List<Map<String, dynamic>> answers,
      Future<void> Function() body,
    ) async {
      final requests = <Map<String, dynamic>>[];
      await http.runWithClient(body, () => MockClient((request) async {
            requests.add(jsonDecode(request.body) as Map<String, dynamic>);
            final answer =
                answers[(requests.length - 1).clamp(0, answers.length - 1)];
            return http.Response(jsonEncode(answer), 200,
                headers: {'content-type': 'application/json; charset=utf-8'});
          }));
      return requests;
    }

    test('replies with its tool, once the wearer said yes', () async {
      final wearer = _Wearer([_yes]);
      replies.askWearer = wearer.call;
      late AssistantResult result;

      final requests = await talk([
        _claudeCalls(ReplyTool.toolName,
            {'id': 'm2', 'text': "J'arrive dans 10 min."}),
      ], () async {
        result = await assistant
            .replyToMessage("réponds à Marc que j'arrive dans 10 minutes");
      });

      // One request: the outcome is shown as it is, not sent back.
      expect(requests, hasLength(1));
      final tools = requests.single['tools'] as List;
      final tool = tools.firstWhere((t) => t['name'] == ReplyTool.toolName);
      expect(((tool['input_schema'] as Map)['properties'] as Map)['id']['enum'],
          ['m1', 'm2']);
      expect(requests.single['system'],
          contains('m2 — Marc (WhatsApp), 2 min ago: "Tu arrives quand ?"'));
      expect(wearer.asked, ["À Marc : « J'arrive dans 10 min. » Envoyer ?"]);
      expect(plugin.sent.single,
          {'key': 'marc', 'text': "J'arrive dans 10 min."});
      expect((result as AssistantAnswer).text, 'Envoyé à Marc');
    });

    test('a no from the wearer: nothing sent', () async {
      replies.askWearer = _Wearer([_no]).call;
      late AssistantResult result;

      await talk([
        _claudeCalls(ReplyTool.toolName, {'id': 'm2', 'text': 'Oui'}),
      ], () async {
        result = await assistant.replyToMessage('réponds oui à Marc');
      });

      expect(plugin.sent, isEmpty);
      expect((result as AssistantAnswer).text, 'Non envoyé.');
    });

    test('a recipient the request does not name is confirmed first',
        () async {
      final wearer = _Wearer([_yes, _yes]);
      replies.askWearer = wearer.call;

      await talk([
        _claudeCalls(ReplyTool.toolName, {'id': 'm1', 'text': 'Oui'}),
      ], () async {
        await assistant.replyToMessage('réponds oui');
      });

      expect(wearer.asked,
          ['Répondre à Julie sur Messages ?', 'À Julie : « Oui » Envoyer ?']);
      expect(plugin.sent.single['key'], 'julie');
    });

    test('a recipient refused stops there', () async {
      final wearer = _Wearer([_no]);
      replies.askWearer = wearer.call;

      await talk([
        _claudeCalls(ReplyTool.toolName, {'id': 'm1', 'text': 'Oui'}),
      ], () async {
        await assistant.replyToMessage('réponds oui');
      });

      expect(wearer.asked, hasLength(1));
      expect(plugin.sent, isEmpty);
    });

    test('an id it made up sends nothing', () async {
      final wearer = _Wearer([_yes]);
      replies.askWearer = wearer.call;
      late AssistantResult result;

      final requests = await talk([
        _claudeCalls(ReplyTool.toolName, {'id': 'm9', 'text': 'Oui'}),
        _claudeSays('Je ne trouve pas ce message.'),
      ], () async {
        result = await assistant.replyToMessage('réponds oui à Paul');
      });

      final results = (requests[1]['messages'] as List).last['content'] as List;
      expect(results.single['is_error'], isTrue);
      expect(wearer.asked, isEmpty);
      expect(plugin.sent, isEmpty);
      expect((result as AssistantAnswer).text, 'Je ne trouve pas ce message.');
    });

    test('an ordinary question carries no message and no reply tool',
        () async {
      final requests = await talk([_claudeSays('Lima.')], () async {
        await assistant.ask('quelle est la capitale du Pérou');
      });

      final sent = jsonEncode(requests.single);
      expect(sent, isNot(contains('Tu arrives quand')));
      expect(sent, isNot(contains('Marc')));
      expect(sent, isNot(contains(ReplyTool.toolName)));
    });

    test('nor does the question after a reply', () async {
      replies.askWearer = _Wearer([_yes]).call;

      final requests = await talk([
        _claudeCalls(ReplyTool.toolName, {'id': 'm2', 'text': 'Ok'}),
        _claudeSays('Lima.'),
      ], () async {
        await assistant.replyToMessage('réponds ok à Marc');
        await assistant.ask('quelle est la capitale du Pérou');
      });

      final followUp = jsonEncode(requests.last);
      expect(followUp, isNot(contains('Tu arrives quand')));
      expect(followUp, isNot(contains(ReplyTool.toolName)));
    });

    test('a yes/no question of its own comes before the reply', () async {
      final wearer = _Wearer([_yes, _yes]);
      replies.askWearer = wearer.call;
      assistant.askWearer = wearer.call;

      await talk([
        _claudeCalls(WearerQuestions.toolName,
            {'question': 'Dire que tu arrives à 20 h ?'}),
        _claudeCalls(ReplyTool.toolName,
            {'id': 'm1', 'text': "Oui, j'arrive à 20 h"}, id: 'toolu_2'),
      ], () async {
        await assistant.replyToMessage('réponds à Julie que oui');
      });

      expect(wearer.asked, [
        'Dire que tu arrives à 20 h ?',
        "À Julie : « Oui, j'arrive à 20 h » Envoyer ?",
      ]);
      expect(plugin.sent.single['text'], "Oui, j'arrive à 20 h");
    });
  });

  group('The on-device model', () {
    final generations = <Map<Object?, Object?>>[];

    setUp(() {
      SharedPreferences.setMockInitialValues({
        'speech_model_id': 'vosk-model-small-fr-0.22',
        'assistant_enabled': true,
        'assistant_provider': 'aicore',
      });
      plugin.held = [
        _held('julie', 'Julie', app: 'Messages',
            ago: const Duration(minutes: 1)),
        _held('marc', 'Marc'),
      ];
      generations.clear();
    });

    void answers(String reply) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(AiCore.channel, (call) async {
        switch (call.method) {
          case 'status':
            return 'available';
          case 'generate':
            generations.add(call.arguments as Map<Object?, Object?>);
            return {'text': reply, 'finishReason': 0};
        }
        return null;
      });
    }

    test('drafts in a REPLY line, sent once confirmed', () async {
      answers("REPLY: 2 | J'arrive dans 10 minutes");
      final wearer = _Wearer([_yes]);
      replies.askWearer = wearer.call;

      final result = await assistant
          .replyToMessage("réponds à Marc que j'arrive dans 10 minutes");

      expect(generations.single['system'] as String,
          contains('2 — Marc (WhatsApp)'));
      expect(wearer.asked,
          ["À Marc : « J'arrive dans 10 minutes » Envoyer ?"]);
      expect(plugin.sent.single['key'], 'marc');
      expect((result as AssistantAnswer).text, 'Envoyé à Marc');
    });

    test('anything else, and the request is read on the phone', () async {
      answers('Bien sûr !');
      final wearer = _Wearer([_no]);
      replies.askWearer = wearer.call;

      await assistant.replyToMessage("réponds à Marc que j'arrive");

      expect(wearer.asked, ["À Marc : « J'arrive » Envoyer ?"]);
      expect(plugin.sent, isEmpty);
    });
  });

  group('A hold right after a message', () {
    test('answers the newest, within the window and not answered', () async {
      plugin.held = [
        _held('new', 'Julie', ago: const Duration(seconds: 5)),
        _held('old', 'Marc'),
      ];
      expect((await replies.shortcutTarget(_now))?.key, 'new');
      expect(
          await replies
              .shortcutTarget(_now.add(MessageReplies.shortcutWindow)),
          isNull);

      plugin.held = [
        _held('new', 'Julie',
            ago: const Duration(seconds: 5), answered: true),
      ];
      expect(await replies.shortcutTarget(_now), isNull);
    });

    group('in the dictation', () {
      final dictation = DictationService.singleton;
      late Directory dir;
      late List<String> lens;
      late List<String> askedAssistant;
      late List<(String, String?)> replied;
      ReplyableMessage? shortcut;

      setUp(() {
        dir = Directory.systemTemp.createTempSync('reply-');
        Hive.init(dir.path);
        lens = [];
        askedAssistant = [];
        replied = [];
        shortcut = null;
        dictation.now = () => _now;
        dictation.outlets = DictationOutlets(
          assistantConfigured: () async => true,
          houseConfigured: () async => false,
          askAssistant: (question, progress, isCurrent) async {
            askedAssistant.add(question);
            return const AssistantAnswer('answer');
          },
          askHouse: (question, progress, isCurrent) async =>
              const AssistantAnswer('house'),
          runCommand: (command) async => 'command',
          showText: (text) async => lens.add(text),
          closeLens: () async {},
          replyShortcut: (pressedAt) async =>
              pressedAt == _now ? shortcut : null,
          replyToMessage: (transcript, target, progress, isCurrent) async {
            replied.add((transcript, target?.key));
            return const AssistantAnswer('Envoyé à Marc');
          },
        );
      });

      tearDown(() async {
        dictation.outlets = const DictationOutlets();
        dictation.now = DateTime.now;
        await Hive.deleteFromDisk();
        await Hive.close();
        dir.deleteSync(recursive: true);
      });

      test('a hold just after a message replies to it', () async {
        shortcut = _message(_held('marc', 'Marc'));
        dictation.beginSession();
        await dictation.record("Réponds-lui que j'arrive");

        expect(replied, [("Réponds-lui que j'arrive", 'marc')]);
        expect(askedAssistant, isEmpty);
        expect(lens.last, 'Envoyé à Marc');
      });

      test('without a recent message, the hold asks the assistant', () async {
        dictation.beginSession();
        await dictation.record('quelle heure est-il à Lima');

        expect(replied, isEmpty);
        expect(askedAssistant, ['quelle heure est-il à Lima']);
      });

      test('the forecast stays the forecast', () async {
        shortcut = _message(_held('marc', 'Marc'));
        dictation.beginSession();
        await dictation.record('quel temps fait-il');

        expect(replied, isEmpty);
        expect(lens.last, 'command');
      });

      test('a request to reply with no hold just before: to the messages',
          () async {
        await dictation.record("réponds à Marc que j'arrive");

        expect(replied, [("réponds à Marc que j'arrive", null)]);
      });

      test('from the hold to the plugin, nothing leaves without a yes',
          () async {
        dictation.outlets = DictationOutlets(
          assistantConfigured: () async => false,
          houseConfigured: () async => false,
          showText: (text) async => lens.add(text),
          closeLens: () async {},
          replyShortcut: replies.shortcutTarget,
        );
        plugin.held = [
          _held('marc', 'Marc', ago: const Duration(seconds: 3)),
        ];

        for (final answer in [null, _no]) {
          replies.askWearer = _Wearer([answer]).call;
          dictation.beginSession();
          await dictation.record("Réponds-lui que j'arrive");
          expect(plugin.sent, isEmpty);
        }

        final wearer = _Wearer([_yes]);
        replies.askWearer = wearer.call;
        dictation.beginSession();
        await dictation.record("Réponds-lui que j'arrive");

        expect(wearer.asked, ["À Marc : « J'arrive » Envoyer ?"]);
        expect(plugin.sent, [
          {'key': 'marc', 'text': "J'arrive"},
        ]);
        expect(lens.last, 'Envoyé à Marc');
      });
    });
  });
}

/// A notification as the listener plugin hands it over.
ServiceNotificationEvent _event({required bool canReply}) =>
    ServiceNotificationEvent(
        id: 1, packageName: 'com.whatsapp', canReply: canReply, title: 'Marc');
