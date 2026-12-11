import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/models/feedback.dart';
import 'package:g1_extended/services/feedback_outbox.dart';
import 'package:g1_extended/services/proof_of_work.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final outbox = FeedbackOutbox.singleton;
  late List<http.Request> requests;

  /// Status the POST answers with, one per call; the last one repeats.
  late List<int> postStatuses;
  late int challengeStatus;
  late int difficulty;
  late bool offline;
  var challengeCount = 0;

  FeedbackPayload payload(String id, [String message = 'Hello']) =>
      FeedbackPayload.fromForm(
        id: id,
        type: FeedbackType.opinion,
        message: message,
        now: DateTime.utc(2026, 12, 9),
      );

  String uuid(int n) =>
      '00000000-0000-4000-8000-${n.toString().padLeft(12, '0')}';

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    final dir = Directory.systemTemp.createTempSync('outbox-');
    addTearDown(() => dir.deleteSync(recursive: true));
    FeedbackOutbox.storage = OutboxFile(directory: () async => dir);
    requests = [];
    postStatuses = [200];
    challengeStatus = 200;
    difficulty = 4;
    offline = false;
    challengeCount = 0;

    // The real solver, inline: a small difficulty keeps it instant.
    FeedbackOutbox.solver = (c, d) async => ProofOfWork.solve(c, d);
    FeedbackOutbox.clientFactory = () => MockClient((request) async {
          requests.add(request);
          if (offline) throw const SocketException('offline');
          if (request.url.path.endsWith('/challenge')) {
            challengeCount++;
            return http.Response(
              jsonEncode({
                'challenge': '1.${'0' * 31}$challengeCount.1796852828.'
                    '$difficulty.${'a' * 64}',
                'difficulty': difficulty,
                'expires': 1796852828,
              }),
              challengeStatus,
            );
          }
          final status =
              postStatuses.length > 1 ? postStatuses.removeAt(0) : postStatuses.first;
          return http.Response('{"ok":${status == 200}}', status);
        });
  });

  group('submit', () {
    test('sent: the server has it, the phone forgets it', () async {
      final result = await outbox.submit(payload(uuid(1)));

      expect(result, FeedbackSendResult.sent);
      expect(await outbox.entries(), isEmpty);
      expect(outbox.waiting.value, 0);
    });

    test('the POST carries a solved puzzle and nothing about the phone',
        () async {
      await outbox.submit(payload(uuid(1)));

      expect(requests.map((r) => r.method), ['GET', 'POST']);
      expect(requests.first.url.toString(), FeedbackOutbox.challengeEndpoint);

      final post = requests.last;
      expect(post.url.toString(), FeedbackOutbox.endpoint);
      expect(post.headers['Content-Type'], startsWith('application/json'));
      expect(post.headers['User-Agent'], FeedbackOutbox.userAgent);
      expect(post.headers['User-Agent'], isNot(contains(RegExp(r'\d+\.\d+'))));

      final body = jsonDecode(post.body) as Map<String, dynamic>;
      final challenge = body['challenge'] as String;
      final nonce = body['nonce'] as int;
      expect(ProofOfWork.verify(challenge, nonce, difficulty), isTrue);
      expect(body['message'], 'Hello');
      expect(body.containsKey('tech'), isFalse);
      expect(body.containsKey('website'), isFalse);
    });

    test('offline: kept on the phone, never lost', () async {
      offline = true;
      final result = await outbox.submit(payload(uuid(1), 'Keep me'));

      expect(result, FeedbackSendResult.queued);
      final waiting = await outbox.entries();
      expect(waiting, hasLength(1));
      expect(waiting.single.payload.message, 'Keep me');
      expect(waiting.single.attempts, 1);
      expect(waiting.single.rejected, isFalse);
    });

    test('rate limited or server down: queued for later', () async {
      for (final status in [429, 500, 502, 503]) {
        await FeedbackOutbox.storage.write('[]');
        postStatuses = [status];
        expect(await outbox.submit(payload(uuid(status))),
            FeedbackSendResult.queued,
            reason: 'HTTP $status');
        expect(await outbox.entries(), hasLength(1));
      }
    });

    test('no puzzle from the server: queued, nothing posted', () async {
      challengeStatus = 503;
      expect(await outbox.submit(payload(uuid(1))), FeedbackSendResult.queued);
      expect(requests.where((r) => r.method == 'POST'), isEmpty);
    });

    test('an absurd difficulty is not attempted', () async {
      difficulty = ProofOfWork.maxDifficulty + 1;
      expect(await outbox.submit(payload(uuid(1))), FeedbackSendResult.queued);
      expect(requests.where((r) => r.method == 'POST'), isEmpty);
    });

    test('a stale puzzle (403) is retried once with a fresh one', () async {
      postStatuses = [403, 200];
      expect(await outbox.submit(payload(uuid(1))), FeedbackSendResult.sent);
      expect(challengeCount, 2);
      final challenges = requests
          .where((r) => r.method == 'POST')
          .map((r) => (jsonDecode(r.body) as Map)['challenge'])
          .toSet();
      expect(challenges, hasLength(2));
    });

    test('a 403 twice in a row waits for later', () async {
      postStatuses = [403];
      expect(await outbox.submit(payload(uuid(1))), FeedbackSendResult.queued);
      expect(await outbox.entries(), hasLength(1));
    });

    test('refused by the server: kept and marked, not retried by itself',
        () async {
      postStatuses = [400];
      expect(
          await outbox.submit(payload(uuid(1))), FeedbackSendResult.rejected);
      final waiting = await outbox.entries();
      expect(waiting.single.rejected, isTrue);

      requests.clear();
      await outbox.flush();
      expect(requests, isEmpty);
    });

    test('the outbox has a ceiling, and says so', () async {
      offline = true;
      for (var i = 0; i < FeedbackOutbox.capacity; i++) {
        await outbox.submit(payload(uuid(i)));
      }
      expect(() => outbox.enqueue(payload(uuid(999))),
          throwsA(isA<FeedbackOutboxFull>()));
      expect(await outbox.entries(), hasLength(FeedbackOutbox.capacity));
    });

    test('onQueued runs once the message is stored, before any request',
        () async {
      var storedFirst = false;
      await outbox.submit(payload(uuid(1)), onQueued: () async {
        storedFirst =
            (await outbox.entries()).single.payload.id == uuid(1) &&
                requests.isEmpty;
      });
      expect(storedFirst, isTrue);
      expect(await outbox.entries(), isEmpty);
    });

    test('the same message is stored once', () async {
      offline = true;
      await outbox.submit(payload(uuid(1)));
      await outbox.enqueue(payload(uuid(1)));
      expect(await outbox.entries(), hasLength(1));
    });
  });

  group('retry', () {
    test('flush sends what waited, in order', () async {
      offline = true;
      await outbox.submit(payload(uuid(1), 'first'));
      await outbox.submit(payload(uuid(2), 'second'));

      offline = false;
      requests.clear();
      final outcome = await outbox.flush();

      expect(outcome.sent, 2);
      expect(outcome.left, 0);
      final posted = requests
          .where((r) => r.method == 'POST')
          .map((r) => (jsonDecode(r.body) as Map)['message']);
      expect(posted, ['first', 'second']);
    });

    test('flush stops at the first network failure', () async {
      offline = true;
      await outbox.submit(payload(uuid(1)));
      await outbox.submit(payload(uuid(2)));

      requests.clear();
      final outcome = await outbox.flush();
      expect(outcome.left, 2);
      expect(requests, hasLength(1));
    });

    test('a manual retry includes refused messages', () async {
      postStatuses = [400];
      await outbox.submit(payload(uuid(1)));

      postStatuses = [200];
      final outcome = await outbox.flush(includeRejected: true);
      expect(outcome.sent, 1);
      expect(await outbox.entries(), isEmpty);
    });

    test('flushIfDue waits an hour between quiet retries', () async {
      offline = true;
      await outbox.submit(payload(uuid(1)));
      await outbox.flush(); // stamps the last attempt

      offline = false;
      requests.clear();
      await outbox.flushIfDue(now: DateTime.now().add(const Duration(minutes: 30)));
      expect(requests, isEmpty);

      await outbox.flushIfDue(
          now: DateTime.now().add(const Duration(hours: 1, minutes: 1)));
      expect(await outbox.entries(), isEmpty);
    });

    test('flushIfDue leaves alone a message past its automatic attempts',
        () async {
      offline = true;
      await outbox.submit(payload(uuid(1), 'given up'));
      for (var i = 1; i < FeedbackOutbox.maxAutoAttempts; i++) {
        await outbox.flush();
      }
      expect((await outbox.entries()).single.attempts,
          FeedbackOutbox.maxAutoAttempts);
      await outbox.submit(payload(uuid(2), 'fresh'));

      offline = false;
      requests.clear();
      await outbox.flushIfDue(
          now: DateTime.now().add(const Duration(hours: 2)));

      final posted = requests
          .where((r) => r.method == 'POST')
          .map((r) => (jsonDecode(r.body) as Map)['message']);
      expect(posted, ['fresh']);
      expect((await outbox.entries()).single.payload.id, uuid(1));
    });

    test('flushIfDue does nothing with an empty outbox', () async {
      await outbox.flushIfDue();
      expect(requests, isEmpty);
    });

    test('remove deletes one message', () async {
      offline = true;
      await outbox.submit(payload(uuid(1)));
      await outbox.submit(payload(uuid(2)));
      await outbox.remove(uuid(1));
      final left = await outbox.entries();
      expect(left.single.payload.id, uuid(2));
    });

    test('an outbox kept as a preference moves to its own file', () async {
      offline = true;
      await outbox.submit(payload(uuid(1), 'from before'));
      final kept = await FeedbackOutbox.storage.read();

      // As an earlier version left it: in the preferences, no file yet.
      final dir = Directory.systemTemp.createTempSync('outbox-');
      addTearDown(() => dir.deleteSync(recursive: true));
      FeedbackOutbox.storage = OutboxFile(directory: () async => dir);
      SharedPreferences.setMockInitialValues({'feedback_outbox_v1': kept!});

      expect((await outbox.entries()).single.payload.message, 'from before');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('feedback_outbox_v1'), isNull);
      expect(File('${dir.path}/outbox.json').existsSync(), isTrue);
    });

    test('an unreadable outbox is not fatal', () async {
      SharedPreferences.setMockInitialValues(
          {'feedback_outbox_v1': 'not json'});
      expect(await outbox.entries(), isEmpty);
    });
  });

  group('classify', () {
    test('only "this message is wrong" is final', () {
      expect(FeedbackOutbox.classify(200), FeedbackSendResult.sent);
      expect(FeedbackOutbox.classify(204), FeedbackSendResult.sent);
      for (final s in [400, 413, 415, 422]) {
        expect(FeedbackOutbox.classify(s), FeedbackSendResult.rejected);
      }
      for (final s in [403, 404, 405, 408, 429, 500, 503]) {
        expect(FeedbackOutbox.classify(s), FeedbackSendResult.queued);
      }
    });
  });

  group('draft', () {
    test('kept when the form is left, cleared once sent', () async {
      await const FeedbackDraft(
        type: FeedbackType.bug,
        message: 'half written',
        rating: 3,
      ).save();

      final draft = await FeedbackDraft.load();
      expect(draft.type, FeedbackType.bug);
      expect(draft.message, 'half written');
      expect(draft.rating, 3);

      await FeedbackDraft.clear();
      expect((await FeedbackDraft.load()).isEmpty, isTrue);
    });

    test('keeps the id its message will be sent under', () async {
      await FeedbackDraft(id: uuid(7), message: 'half written').save();
      expect((await FeedbackDraft.load()).id, uuid(7));
    });

    test('an empty draft is not stored', () async {
      await const FeedbackDraft(message: '  ').save();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('feedback_draft_v1'), isNull);
    });
  });
}
