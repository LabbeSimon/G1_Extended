import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:g1_extended/services/speech_recognition_service.dart';

void main() {
  const guard = Duration(seconds: 15);

  test('an old guard does not stop the next listen', () {
    fakeAsync((async) {
      var platformStops = 0;
      final phone = PhoneListening(stopPlatform: () async => platformStops++);

      // Q1 listens, and is answered by a tap at 2 s: stopped, nothing said.
      final first = phone.begin(guard: guard);
      Object? firstResult = 'pending';
      first.result.then((r) => firstResult = r);
      async.elapse(const Duration(seconds: 2));
      phone.stop();
      async.flushMicrotasks();
      expect(firstResult, isNull);
      expect(platformStops, 1);

      // Q2 listens from 5 s; Q1's guard would have fired at 15 s.
      async.elapse(const Duration(seconds: 3));
      final second = phone.begin(guard: guard);
      Object? secondResult = 'pending';
      second.result.then((r) => secondResult = r);
      async.elapse(const Duration(seconds: 12));
      expect(platformStops, 1);
      expect(secondResult, 'pending');

      second.heard('oui', isFinal: true);
      async.flushMicrotasks();
      expect(secondResult, 'oui');
    });
  });

  test('a listen replaced by a newer one ends with what it heard', () {
    fakeAsync((async) {
      final phone = PhoneListening(stopPlatform: () async {});
      final first = phone.begin(guard: guard);
      first.heard('ou', isFinal: false);
      Object? result = 'pending';
      first.result.then((r) => result = r);
      phone.begin(guard: guard);
      async.flushMicrotasks();
      expect(result, 'ou');
    });
  });

  test('its own guard ends a listen that never gets a final result', () {
    fakeAsync((async) {
      var platformStops = 0;
      final phone = PhoneListening(stopPlatform: () async => platformStops++);
      final listen = phone.begin(guard: guard);
      Object? result = 'pending';
      listen.result.then((r) => result = r);
      async.elapse(guard);
      expect(result, isNull);
      expect(platformStops, 1);
      expect(phone.current, isNull);
    });
  });

  test('an error or the platform done ends the current listen', () {
    fakeAsync((async) {
      final phone = PhoneListening(stopPlatform: () async {});
      final listen = phone.begin(guard: guard);
      Object? result = 'pending';
      listen.result.then((r) => result = r);
      phone.current?.end();
      async.flushMicrotasks();
      expect(result, isNull);
      // Ending twice is harmless.
      listen.end();
    });
  });
}
