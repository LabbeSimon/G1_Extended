import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:notification_listener_service/notification_event.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/models/media_session.dart';
import 'package:g1_extended/services/now_playing_service.dart';

/// The status line in whichever language the service loaded.
String _on(LensText state) =>
    LensText.playbackOn.fill({'state': state.text, 'source': 'Spotify'});

/// The glasses' text screen, as the service sees it.
class _Lens implements NowPlayingLens {
  int version = 0;
  bool directions = false;
  final shown = <String>[];
  final still = <bool>[];
  var closes = 0;

  @override
  int contentVersion = 0;

  @override
  Duration quietFor = const Duration(minutes: 1);

  @override
  bool othersHolding = false;

  /// Something else drew on the lens: a notification, an answer.
  void other() {
    version++;
    contentVersion++;
    quietFor = Duration.zero;
  }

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
  Future<void> show(String text, {bool still = false}) async {
    version++;
    contentVersion++;
    shown.add(text);
    this.still.add(still);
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

  group('On the lens for 8 s', () {
    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({'experimental_features': true, 'now_playing_keep': false});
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
        SharedPreferences.setMockInitialValues(
            {'experimental_features': true, 'now_playing_enabled': false, 'now_playing_keep': false});
        unawaited(service.handle(_spotify('Bonobo', 'Kerala')));
        async.elapse(const Duration(seconds: 10));
        expect(lens.shown, hasLength(1));

        SharedPreferences.setMockInitialValues(
            {'experimental_features': true, 'now_playing_enabled': true, 'now_playing_keep': false});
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

  group('Kept on the lens while playing', () {
    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({'experimental_features': true});
    });

    const every = NowPlayingService.refreshEvery;

    MediaSessionInfo spotify(
      String title, {
      MediaPlayback playback = MediaPlayback.playing,
      Duration position = const Duration(seconds: 30),
    }) =>
        MediaSessionInfo(
          package: 'com.spotify.music',
          title: title,
          artist: 'One',
          duration: const Duration(minutes: 3),
          position: position,
          playback: playback,
        );

    ServiceNotificationEvent paused(String title) => ServiceNotificationEvent(
          id: 7,
          packageName: 'com.spotify.music',
          title: title,
          content: 'One',
          onGoing: false,
        );

    test('by default, sent still, and nothing closes it while it plays', () {
      fakeAsync((async) {
        final lens = _Lens();
        final service = NowPlayingService.test(lens,
            session: (_) async => spotify('A'));
        unawaited(service.handle(_spotify('A', 'One')));
        async.flushMicrotasks();
        expect(lens.shown, hasLength(1));
        expect(lens.still, [true]);
        expect(lens.shown.single.split('\n'), [
          'A',
          'One',
          allOf(startsWith('0:30 '), endsWith(' 3:00')),
          _on(LensText.playing),
        ]);

        async.elapse(const Duration(minutes: 5));
        expect(lens.closes, 0);
        expect(lens.shown, hasLength(1),
            reason: 'the same card is not drawn again');
        unawaited(service.reset());
      });
    });

    test('the progress is redrawn at the next refresh once it moved', () {
      fakeAsync((async) {
        final lens = _Lens();
        var position = const Duration(seconds: 30);
        final service = NowPlayingService.test(lens,
            session: (_) async => spotify('A', position: position));
        unawaited(service.handle(_spotify('A', 'One')));
        async.flushMicrotasks();

        position = const Duration(seconds: 45);
        async.elapse(every);
        expect(lens.shown, hasLength(2));
        expect(lens.shown.last, contains('0:45 '));
        expect(lens.still.last, isTrue);
        unawaited(service.reset());
      });
    });

    test('a pause redraws it at once, and takes it down 30 s later', () {
      fakeAsync((async) {
        final lens = _Lens();
        var session = spotify('A');
        final service = NowPlayingService.test(lens,
            now: () => DateTime(2026, 12, 11).add(async.elapsed),
            session: (_) async => session);
        unawaited(service.handle(_spotify('A', 'One')));
        async.elapse(const Duration(seconds: 5));

        session = spotify('A', playback: MediaPlayback.paused);
        unawaited(service.handle(paused('A')));
        async.flushMicrotasks();
        expect(lens.shown, hasLength(2));
        expect(lens.shown.last, endsWith(_on(LensText.paused)));

        // The player rewrites its notification: nothing new to say.
        unawaited(service.handle(paused('A')));
        async.elapse(NowPlayingService.pausedFor - const Duration(seconds: 1));
        expect(lens.shown, hasLength(2));
        expect(lens.closes, 0);
        async.elapse(const Duration(seconds: 2));
        expect(lens.closes, 1);

        // Played again: back on the lens.
        session = spotify('A');
        unawaited(service.handle(_spotify('A', 'One')));
        async.flushMicrotasks();
        expect(lens.shown, hasLength(3));
        expect(lens.shown.last, endsWith(_on(LensText.playing)));
        unawaited(service.reset());
      });
    });

    test('a new track redraws it at once', () {
      fakeAsync((async) {
        final lens = _Lens();
        var session = spotify('A');
        final service = NowPlayingService.test(lens,
            now: () => DateTime(2026, 12, 11).add(async.elapsed),
            session: (_) async => session);
        unawaited(service.handle(_spotify('A', 'One')));
        async.elapse(const Duration(seconds: 5));
        session = spotify('B');
        unawaited(service.handle(_spotify('B', 'One')));
        async.flushMicrotasks();
        expect(lens.shown, hasLength(2));
        expect(lens.shown.last, startsWith('B\n'));
        expect(lens.closes, 0);
        unawaited(service.reset());
      });
    });

    test('a double tap closes it until the next track', () {
      fakeAsync((async) {
        final lens = _Lens();
        var session = spotify('A');
        final service = NowPlayingService.test(lens,
            now: () => DateTime(2026, 12, 11).add(async.elapsed),
            session: (_) async => session);
        unawaited(service.handle(_spotify('A', 'One')));
        async.elapse(const Duration(seconds: 5));

        // F5 00 on the card: the glasses closed it themselves.
        unawaited(service.handleGesture(GlassSide.right, 0x00));
        async.flushMicrotasks();
        expect(service.cardOnLens, isFalse);
        session = spotify('A', position: const Duration(minutes: 1));
        unawaited(service.handle(_spotify('A', 'One')));
        async.elapse(const Duration(minutes: 1));
        expect(lens.shown, hasLength(1), reason: 'not back, not refreshed');
        expect(lens.closes, 0, reason: 'nothing left to close');

        session = spotify('B');
        unawaited(service.handle(_spotify('B', 'One')));
        async.flushMicrotasks();
        expect(lens.shown, hasLength(2));
        unawaited(service.reset());
      });
    });

    test('steps aside for anything else, back once the lens is quiet', () {
      fakeAsync((async) {
        final lens = _Lens();
        final service = NowPlayingService.test(lens,
            session: (_) async => spotify('A'));
        unawaited(service.handle(_spotify('A', 'One')));
        async.flushMicrotasks();

        lens.other(); // a notification, an answer
        expect(service.cardOnLens, isFalse);
        async.elapse(every);
        expect(lens.shown, hasLength(1), reason: 'never over it');
        expect(lens.closes, 0, reason: 'and never closing it');

        // A question waits for its answer without sending anything.
        lens
          ..quietFor = const Duration(minutes: 1)
          ..othersHolding = true;
        async.elapse(every);
        expect(lens.shown, hasLength(1));

        lens.othersHolding = false;
        async.elapse(every);
        expect(lens.shown, hasLength(2));
        expect(lens.still.last, isTrue);
        expect(service.cardOnLens, isTrue);
        unawaited(service.reset());
      });
    });

    test('never over directions, back after the trip', () {
      fakeAsync((async) {
        final lens = _Lens();
        final service = NowPlayingService.test(lens,
            session: (_) async => spotify('A'));
        unawaited(service.handle(_spotify('A', 'One')));
        async.flushMicrotasks();

        lens.directions = true;
        unawaited(service.yieldToDirections());
        async.flushMicrotasks();
        expect(lens.closes, 1);
        async.elapse(const Duration(minutes: 2));
        expect(lens.shown, hasLength(1));
        expect(lens.closes, 1, reason: 'the navigation screen is left alone');

        lens.directions = false;
        async.elapse(every);
        expect(lens.shown, hasLength(2));
        unawaited(service.reset());
      });
    });

    test('the player stops: the card comes down', () {
      fakeAsync((async) {
        final lens = _Lens();
        var session = spotify('A');
        final service = NowPlayingService.test(lens,
            session: (_) async => session);
        unawaited(service.handle(_spotify('A', 'One')));
        async.flushMicrotasks();
        session = spotify('A', playback: MediaPlayback.stopped);
        async.elapse(every);
        expect(lens.closes, 1);
        expect(service.isKept, isFalse);
      });
    });

    test('switched to 8 s: the kept card comes down at the next refresh', () {
      fakeAsync((async) {
        final lens = _Lens();
        final service = NowPlayingService.test(lens,
            session: (_) async => spotify('A'));
        unawaited(service.handle(_spotify('A', 'One')));
        async.flushMicrotasks();
        SharedPreferences.setMockInitialValues(
            {'experimental_features': true, 'now_playing_keep': false});
        async.elapse(every);
        expect(lens.closes, 1);
        expect(service.isKept, isFalse);
      });
    });

    test('without a readable session, shown for 8 s as before', () {
      fakeAsync((async) {
        final lens = _Lens();
        final service = NowPlayingService.test(lens);
        unawaited(service.handle(_spotify('Redbone', 'Childish Gambino')));
        async.flushMicrotasks();
        expect(lens.still, [false]);
        expect(lens.shown.single.split('\n'),
            ['Redbone', 'Childish Gambino', _on(LensText.playing)]);
        async.elapse(NowPlayingService.showFor);
        expect(lens.closes, 1);
        expect(service.isKept, isFalse);
      });
    });
  });
}
