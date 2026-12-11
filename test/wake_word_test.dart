import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/models/g1/glasses_state.dart';
import 'package:g1_extended/services/wake_word_keeper.dart';
import 'package:g1_extended/services/wake_word_service.dart';
import 'package:g1_extended/utils/speech_endpoint.dart';

/// 100 ms of a tone at [amplitude], or of near silence.
Uint8List frame(double amplitude, {int ms = 100}) {
  final samples = 16 * ms;
  final data = ByteData(samples * 2);
  final random = math.Random(1);
  for (var i = 0; i < samples; i++) {
    final noise = (random.nextDouble() - 0.5) * 40;
    final value = amplitude * math.sin(i * 2 * math.pi * 220 / 16000) + noise;
    data.setInt16(i * 2, value.round().clamp(-32768, 32767), Endian.little);
  }
  return data.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('When the wake word listens', () {
    WakeWordPause? pause({
      WakeWordMode mode = WakeWordMode.always,
      bool service = true,
      bool permission = true,
      bool connected = true,
      WearState? wear = WearState.worn,
      bool captions = false,
    }) =>
        wakeWordPause(
          mode: mode,
          microphoneService: service,
          permission: permission,
          connected: connected,
          wear: wear,
          captions: captions,
        );

    test('listens with everything in place', () {
      expect(pause(), isNull);
      expect(pause(mode: WakeWordMode.worn), isNull);
    });

    test('never when off', () {
      expect(pause(mode: WakeWordMode.off), WakeWordPause.off);
    });

    test('not without the microphone service Android requires', () {
      expect(pause(service: false), WakeWordPause.noMicrophoneService);
      expect(pause(permission: false), WakeWordPause.noPermission);
    });

    test('steps aside during live captions', () {
      expect(pause(captions: true), WakeWordPause.captions);
    });

    test('stops when the glasses are disconnected', () {
      expect(pause(connected: false), WakeWordPause.glassesDisconnected);
      expect(pause(mode: WakeWordMode.worn, connected: false),
          WakeWordPause.glassesDisconnected);
    });

    test('in worn mode, not off the head, but a state not read yet is fine',
        () {
      expect(pause(mode: WakeWordMode.worn, wear: WearState.notWorn),
          WakeWordPause.notWorn);
      expect(pause(mode: WakeWordMode.worn, wear: WearState.inCaseLidOpen),
          WakeWordPause.notWorn);
      expect(pause(mode: WakeWordMode.worn, wear: null), isNull);
      expect(pause(wear: WearState.notWorn), isNull,
          reason: 'always means always');
    });
  });

  group('The wake word mode', () {
    test('an install with the old switch on starts in the frugal mode',
        () async {
      SharedPreferences.setMockInitialValues({'wake_word_enabled': true});
      final prefs = await SharedPreferences.getInstance();
      expect(WakeWordMode.from(prefs), WakeWordMode.worn);
    });

    test('off by default, and saved as chosen', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      expect(WakeWordMode.from(prefs), WakeWordMode.off);
      await WakeWordMode.save(prefs, WakeWordMode.always);
      expect(WakeWordMode.from(prefs), WakeWordMode.always);
      expect(prefs.getBool('wake_word_enabled'), isTrue);
    });
  });

  group('Where the question ends', () {
    test('after speech and a pause', () {
      final endpoint = SpeechEndpoint();
      for (var i = 0; i < 5; i++) {
        expect(endpoint.add(frame(0)), EndpointState.listening);
      }
      for (var i = 0; i < 20; i++) {
        expect(endpoint.add(frame(4000)), EndpointState.listening);
      }
      var state = EndpointState.listening;
      var silent = 0;
      while (state == EndpointState.listening) {
        state = endpoint.add(frame(0));
        silent++;
      }
      expect(state, EndpointState.ended);
      expect(silent, 12, reason: '1.2 s of silence');
    });

    test('short pauses between words do not end it', () {
      final endpoint = SpeechEndpoint();
      endpoint.add(frame(0));
      for (var word = 0; word < 6; word++) {
        for (var i = 0; i < 4; i++) {
          expect(endpoint.add(frame(4000)), EndpointState.listening);
        }
        for (var i = 0; i < 3; i++) {
          expect(endpoint.add(frame(0)), EndpointState.listening);
        }
      }
    });

    test('nothing said in time is said so', () {
      final endpoint = SpeechEndpoint();
      var state = EndpointState.listening;
      var frames = 0;
      while (state == EndpointState.listening) {
        state = endpoint.add(frame(0));
        frames++;
      }
      expect(state, EndpointState.nothingSaid);
      expect(frames, 60);
    });

    test('a steady noise is not speech', () {
      final endpoint = SpeechEndpoint();
      var state = EndpointState.listening;
      while (state == EndpointState.listening) {
        state = endpoint.add(frame(1500));
      }
      expect(state, EndpointState.nothingSaid);
    });

    test('someone who never stops is cut at the limit, question kept', () {
      final endpoint = SpeechEndpoint();
      endpoint.add(frame(0));
      var state = EndpointState.listening;
      var frames = 1;
      while (state == EndpointState.listening) {
        // Words and gaps too short to end anything.
        state = endpoint.add(frame(frames.isEven ? 4000 : 0));
        frames++;
      }
      expect(state, EndpointState.ended);
      expect(frames, 150);
    });
  });
}
