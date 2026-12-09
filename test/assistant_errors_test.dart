import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/services/assistant_service.dart';

/// What the lens says when Claude does not answer: the wearer has no other
/// screen to find out why.
void main() {
  String reason(int status, [String body = '']) =>
      AssistantService.claudeFailureFor(status, body, 'claude-haiku-4-5')
          .reason;

  group('A failed request, in words', () {
    test('a refused key', () {
      expect(reason(401), 'Claude refused the API key');
    });

    test('a model name that does not exist', () {
      expect(reason(404), 'Claude has no model called claude-haiku-4-5');
    });

    test('the API\'s own message for a bad request', () {
      final body = jsonEncode({
        'type': 'error',
        'error': {
          'type': 'invalid_request_error',
          'message': 'Your credit balance is too low.',
        },
      });
      expect(reason(400, body), 'Your credit balance is too low.');
    });

    test('a bad request without a message still says something', () {
      expect(reason(400, 'oops'), 'Claude returned 400');
    });

    test('busy and overloaded', () {
      expect(reason(429), contains('wait'));
      expect(reason(529), 'Claude is overloaded, ask again');
    });
  });

  group('Retrying once', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues(
          {'assistant_api_key': 'sk-ant-test'});
      AssistantService.singleton.forgetThread();
      AssistantService.retryPause = Duration.zero;
    });

    Future<(AssistantResult, int)> askWith(List<int> statuses) async {
      var calls = 0;
      late AssistantResult result;
      await http.runWithClient(
        () async => result = await AssistantService.singleton.ask('Salut'),
        () => MockClient((_) async {
          final status = statuses[calls.clamp(0, statuses.length - 1)];
          calls++;
          return status == 200
              ? http.Response(
                  jsonEncode({
                    'stop_reason': 'end_turn',
                    'content': [
                      {'type': 'text', 'text': 'Bonjour.'}
                    ],
                  }),
                  200)
              : http.Response('{}', status);
        }),
      );
      return (result, calls);
    }

    test('an overloaded Claude is asked a second time', () async {
      final (result, calls) = await askWith([529, 200]);
      expect(calls, 2);
      expect((result as AssistantAnswer).text, 'Bonjour.');
    });

    test('but not a third', () async {
      final (result, calls) = await askWith([529, 529, 200]);
      expect(calls, 2);
      expect(result, isA<AssistantFailure>());
    });

    test('a refused key is not retried', () async {
      final (result, calls) = await askWith([401, 200]);
      expect(calls, 1);
      expect((result as AssistantFailure).reason, 'Claude refused the API key');
    });
  });
}
