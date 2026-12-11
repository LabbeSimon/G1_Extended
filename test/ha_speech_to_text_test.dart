import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:g1_extended/services/ha_speech_to_text.dart';

/// The shapes here were read off a real Home Assistant 2026.7 with
/// faster-whisper over Wyoming (see HaSpeechToText).
void main() {
  const metadata = {
    'languages': ['en', 'fr', 'de'],
    'formats': ['wav'],
    'codecs': ['pcm'],
    'sample_rates': [16000],
    'bit_rates': [16],
    'channels': [1],
  };
  const states = [
    {'entity_id': 'conversation.home_assistant', 'state': 'x'},
    {'entity_id': 'stt.faster_whisper', 'state': 'unknown'},
    {'entity_id': 'tts.supertonic', 'state': 'x'},
  ];

  HaSpeechToText stt(
    MockClientHandler handler, {
    String? provider,
  }) =>
      HaSpeechToText(
        config: () async => HaSttConfig(
          baseUrl: '192.168.1.20:8123',
          token: 'secret',
          provider: provider,
        ),
        client: () => MockClient(handler),
      );

  final pcm = Uint8List.fromList(List.filled(32000, 1));

  test('posts bare PCM with the header Home Assistant documents', () async {
    late http.Request posted;
    final service = stt((request) async {
      if (request.method == 'GET' && request.url.path == '/api/states') {
        return http.Response(jsonEncode(states), 200);
      }
      if (request.method == 'GET') {
        expect(request.url.path, '/api/stt/stt.faster_whisper');
        return http.Response(jsonEncode(metadata), 200);
      }
      posted = request;
      return http.Response(
          jsonEncode({'text': " Quel est l'état actuel du serveur ASUS ?",
              'result': 'success'}),
          200);
    });

    final text = await service.transcribe(pcm, language: 'fr');

    expect(text, "Quel est l'état actuel du serveur ASUS ?");
    expect(posted.url.toString(),
        'http://192.168.1.20:8123/api/stt/stt.faster_whisper');
    expect(posted.headers['Authorization'], 'Bearer secret');
    expect(
      posted.headers['X-Speech-Content'],
      'format=wav; codec=pcm; sample_rate=16000; bit_rate=16; channel=1; '
      'language=fr',
    );
    expect(posted.bodyBytes.length, pcm.length);
  });

  test('asks the engine once, then only posts', () async {
    var gets = 0;
    final service = stt((request) async {
      if (request.method == 'GET') {
        gets++;
        return http.Response(jsonEncode(metadata), 200);
      }
      return http.Response(jsonEncode({'text': 'x', 'result': 'success'}), 200);
    }, provider: 'stt.faster_whisper');

    await service.transcribe(pcm, language: 'fr');
    await service.transcribe(pcm, language: 'fr');
    expect(gets, 1);
  });

  test('a language the engine does not list is refused before any audio',
      () async {
    var posts = 0;
    final service = stt((request) async {
      if (request.method == 'GET') {
        return http.Response(jsonEncode({...metadata, 'languages': ['en']}),
            200);
      }
      posts++;
      return http.Response('{}', 200);
    }, provider: 'stt.faster_whisper');

    expect(() => service.transcribe(pcm, language: 'fr'),
        throwsA(isA<HaSttException>()));
    await pumpEventQueue();
    expect(posts, 0);
  });

  test('every failure is an HaSttException, for the fallback to catch',
      () async {
    for (final status in [401, 404, 415, 500]) {
      final service = stt((request) async {
        if (request.method == 'GET') {
          return http.Response(jsonEncode(metadata), 200);
        }
        return http.Response('no', status);
      }, provider: 'stt.faster_whisper');
      await expectLater(service.transcribe(pcm, language: 'fr'),
          throwsA(isA<HaSttException>()),
          reason: '$status');
    }

    final unreachable = stt((request) async {
      throw const SocketishException();
    }, provider: 'stt.faster_whisper');
    await expectLater(unreachable.transcribe(pcm, language: 'fr'),
        throwsA(isA<HaSttException>()));

    final unset = HaSpeechToText(config: () async => null);
    await expectLater(
        unset.transcribe(pcm, language: 'fr'), throwsA(isA<HaSttException>()));
  });

  test('an engine result other than success is a failure, empty text is not',
      () {
    expect(() => HaSpeechToText.parseResult(200, '{"text":null,"result":"error"}'),
        throwsA(isA<HaSttException>()));
    expect(HaSpeechToText.parseResult(200, '{"text":"","result":"success"}'), '');
  });

  test('the engine language is matched as the engine spells it', () {
    expect(matchLanguage(['en', 'fr'], 'fr'), 'fr');
    expect(matchLanguage(['fr-FR', 'en-US'], 'fr'), 'fr-FR');
    expect(matchLanguage(['fr'], 'fr_FR'), 'fr');
    expect(matchLanguage(['en'], 'fr'), isNull);
  });

  test('lists only speech-to-text entities', () {
    expect(HaSpeechToText.sttEntities(jsonEncode(states)),
        ['stt.faster_whisper']);
  });

  test('long silence gets a line break every second, speech is untouched',
      () {
    final silence = Uint8List(32000 * 20);
    final fixed = HaSpeechToText.withLineBreaks(silence);
    for (var second = 0; second < 20; second++) {
      final window = fixed.sublist(second * 32000, (second + 1) * 32000);
      expect(window.contains(0x0A), isTrue, reason: 'second $second');
    }
    expect(silence.contains(0x0A), isFalse, reason: 'the input is not changed');

    final speech = Uint8List.fromList(
        List.generate(64000, (i) => i % 7 == 0 ? 0x0A : 3));
    expect(identical(HaSpeechToText.withLineBreaks(speech), speech), isTrue);
  });

  test('the wait for Home Assistant grows with the audio, within bounds', () {
    expect(HaSpeechToText.timeoutFor(32000 * 2), const Duration(seconds: 5));
    expect(HaSpeechToText.timeoutFor(0), const Duration(seconds: 4));
    expect(HaSpeechToText.timeoutFor(32000 * 60), const Duration(seconds: 15));
  });

  test('a run report reads back what was written', () {
    final report = SpeechRunReport(
      engine: SpeechEngine.vosk,
      at: DateTime(2026, 12, 11, 14, 30),
      millis: 420,
      audioMillis: 2500,
      fallbackReason: 'no answer in time',
    );
    final back = SpeechRunReport.fromJson(
        jsonDecode(jsonEncode(report.toJson())))!;
    expect(back.engine, SpeechEngine.vosk);
    expect(back.millis, 420);
    expect(back.fallbackReason, 'no answer in time');
  });
}

class SocketishException implements Exception {
  const SocketishException();
}
