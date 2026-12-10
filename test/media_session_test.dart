import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/models/media_session.dart';

/// What the native side reports about a player, and which player is the one
/// worth driving when several kept a session.
void main() {
  group('Reading a session', () {
    test('reads what Spotify reports while playing', () {
      final session = MediaSessionInfo.fromMap({
        'package': 'com.spotify.music',
        'title': 'Redbone',
        'artist': 'Childish Gambino',
        'album': 'Awaken, My Love!',
        'durationMs': 327000,
        'positionMs': 83000,
        'state': 3,
        'actions': 0x376,
      })!;

      expect(session.package, 'com.spotify.music');
      expect(session.title, 'Redbone');
      expect(session.artist, 'Childish Gambino');
      expect(session.duration, const Duration(seconds: 327));
      expect(session.position, const Duration(seconds: 83));
      expect(session.playback, MediaPlayback.playing);
      expect(session.isPlaying, isTrue);
    });

    test('a zero duration is a player that did not say, not a song of 0:00',
        () {
      final session = MediaSessionInfo.fromMap({
        'package': 'tv.radio',
        'title': 'Live',
        'durationMs': 0,
        'positionMs': 0,
      })!;
      expect(session.duration, isNull);
      // Position zero is real: the start of the track.
      expect(session.position, Duration.zero);
    });

    test('an unknown position stays unknown', () {
      final session = MediaSessionInfo.fromMap({
        'package': 'p',
        'title': 't',
        'positionMs': -1,
      })!;
      expect(session.position, isNull);
    });

    test('a session before its player said anything', () {
      final session =
          MediaSessionInfo.fromMap({'package': 'com.spotify.music'})!;
      expect(session.hasTrack, isFalse);
      expect(session.playback, MediaPlayback.unknown);
    });

    test('blank fields count as missing', () {
      final session = MediaSessionInfo.fromMap(
          {'package': 'p', 'title': '  ', 'artist': ''})!;
      expect(session.title, isNull);
      expect(session.hasTrack, isFalse);
    });

    test('no package, no session', () {
      expect(MediaSessionInfo.fromMap({'title': 'x'}), isNull);
      expect(MediaSessionInfo.fromMap({'package': ''}), isNull);
    });

    test('Android playback states', () {
      expect(MediaPlayback.fromAndroid(3), MediaPlayback.playing);
      expect(MediaPlayback.fromAndroid(2), MediaPlayback.paused);
      expect(MediaPlayback.fromAndroid(6), MediaPlayback.buffering);
      expect(MediaPlayback.fromAndroid(10), MediaPlayback.buffering);
      expect(MediaPlayback.fromAndroid(1), MediaPlayback.stopped);
      expect(MediaPlayback.fromAndroid(null), MediaPlayback.unknown);
      expect(MediaPlayback.fromAndroid(42), MediaPlayback.unknown);
      // Skipping is on its way to playing; the lens should say so.
      expect(MediaPlayback.buffering.isPlaying, isTrue);
    });
  });

  group('Choosing the player', () {
    const pausedPodcast = MediaSessionInfo(
      package: 'au.com.shiftyjelly.pocketcasts',
      title: 'Episode 412',
      playback: MediaPlayback.paused,
    );
    const playingSpotify = MediaSessionInfo(
      package: 'com.spotify.music',
      title: 'Redbone',
      playback: MediaPlayback.playing,
    );
    const pausedSpotify = MediaSessionInfo(
      package: 'com.spotify.music',
      title: 'Redbone',
      playback: MediaPlayback.paused,
    );
    const empty = MediaSessionInfo(
      package: 'com.example.silent',
      playback: MediaPlayback.playing,
    );

    test('what is playing wins over what Android ranks first', () {
      expect(
        MediaSessionInfo.pick([pausedPodcast, playingSpotify]),
        same(playingSpotify),
      );
    });

    test('with nothing playing, the player that just spoke', () {
      expect(
        MediaSessionInfo.pick([pausedPodcast, pausedSpotify],
            prefer: 'com.spotify.music'),
        same(pausedSpotify),
      );
    });

    test('otherwise Android\'s own order', () {
      expect(MediaSessionInfo.pick([pausedPodcast, pausedSpotify]),
          same(pausedPodcast));
    });

    test('a session with nothing to show is never chosen', () {
      expect(MediaSessionInfo.pick([empty, pausedSpotify]),
          same(pausedSpotify));
      expect(MediaSessionInfo.pick([empty]), isNull);
      expect(MediaSessionInfo.pick([]), isNull);
    });
  });

  group('Commands', () {
    const playing = MediaSessionInfo(
      package: 'com.spotify.music',
      title: 'Redbone',
      playback: MediaPlayback.playing,
    );

    test('play and pause are sent as what they are when the state is known',
        () {
      expect(MediaSessionInfo.wireFor(MediaCommand.playPause, playing),
          'pause');
      expect(
        MediaSessionInfo.wireFor(
            MediaCommand.playPause, playing.expectedAfter(MediaCommand.playPause)),
        'play',
      );
    });

    test('a toggle only when nothing is known', () {
      expect(MediaSessionInfo.wireFor(MediaCommand.playPause, null),
          'playPause');
      expect(
        MediaSessionInfo.wireFor(MediaCommand.playPause,
            const MediaSessionInfo(package: 'p', title: 't')),
        'playPause',
      );
    });

    test('skips and the plain show', () {
      expect(MediaSessionInfo.wireFor(MediaCommand.next, null), 'next');
      expect(MediaSessionInfo.wireFor(MediaCommand.previous, playing),
          'previous');
      expect(MediaSessionInfo.wireFor(MediaCommand.show, playing), isEmpty);
    });

    test('the lens can answer a play or pause before the player does', () {
      final after = playing.expectedAfter(MediaCommand.playPause);
      expect(after.playback, MediaPlayback.paused);
      expect(after.title, 'Redbone');
      // A skip is the player's to tell.
      expect(playing.expectedAfter(MediaCommand.next), same(playing));
    });
  });
}
