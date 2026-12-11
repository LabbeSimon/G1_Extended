import 'dart:async';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:notification_listener_service/notification_event.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/models/g1/navigation.dart';
import 'package:g1_extended/services/glasses_teleprompter.dart';
import 'package:g1_extended/services/native_navigation.dart';
import 'package:g1_extended/services/navigation_capture.dart';
import 'package:g1_extended/services/navigation_log.dart';
import 'package:g1_extended/services/navigation_service.dart';

/// Answers as the glasses do: 0 for open, route and arrival, 1 for exit,
/// and a live heartbeat — unless told otherwise.
class _Link implements TeleprompterLink {
  bool refuse = false;
  bool silentHeartbeat = false;

  /// Every map's last packet answered 1: one packet went missing.
  bool refuseMaps = false;

  /// How long each answer takes: a poor link.
  Duration lag = Duration.zero;
  final List<(GlassSide, int)> sent = [];

  @override
  bool isConnected = true;

  @override
  Future<bool> write(GlassSide side, Uint8List frame) async => isConnected;

  @override
  Future<List<int>?> exchange(
    GlassSide side,
    Uint8List frame, {
    required bool Function(List<int> reply) accept,
    required Duration timeout,
  }) async {
    // The blank maps that follow each start are left out of the record and
    // answered at once: native_navigation_test.dart looks at them.
    final map = frame[4] == NavigationProtocol.smallMapSub ||
        frame[4] == NavigationProtocol.wideMapSub;
    if (frame[0] != NavigationProtocol.command) return null;
    if (map) {
      return [0x0A, 10, 0, frame[3], frame[4], 0, 0, 0, 0, refuseMaps ? 1 : 0];
    }
    sent.add((side, frame[4]));
    if (lag > Duration.zero) await Future.delayed(lag);
    if (frame[4] == NavigationProtocol.heartbeatSub) {
      return silentHeartbeat ? null : [0x0A, 6, 0, frame[3], frame[4], 1];
    }
    final ok = frame[4] == NavigationProtocol.exitSub ? 1 : 0;
    return [0x0A, 6, 0, frame[3], frame[4], refuse ? 0xCA : ok];
  }

  int count(int sub) => sent.where((s) => s.$2 == sub).length;
}

ServiceNotificationEvent _maps(int id, String? title, String? content,
        {bool removed = false}) =>
    ServiceNotificationEvent(
      id: id,
      packageName: 'com.google.android.apps.maps',
      title: title,
      content: content,
      onGoing: true,
      hasRemoved: removed,
    );

/// One trip's worth of stand-ins, on a clock the test moves.
class _Rig {
  _Rig(FakeAsync async, {String? Function()? speed, DateTime Function()? now}) {
    native =
        NativeNavigation(link: link, wearerEvents: events.stream, log: log);
    service = NavigationService.test(
      native: native,
      showText: (line) async {
        textOverScreen.add(native.isOpen);
        // Two packets 300 ms apart, as the text goes out.
        await Future.delayed(textTakes);
        texts.add(line);
        lens.add('text');
      },
      clearText: () async {
        clears++;
        lens.add('clear');
      },
      connected: () => link.isConnected,
      textVersion: () => textVersion,
      applySilence: () async => silence.add(service.isNavigating),
      othersStandAside: () async => stoodAside.add(native.isOpen),
      now: now ?? () => _start.add(async.elapsed),
      speed: speed,
      wearerEvents: events.stream,
      log: log,
    );
  }

  final log = NavigationLog.inMemory();

  static final DateTime _start = DateTime(2026, 12, 9, 8);
  final link = _Link();
  final events = StreamController<int>.broadcast();
  late final NativeNavigation native;
  late final NavigationService service;
  final texts = <String>[];
  Duration textTakes = Duration.zero;

  /// Texts and clears, in the order they reached the lens.
  final lens = <String>[];

  /// For each text sent, whether the navigation screen was still open.
  final textOverScreen = <bool>[];
  var clears = 0;

  /// Moves when something else puts text on the lens.
  var textVersion = 0;

  /// Each time silent mode was put where the app wants it, whether a trip
  /// was under way then.
  final silence = <bool>[];

  /// Each time the track card was asked to stand aside, whether the
  /// navigation screen was open then.
  final stoodAside = <bool>[];

  void post(ServiceNotificationEvent n) => unawaited(service.handle(n));

  void end() => post(_maps(1, null, null, removed: true));
}

/// Formatting is the part worth pinning down: the two notification fields
/// carry different things depending on the app's version and the phone's
/// language, and neither is guaranteed to be there.
void main() {
  String? format(String? title, String? content) =>
      NavigationService.format(title, content);

  test('joins the manoeuvre and the road on two lines', () {
    expect(format('In 200 m turn right', 'Rue de la Paix'),
        'In 200 m turn right\nRue de la Paix');
  });

  test('falls back to whichever field is present', () {
    expect(format('Turn left', null), 'Turn left');
    expect(format(null, 'Rue de Rivoli'), 'Rue de Rivoli');
    expect(format('', 'Rue de Rivoli'), 'Rue de Rivoli');
  });

  test('gives nothing when both fields are empty', () {
    expect(format(null, null), isNull);
    expect(format('', '   '), isNull);
  });

  test('does not repeat a road that appears in both fields', () {
    expect(format('Rue de la Paix', 'Continue on Rue de la Paix'),
        'Continue on Rue de la Paix');
    expect(format('Continue on Rue de la Paix', 'Rue de la Paix'),
        'Continue on Rue de la Paix');
  });

  test('trims the whitespace the notification carries', () {
    expect(format('  Turn right  ', '  Main Street '),
        'Turn right\nMain Street');
  });

  test('recognises the navigation apps it supports', () {
    expect(NavigationService.supportedApps.containsKey(
        'com.google.android.apps.maps'), isTrue);
    expect(NavigationService.supportedApps.containsKey('com.waze'), isTrue);
    expect(NavigationService.supportedApps.containsKey('com.whatsapp'),
        isFalse);
  });

  test('the capture tells arrow pictures apart without keeping them', () {
    expect(NavigationCapture.fingerprint(null), isNull);
    expect(NavigationCapture.fingerprint([]), isNull);
    // FNV-1a of "a".
    expect(NavigationCapture.fingerprint('a'.codeUnits), '1 bytes, e40c292c');
    expect(NavigationCapture.fingerprint([1, 2, 3]),
        isNot(NavigationCapture.fingerprint([3, 2, 1])));
  });

  group('A trip', () {
    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({'experimental_features': true});
    });

    const start = NavigationProtocol.startSub;
    const route = NavigationProtocol.routeSub;
    const exit = NavigationProtocol.exitSub;

    test('opens on guidance, ignores other notifications, closes on removal',
        () {
      fakeAsync((async) {
        final rig = _Rig(async);
        rig.post(_maps(1, '200 m', 'Tournez à droite vers Rue X'));
        async.flushMicrotasks();
        expect(rig.link.sent, [
          (GlassSide.left, start),
          (GlassSide.right, start),
          (GlassSide.left, route),
          (GlassSide.right, route),
        ]);
        expect(rig.service.isNavigating, isTrue);

        // Location sharing, from the same app, while guiding.
        rig.post(_maps(2, 'Partage de position', 'Marie voit votre position'));
        async.elapse(const Duration(seconds: 3));
        expect(rig.link.count(route), 2);
        rig.post(_maps(2, 'Partage de position', null, removed: true));
        async.flushMicrotasks();
        expect(rig.service.isNavigating, isTrue);

        rig.end();
        async.flushMicrotasks();
        expect(rig.service.isNavigating, isFalse);
        expect(rig.native.isOpen, isFalse);
        expect(rig.link.sent.last, (GlassSide.right, exit));
        expect(rig.texts, isEmpty);
      });
    });

    test('a notification that is not guidance does not start a trip', () {
      fakeAsync((async) {
        final rig = _Rig(async);
        rig.post(_maps(2, 'Partage de position', 'Marie voit votre position'));
        async.elapse(const Duration(seconds: 2));
        expect(rig.service.isNavigating, isFalse);
        expect(rig.link.sent, isEmpty);
      });
    });

    test('updates closer than a second wait, and the latest one is sent', () {
      fakeAsync((async) {
        final rig = _Rig(async);
        rig.post(_maps(1, '200 m', 'Rue X'));
        async.elapse(const Duration(milliseconds: 200));
        rig.post(_maps(1, '180 m', 'Rue X'));
        rig.post(_maps(1, '160 m', 'Rue X'));
        async.flushMicrotasks();
        expect(rig.link.count(route), 2, reason: 'only the first so far');

        async.elapse(const Duration(seconds: 1));
        expect(rig.link.count(route), 4, reason: 'then the latest, once');
        async.elapse(const Duration(seconds: 3));
        expect(rig.link.count(route), 4, reason: 'nothing new to send');
        expect(rig.link.count(start), 2);
        rig.end();
        async.flushMicrotasks();
      });
    });

    test('a changing speed is sent every second, not every other one', () {
      fakeAsync((async) {
        var kmh = 0;
        // A clock that reads the ticks a few milliseconds apart, as a real
        // timer fires them.
        var reads = 0;
        final rig = _Rig(async,
            speed: () => '${kmh++} km/h',
            now: () => _Rig._start.add(async.elapsed -
                Duration(milliseconds: (reads++).isOdd ? 20 : 0)));
        rig.post(_maps(1, '2 km', 'Rue X'));
        async.elapse(const Duration(seconds: 5, milliseconds: 100));
        expect(rig.link.count(route), greaterThanOrEqualTo(2 * 5));
        rig.end();
        async.flushMicrotasks();
      });
    });

    test('glasses away at the start: shown when they are back', () {
      fakeAsync((async) {
        final rig = _Rig(async);
        rig.link.isConnected = false;
        rig.post(_maps(1, '200 m', 'Rue X'));
        async.elapse(const Duration(seconds: 2));
        expect(rig.link.sent, isEmpty);
        expect(rig.service.isNavigating, isTrue);

        rig.link.isConnected = true;
        async.elapse(const Duration(seconds: 1));
        expect(rig.link.count(start), 2);
        expect(rig.link.count(route), 2);
        rig.end();
        async.flushMicrotasks();
      });
    });

    test('a disconnection reopens the screen once the glasses are back', () {
      fakeAsync((async) {
        final rig = _Rig(async);
        rig.post(_maps(1, '200 m', 'Rue X'));
        async.flushMicrotasks();
        expect(rig.native.isOpen, isTrue);

        rig.link.isConnected = false;
        async.elapse(const Duration(seconds: 2));
        expect(rig.native.isOpen, isFalse);

        rig.link.isConnected = true;
        async.elapse(const Duration(seconds: 2));
        expect(rig.native.isOpen, isTrue);
        expect(rig.link.count(start), 4);
        rig.end();
        async.flushMicrotasks();
      });
    });

    test('a trip that ends while the glasses are away still ends', () {
      fakeAsync((async) {
        final rig = _Rig(async);
        rig.link.isConnected = false;
        rig.post(_maps(1, '200 m', 'Rue X'));
        async.flushMicrotasks();
        rig.end();
        async.flushMicrotasks();
        expect(rig.service.isNavigating, isFalse);
        rig.link.isConnected = true;
        async.elapse(const Duration(seconds: 3));
        expect(rig.link.sent, isEmpty);
      });
    });

    test('dismissed by the wearer: quiet until the next manoeuvre', () {
      fakeAsync((async) {
        final rig = _Rig(async);
        rig.post(_maps(1, '200 m', 'Tournez à droite vers Rue X'));
        async.flushMicrotasks();
        rig.events.add(0x00); // double tap
        async.flushMicrotasks();
        expect(rig.native.isOpen, isFalse);

        rig.post(_maps(1, '100 m', 'Tournez à droite vers Rue X'));
        async.elapse(const Duration(seconds: 3));
        expect(rig.link.count(start), 2, reason: 'same turn, still quiet');

        rig.post(_maps(1, '400 m', 'Tournez à gauche vers Rue Y'));
        async.elapse(const Duration(seconds: 1));
        expect(rig.link.count(start), 4, reason: 'a new turn');
        expect(rig.native.isOpen, isTrue);
        rig.end();
        async.flushMicrotasks();
      });
    });

    test('a silent heartbeat for twenty seconds reopens the screen', () {
      fakeAsync((async) {
        final rig = _Rig(async);
        rig.link.silentHeartbeat = true;
        rig.post(_maps(1, '2 km', 'Rue X'));
        async.elapse(const Duration(seconds: 20));
        expect(rig.link.count(start), 2);
        async.elapse(const Duration(seconds: 3));
        expect(rig.link.count(start), 4);
        rig.end();
        async.flushMicrotasks();
      });
    });

    test('refused by the glasses: text instead, cleared at the end', () {
      fakeAsync((async) {
        final rig = _Rig(async);
        rig.link.refuse = true;
        rig.post(_maps(1, '200 m', 'Tournez à droite vers Rue X'));
        async.elapse(const Duration(seconds: 1));
        expect(rig.texts, ['200 m\nTournez à droite vers Rue X']);
        final tries = rig.link.sent.length;

        rig.post(_maps(1, '150 m', 'Tournez à droite vers Rue X'));
        async.elapse(const Duration(seconds: 3));
        expect(rig.link.sent.length, tries,
            reason: 'no new attempt at the screen for a minute');
        expect(rig.texts, hasLength(2));

        rig.end();
        async.flushMicrotasks();
        expect(rig.clears, 1);
      });
    });

    // The glasses opened the screen but never got its maps whole: it stayed
    // on "your route is being generated". It is closed, the directions go
    // to text under a line saying why, and the screen is not tried again
    // for five minutes.
    test('maps that never get across: text with the reason, screen later',
        () {
      fakeAsync((async) {
        final rig = _Rig(async);
        rig.link.refuseMaps = true;
        rig.post(_maps(1, '200 m', 'Tournez à droite vers Rue X'));
        async.elapse(const Duration(seconds: 30));
        expect(rig.native.isOpen, isFalse);
        expect(rig.link.count(NavigationProtocol.exitSub), 2);
        expect(rig.texts, [
          '${LensText.navigationAsText.text}\n200 m\nTournez à droite vers Rue X'
        ]);
        expect(rig.log.entries.map((e) => e['what']),
            containsAll(['open', 'maps not taken', 'closed', 'text instead']));
        final starts = rig.link.count(NavigationProtocol.startSub);

        rig.post(_maps(1, '150 m', 'Tournez à droite vers Rue X'));
        async.elapse(const Duration(minutes: 2));
        expect(rig.link.count(NavigationProtocol.startSub), starts,
            reason: 'not tried again after a minute, as after a refusal');
        expect(rig.texts.last, startsWith(LensText.navigationAsText.text));

        rig.link.refuseMaps = false;
        async.elapse(const Duration(minutes: 3, seconds: 5));
        rig.post(_maps(1, '100 m', 'Tournez à droite vers Rue X'));
        async.elapse(const Duration(seconds: 5));
        expect(rig.link.count(NavigationProtocol.startSub), starts + 2);
        expect(rig.native.isOpen, isTrue);

        rig.end();
        async.flushMicrotasks();
      });
    });

    test('notifications go into the log, a new distance alone does not', () {
      fakeAsync((async) {
        final rig = _Rig(async);
        rig.post(_maps(2, 'Partage de position', 'Marie voit votre position'));
        rig.post(_maps(1, '200 m', 'Tournez à droite vers Rue X'));
        rig.post(_maps(1, '180 m', 'Tournez à droite vers Rue X'));
        rig.post(_maps(1, '50 m', 'Tournez à gauche vers Rue Y'));
        async.elapse(const Duration(seconds: 3));
        final read = rig.log.entries
            .where((e) => e['type'] == 'notification')
            .map((e) => '${e['verdict']} ${e['distance']}')
            .toList();
        expect(read, [
          'not guidance, no trip ',
          'guidance 200 m',
          'guidance 50 m',
        ]);
        rig.end();
        async.flushMicrotasks();
      });
    });

    test('switched off from the settings screen: the trip ends soon after', () {
      fakeAsync((async) {
        final rig = _Rig(async);
        rig.post(_maps(1, '200 m', 'Rue X'));
        async.flushMicrotasks();
        expect(rig.native.isOpen, isTrue);

        // Written by the other isolate.
        SharedPreferences.setMockInitialValues({'experimental_features': true, 'navigation_enabled': false});
        rig.post(_maps(1, '190 m', 'Rue X'));
        async.elapse(const Duration(seconds: 1));
        expect(rig.service.isNavigating, isTrue, reason: 'not read again yet');

        async.elapse(NavigationService.settingsFreshFor);
        rig.post(_maps(1, '100 m', 'Rue X'));
        async.flushMicrotasks();
        expect(rig.service.isNavigating, isFalse);
        expect(rig.native.isOpen, isFalse);
      });
    });

    test('switched to text mid-trip: the screen closes before the text', () {
      fakeAsync((async) {
        final rig = _Rig(async);
        rig.post(_maps(1, '200 m', 'Tournez à droite vers Rue X'));
        async.flushMicrotasks();
        expect(rig.native.isOpen, isTrue);

        // Written by the other isolate, read at the next reload.
        SharedPreferences.setMockInitialValues({'experimental_features': true, 'navigation_native': false});
        async.elapse(NavigationService.settingsFreshFor);
        rig.post(_maps(1, '150 m', 'Tournez à droite vers Rue X'));
        async.elapse(const Duration(seconds: 1));
        expect(rig.texts, hasLength(1));
        expect(rig.textOverScreen, [false]);
        expect(rig.link.count(exit), 2);

        final beats = rig.link.count(NavigationProtocol.heartbeatSub);
        async.elapse(const Duration(seconds: 5));
        expect(rig.link.count(NavigationProtocol.heartbeatSub), beats,
            reason: 'no heartbeat for a screen that is closed');
        rig.end();
        async.flushMicrotasks();
      });
    });

    test('a recalculation keeps the screen rather than sending text', () {
      fakeAsync((async) {
        final rig = _Rig(async);
        rig.post(_maps(1, '200 m', 'Tournez à droite vers Rue X'));
        async.elapse(const Duration(seconds: 1));
        rig.post(_maps(1, "Recalcul de l'itinéraire…", null));
        async.elapse(const Duration(seconds: 2));
        expect(rig.texts, isEmpty);
        expect(rig.native.isOpen, isTrue);
        expect(rig.link.count(route), 4);
        expect(rig.link.count(exit), 0);
        rig.end();
        async.flushMicrotasks();
      });
    });

    test('text from elsewhere took the lens: the screen is let go', () {
      fakeAsync((async) {
        final rig = _Rig(async);
        rig.post(_maps(1, '200 m', 'Tournez à droite vers Rue X'));
        async.flushMicrotasks();
        expect(rig.native.isOpen, isTrue);

        rig.textVersion++; // an answer from the assistant, say
        async.elapse(const Duration(seconds: 1));
        expect(rig.native.isOpen, isFalse);
        expect(rig.link.count(exit), 2);
        final beats = rig.link.count(NavigationProtocol.heartbeatSub);

        rig.post(_maps(1, '100 m', 'Tournez à droite vers Rue X'));
        async.elapse(const Duration(seconds: 3));
        expect(rig.link.count(start), 2, reason: 'same turn: left alone');
        expect(rig.link.count(NavigationProtocol.heartbeatSub), beats);

        rig.post(_maps(1, '400 m', 'Tournez à gauche vers Rue Y'));
        async.elapse(const Duration(seconds: 1));
        expect(rig.link.count(start), 4, reason: 'the next turn');
        rig.end();
        async.flushMicrotasks();
      });
    });

    test('a trip that ends while its screen is opening leaves it closed', () {
      fakeAsync((async) {
        final rig = _Rig(async);
        rig.link.lag = const Duration(milliseconds: 500);
        rig.post(_maps(1, '200 m', 'Rue X'));
        async.elapse(const Duration(milliseconds: 200));
        expect(rig.native.isOpen, isFalse, reason: 'still opening');

        rig.end();
        async.elapse(const Duration(seconds: 10));
        expect(rig.service.isNavigating, isFalse);
        expect(rig.native.isOpen, isFalse);
        expect(rig.link.sent.last.$2, exit);
        final sent = rig.link.sent.length;
        async.elapse(const Duration(seconds: 5));
        expect(rig.link.sent.length, sent, reason: 'no heartbeat left over');
      });
    });

    test('a trip that ends while its text is on its way clears it after', () {
      fakeAsync((async) {
        SharedPreferences.setMockInitialValues({'experimental_features': true, 'navigation_native': false});
        final rig = _Rig(async);
        rig.textTakes = const Duration(milliseconds: 600);
        rig.post(_maps(1, '200 m', 'Rue X'));
        async.elapse(const Duration(milliseconds: 100));
        rig.end();
        async.elapse(const Duration(seconds: 2));
        expect(rig.lens, ['text', 'clear']);
      });
    });

    test('silent mode is lifted once for the trip and put back after', () {
      fakeAsync((async) {
        final rig = _Rig(async);
        rig.post(_maps(1, '200 m', 'Rue X'));
        async.flushMicrotasks();
        expect(rig.silence, [true], reason: 'before the screen opens');
        expect(rig.stoodAside, [false], reason: 'the card went first');
        expect(rig.link.count(start), 2);

        rig.post(_maps(1, '100 m', 'Rue X'));
        async.elapse(const Duration(seconds: 3));
        expect(rig.silence, [true], reason: 'once per trip');
        expect(rig.stoodAside, hasLength(1));

        rig.end();
        async.flushMicrotasks();
        expect(rig.silence, [true, false]);
      });
    });

    test('a trip never shown does not touch silent mode', () {
      fakeAsync((async) {
        final rig = _Rig(async);
        rig.link.isConnected = false;
        rig.post(_maps(1, '200 m', 'Rue X'));
        async.elapse(const Duration(seconds: 2));
        rig.end();
        async.flushMicrotasks();
        expect(rig.silence, isEmpty);
      });
    });

    test('text dismissed by a double tap: quiet until the next manoeuvre',
        () {
      fakeAsync((async) {
        SharedPreferences.setMockInitialValues({'experimental_features': true, 'navigation_native': false});
        final rig = _Rig(async);
        rig.post(_maps(1, '200 m', 'Tournez à droite vers Rue X'));
        async.elapse(const Duration(seconds: 1));
        expect(rig.texts, hasLength(1));
        rig.events.add(0x00);
        async.flushMicrotasks();

        rig.post(_maps(1, '100 m', 'Tournez à droite vers Rue X'));
        async.elapse(const Duration(seconds: 3));
        expect(rig.texts, hasLength(1), reason: 'same turn, still quiet');

        rig.post(_maps(1, '400 m', 'Tournez à gauche vers Rue Y'));
        async.elapse(const Duration(seconds: 1));
        expect(rig.texts, hasLength(2));
        rig.end();
        async.flushMicrotasks();
      });
    });

    test('text is drawn again once the glasses are back', () {
      fakeAsync((async) {
        SharedPreferences.setMockInitialValues({'experimental_features': true, 'navigation_native': false});
        final rig = _Rig(async);
        rig.post(_maps(1, '200 m', 'Rue X'));
        async.elapse(const Duration(seconds: 1));
        expect(rig.texts, hasLength(1));
        rig.link.isConnected = false;
        async.elapse(const Duration(seconds: 2));
        rig.link.isConnected = true;
        async.elapse(const Duration(seconds: 2));
        expect(rig.texts, hasLength(2));
        rig.end();
        async.flushMicrotasks();
      });
    });

    test('a removal right behind an update is not undone by it', () {
      fakeAsync((async) {
        final rig = _Rig(async);
        rig.post(_maps(1, '200 m', 'Rue X'));
        async.flushMicrotasks();
        // The next update reads the settings again, and waits for it.
        async.elapse(NavigationService.settingsFreshFor);
        rig.post(_maps(1, '150 m', 'Rue X'));
        rig.end();
        async.elapse(const Duration(seconds: 2));
        expect(rig.service.isNavigating, isFalse);
        expect(rig.native.isOpen, isFalse);
      });
    });

    test('arrival is announced, and the screen closes a moment after', () {
      fakeAsync((async) {
        final rig = _Rig(async);
        rig.post(_maps(1, '20 m', 'Rue X'));
        async.elapse(const Duration(seconds: 1));
        rig.post(_maps(1, 'Vous êtes arrivé', '12 Rue X'));
        async.elapse(const Duration(seconds: 1));
        expect(rig.link.count(NavigationProtocol.arriveSub), 2);

        rig.end();
        async.flushMicrotasks();
        expect(rig.native.isOpen, isTrue, reason: 'still reading it');
        async.elapse(NavigationService.arrivalHold);
        expect(rig.native.isOpen, isFalse);
        expect(rig.service.isNavigating, isFalse);
      });
    });
  });
}
