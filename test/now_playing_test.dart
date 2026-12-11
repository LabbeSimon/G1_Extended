import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:notification_listener_service/notification_event.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/models/media_session.dart';
import 'package:g1_extended/services/now_playing_service.dart';

/// The glasses' text screen, as the service sees it.
class _Lens implements NowPlayingLens {
  int version = 0;
  bool directions = false;
  final shown = <String>[];
  var closes = 0;

  @override
  int get textVersion => version;

  @override
  bool get directionsUnderWay => directions;

  @override
  bool connected = true;

  bool display = true;

  @override
  Future<bool> displayEnabled() async => display;

  @override
  Future<void> show(String text) async {
    version++;
    shown.add(text);
  }

  @override
  Future<void> close() async => closes++;
}

ServiceNotificationEvent _spotify(String title, String artist,
        {bool removed = false}) =>
    ServiceNotificationEvent(
      id: 7,
      packageName: 'com.spotify.music',
      title: title,
      content: artist,
      onGoing: true,
      hasRemoved: removed,
    );

/// A player's notification is not an alert. These pin the two things that
/// distinguish the two: what a track line looks like, and the fact that a
/// position update says nothing new.
void main() {
  group('Building the line', () {
    test('puts the track over the artist', () {
      expect(NowPlayingService.format('Redbone', 'Childish Gambino'),
          'Redbone\nChildish Gambino');
    });

    test('drops the album a player appends after the artist', () {
      // Spotify writes "Artist • Album"; the album is more than a lens needs.
      expect(NowPlayingService.format('Redbone', 'Childish Gambino • Awaken'),
          'Redbone\nChildish Gambino');
    });

    test('keeps whichever field is there when the other is empty', () {
      expect(NowPlayingService.format('Redbone', ''), 'Redbone');
      expect(NowPlayingService.format('', 'Childish Gambino'),
          'Childish Gambino');
      expect(NowPlayingService.format('  ', null), isNull);
    });

    test('does not repeat a field that says the same thing twice', () {
      expect(NowPlayingService.format('Bonobo', 'bonobo'), 'Bonobo');
    });

    test('survives a player that fills neither field', () {
      expect(NowPlayingService.format(null, null), isNull);
    });

    test('handles a podcast episode, which has no artist at all', () {
      expect(NowPlayingService.format('Episode 412 — The Deep Sea', null),
          'Episode 412 — The Deep Sea');
    });
  });

  group('Knowing which apps to read', () {
    test('the players people actually use are covered', () {
      expect(NowPlayingService.supportedApps, contains('com.spotify.music'));
      expect(NowPlayingService.supportedApps,
          contains('com.google.android.apps.youtube.music'));
      expect(NowPlayingService.supportedApps, contains('deezer.android.app'));
    });

    test('an ordinary app is not treated as a player', () {
      // Being wrong in this direction would swallow a real alert.
      expect(NowPlayingService.supportedApps,
          isNot(contains('com.whatsapp')));
      expect(NowPlayingService.supportedApps,
          isNot(contains('com.google.android.apps.maps')));
    });
  });

  group('On the lens', () {
    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({'experimental_features': true});
    });

    const showFor = Duration(seconds: 8);

    test('a card comes down by itself once read', () {
      fakeAsync((async) {
        final lens = _Lens();
        final service = NowPlayingService.test(lens);
        unawaited(service.handle(_spotify('Redbone', 'Childish Gambino')));
        async.flushMicrotasks();
        expect(lens.shown, hasLength(1));
        async.elapse(showFor);
        expect(lens.closes, 1);
      });
    });

    test('a trip that starts under the card keeps its screen', () {
      fakeAsync((async) {
        final lens = _Lens();
        final service = NowPlayingService.test(lens);
        unawaited(service.handle(_spotify('Redbone', 'Childish Gambino')));
        async.flushMicrotasks();
        lens.directions = true;
        async.elapse(showFor);
        expect(lens.closes, 0, reason: 'its exit would close the directions');
      });
    });

    test('directions take the card down at once, and only once', () {
      fakeAsync((async) {
        final lens = _Lens();
        final service = NowPlayingService.test(lens);
        unawaited(service.handle(_spotify('Redbone', 'Childish Gambino')));
        async.flushMicrotasks();
        unawaited(service.yieldToDirections());
        async.flushMicrotasks();
        expect(lens.closes, 1);
        async.elapse(showFor);
        expect(lens.closes, 1, reason: 'the timed close was called off');
      });
    });

    test('directions leave alone a text the card no longer owns', () {
      fakeAsync((async) {
        final lens = _Lens();
        final service = NowPlayingService.test(lens);
        unawaited(service.handle(_spotify('Redbone', 'Childish Gambino')));
        async.flushMicrotasks();
        lens.version++; // an answer from the assistant
        unawaited(service.yieldToDirections());
        async.elapse(showFor);
        expect(lens.closes, 0);
      });
    });

    test('switched off from the settings screen: no card from then on', () {
      fakeAsync((async) {
        final lens = _Lens();
        final service = NowPlayingService.test(lens,
            now: () => DateTime(2026, 12, 9).add(async.elapsed));
        unawaited(service.handle(_spotify('Redbone', 'Childish Gambino')));
        async.elapse(const Duration(seconds: 10));
        expect(lens.shown, hasLength(1));

        // Written by the interface isolate.
        SharedPreferences.setMockInitialValues({'experimental_features': true, 'now_playing_enabled': false});
        unawaited(service.handle(_spotify('Bonobo', 'Kerala')));
        async.elapse(const Duration(seconds: 10));
        expect(lens.shown, hasLength(1));

        SharedPreferences.setMockInitialValues({'experimental_features': true, 'now_playing_enabled': true});
        unawaited(service.handle(_spotify('Bonobo', 'Kerala')));
        async.elapse(const Duration(seconds: 1));
        expect(lens.shown, hasLength(2), reason: 'and back on');
      });
    });

    test('the player goes away: its card comes down at once', () {
      fakeAsync((async) {
        final lens = _Lens();
        final service = NowPlayingService.test(lens);
        unawaited(service.handle(_spotify('A', 'One')));
        async.elapse(const Duration(seconds: 2));
        unawaited(service.handle(_spotify('A', 'One', removed: true)));
        async.flushMicrotasks();
        expect(lens.closes, 1);
        async.elapse(const Duration(seconds: 10));
        expect(lens.closes, 1);
      });
    });

    test('the player goes away after its card: nothing to close', () {
      fakeAsync((async) {
        final lens = _Lens();
        final service = NowPlayingService.test(lens);
        unawaited(service.handle(_spotify('A', 'One')));
        async.elapse(const Duration(seconds: 2));
        lens.version++; // something else took the lens
        unawaited(service.handle(_spotify('A', 'One', removed: true)));
        async.elapse(const Duration(seconds: 10));
        expect(lens.closes, 0);
      });
    });

    test('glasses away: consumed, not shown, announced once back', () {
      fakeAsync((async) {
        final lens = _Lens()..connected = false;
        final service = NowPlayingService.test(lens);
        bool? consumed;
        service.handle(_spotify('A', 'One')).then((c) => consumed = c);
        async.elapse(const Duration(seconds: 1));
        expect(consumed, isTrue, reason: 'not an alert for the history');
        expect(lens.shown, isEmpty);

        lens.connected = true;
        unawaited(service.handle(_spotify('A', 'One')));
        async.elapse(const Duration(seconds: 1));
        expect(lens.shown, hasLength(1));
      });
    });

    test('display switched off: no card to flash', () {
      fakeAsync((async) {
        final lens = _Lens()..display = false;
        final service = NowPlayingService.test(lens);
        unawaited(service.handle(_spotify('A', 'One')));
        async.elapse(const Duration(seconds: 10));
        expect(lens.shown, isEmpty);
        expect(lens.closes, 0);
      });
    });

    test('a paused player whose notification is no longer ongoing', () {
      fakeAsync((async) {
        final lens = _Lens();
        var playing = true;
        final service = NowPlayingService.test(lens,
            session: (_) async => playing
                ? const MediaSessionInfo(
                    package: 'com.spotify.music', title: 'A', artist: 'One')
                : null);
        final paused = ServiceNotificationEvent(
          id: 7,
          packageName: 'com.spotify.music',
          title: 'A',
          content: 'One',
          onGoing: false,
        );
        bool? consumed;
        service.handle(paused).then((c) => consumed = c);
        async.flushMicrotasks();
        expect(consumed, isTrue, reason: 'still the player, not an alert');

        playing = false; // no session: a recommendation
        service.handle(paused).then((c) => consumed = c);
        async.flushMicrotasks();
        expect(consumed, isFalse);
      });
    });

    test('zapping: the track settled on is announced at the end', () {
      fakeAsync((async) {
        final lens = _Lens();
        final service = NowPlayingService.test(lens,
            now: () => DateTime(2026, 12, 9).add(async.elapsed));
        unawaited(service.handle(_spotify('A', 'One')));
        async.elapse(const Duration(seconds: 1));
        unawaited(service.handle(_spotify('B', 'Two')));
        async.elapse(const Duration(milliseconds: 500));
        unawaited(service.handle(_spotify('C', 'Three')));
        // The player posts C once more, still within the interval.
        unawaited(service.handle(_spotify('C', 'Three')));
        async.elapse(const Duration(milliseconds: 500));
        expect(lens.shown, hasLength(1));

        async.elapse(const Duration(seconds: 2));
        expect(lens.shown, hasLength(2));
        expect(lens.shown.last, startsWith('C'));
        async.elapse(const Duration(seconds: 5));
        expect(lens.shown, hasLength(2));
      });
    });

    test('zapping back to the track shown announces nothing', () {
      fakeAsync((async) {
        final lens = _Lens();
        final service = NowPlayingService.test(lens,
            now: () => DateTime(2026, 12, 9).add(async.elapsed));
        unawaited(service.handle(_spotify('A', 'One')));
        async.elapse(const Duration(seconds: 1));
        unawaited(service.handle(_spotify('B', 'Two')));
        unawaited(service.handle(_spotify('A', 'One')));
        async.elapse(const Duration(seconds: 5));
        expect(lens.shown, hasLength(1));
      });
    });
  });
}
