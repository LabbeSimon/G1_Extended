import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/models/g1/text.dart';
import 'package:g1_extended/models/media_session.dart';
import 'package:g1_extended/models/now_playing_card.dart';
import 'package:g1_extended/services/lens_emulator.dart';

/// The card has one page of five lines of about forty characters, and every
/// part of it has to stay inside that whatever a player reports.
void main() {
  const redbone = MediaSessionInfo(
    package: 'com.spotify.music',
    title: 'Redbone',
    artist: 'Childish Gambino',
    duration: Duration(minutes: 5, seconds: 27),
    position: Duration(minutes: 1, seconds: 23),
    playback: MediaPlayback.paused,
  );

  void expectFits(List<String> lines, int width) {
    expect(lines.length, lessThanOrEqualTo(NowPlayingCard.maxLines));
    for (final line in lines) {
      expect(line.length, lessThanOrEqualTo(width), reason: '"$line"');
    }
  }

  group('The card', () {
    test('title, artist, where in the track, and the state', () {
      final lines =
          NowPlayingCard.lines(redbone, width: 40, source: 'Spotify');
      expect(lines, [
        'Redbone',
        'Childish Gambino',
        startsWith('1:23 '),
        'Paused on Spotify',
      ]);
      expect(lines[2], endsWith(' 5:27'));
      expect(lines[2].length, 40, reason: 'the bar spans the line');
      expectFits(lines, 40);
    });

    test('a long title takes two lines and says it was cut', () {
      const long = MediaSessionInfo(
        package: 'p',
        title: 'Symphony No. 9 in D minor, Op. 125 "Choral": IV. Presto - '
            'Allegro assai - Allegro ma non tanto',
        artist: 'Wiener Philharmoniker, Leonard Bernstein, Gwyneth Jones',
        duration: Duration(minutes: 24, seconds: 50),
        position: Duration(minutes: 3),
        playback: MediaPlayback.playing,
      );
      final lines = NowPlayingCard.lines(long, width: 40, source: 'Spotify');
      expect(lines, hasLength(5));
      expect(lines[1], endsWith('...'));
      expect(lines[2], endsWith('...'), reason: 'artist clipped too');
      expectFits(lines, 40);
    });

    test('stays inside a narrower lens', () {
      for (final width in [20, 25, 40]) {
        const long = MediaSessionInfo(
          package: 'p',
          title: 'A title with quite a few words in it, more than fit',
          artist: 'Someone with a very long name indeed',
          duration: Duration(hours: 1, minutes: 2, seconds: 7),
          position: Duration(minutes: 3, seconds: 12),
          playback: MediaPlayback.playing,
        );
        expectFits(
            NowPlayingCard.lines(long, width: width, source: 'Pocket Casts'),
            width);
      }
    });

    test('a word longer than the lens is cut rather than overflowing', () {
      final lines = NowPlayingCard.lines(
        const MediaSessionInfo(
            package: 'p', title: 'Supercalifragilisticexpialidocious!!!!!!!!'),
        width: 20,
      );
      expectFits(lines, 20);
    });

    test('a podcast with no artist and a stream with no duration', () {
      final lines = NowPlayingCard.lines(
        const MediaSessionInfo(
          package: 'p',
          title: 'Live radio',
          position: Duration(minutes: 12),
          playback: MediaPlayback.playing,
        ),
        width: 40,
        source: 'VLC',
      );
      expect(lines, ['Live radio', 'Playing on VLC']);
    });

    test('an artist that repeats the title is said once', () {
      final lines = NowPlayingCard.lines(
        const MediaSessionInfo(package: 'p', title: 'Bonobo', artist: 'bonobo'),
        width: 40,
      );
      expect(lines, ['Bonobo']);
    });

    test('nothing to show, no card', () {
      expect(
          NowPlayingCard.build(const MediaSessionInfo(package: 'p'), width: 40),
          isNull);
    });

    test('a state the player did not report is left out', () {
      expect(NowPlayingCard.statusLine(MediaPlayback.unknown, 'Spotify'),
          'Spotify');
      expect(NowPlayingCard.statusLine(MediaPlayback.unknown, null), isNull);
      expect(NowPlayingCard.statusLine(MediaPlayback.buffering, null),
          'Playing');
    });
  });

  group('The progress bar', () {
    test('the marker moves, the bar does not change length', () {
      const duration = Duration(minutes: 4);
      final start =
          NowPlayingCard.progressLine(Duration.zero, duration, 40)!;
      final middle =
          NowPlayingCard.progressLine(const Duration(minutes: 2), duration, 40)!;
      final end = NowPlayingCard.progressLine(duration, duration, 40)!;

      expect(start, startsWith('0:00 o-'));
      expect(end, endsWith('-o 4:00'));
      expect('o'.allMatches(middle), hasLength(1));
      expect(start.length, middle.length);
      expect(middle.length, end.length);
    });

    test('a position past the end is held at the end', () {
      final line = NowPlayingCard.progressLine(
          const Duration(minutes: 9), const Duration(minutes: 4), 40)!;
      expect(line, endsWith('-o 4:00'));
      expect(line, startsWith('4:00 '));
    });

    test('too narrow for a bar, the times alone', () {
      expect(
        NowPlayingCard.progressLine(const Duration(seconds: 83),
            const Duration(seconds: 327), 14),
        '1:23 / 5:27',
      );
    });

    test('no duration or no position, no bar', () {
      expect(NowPlayingCard.progressLine(null, const Duration(minutes: 3), 40),
          isNull);
      expect(NowPlayingCard.progressLine(Duration.zero, null, 40), isNull);
      expect(
          NowPlayingCard.progressLine(Duration.zero, Duration.zero, 40), isNull);
    });

    test('times past an hour keep both ends in the same shape', () {
      const hour = Duration(hours: 1, minutes: 2, seconds: 7);
      expect(NowPlayingCard.formatTime(const Duration(minutes: 3, seconds: 12),
          longest: hour), '0:03:12');
      expect(NowPlayingCard.formatTime(hour), '1:02:07');
      expect(NowPlayingCard.formatTime(const Duration(seconds: 7)), '0:07');
    });
  });

  group('On the lens', () {
    test('the card arrives as laid out, on one page', () {
      final card = NowPlayingCard.build(redbone, width: 40, source: 'Spotify')!;
      final emulator = LensEmulator();
      for (final packet
          in TextMessage(card, preformatted: true).constructSendText()) {
        emulator.consume(packet);
      }

      expect(emulator.state.maxPages, 1);
      final shown = emulator.state.text
          .split('\n')
          .where((line) => line.isNotEmpty)
          .toList();
      expect(shown, card.split('\n'));
    });

    test('without the layout flag the same card would be re-broken', () {
      // The reason the flag exists: the ordinary wrapper counts across the
      // newlines and breaks the bar in the middle.
      final card = NowPlayingCard.build(redbone, width: 40, source: 'Spotify')!;
      final emulator = LensEmulator();
      for (final packet in TextMessage(card).constructSendText()) {
        emulator.consume(packet);
      }
      final shown = emulator.state.text
          .split('\n')
          .where((line) => line.isNotEmpty)
          .toList();
      expect(shown, isNot(card.split('\n')));
    });
  });
}
