import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/models/g1/text.dart';
import 'package:g1_extended/models/media_session.dart';
import 'package:g1_extended/models/now_playing_card.dart';
import 'package:g1_extended/services/lens_emulator.dart';
import 'package:g1_extended/utils/lens_font.dart';
import 'package:g1_extended/utils/lens_layout.dart';

/// The card has one page of five lines of 472 pixels, and every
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
      expect(LensFont.fits(line, width), isTrue, reason: '"$line"');
    }
  }

  group('The card', () {
    test('title, artist, where in the track, and the state', () {
      final lines =
          NowPlayingCard.lines(redbone, width: 472, source: 'Spotify');
      expect(lines, [
        'Redbone',
        'Childish Gambino',
        startsWith('1:23 '),
        'Paused on Spotify',
      ]);
      expect(lines[2], endsWith(' 5:27'));
      expect(LensFont.measure(lines[2]), greaterThan(LensLayout.textWidth - 12),
          reason: 'the bar spans the line');
      expectFits(lines, 472);
    });

    test('a long title takes two lines and says it was cut', () {
      const long = MediaSessionInfo(
        package: 'p',
        title: 'Symphony No. 9 in D minor, Op. 125 "Choral": IV. Presto - '
            'Allegro assai - Allegro ma non tanto (live at the Musikverein, '
            'Vienna, 1979)',
        artist: 'Wiener Philharmoniker, Leonard Bernstein, Gwyneth Jones',
        duration: Duration(minutes: 24, seconds: 50),
        position: Duration(minutes: 3),
        playback: MediaPlayback.playing,
      );
      final lines = NowPlayingCard.lines(long, width: 472, source: 'Spotify');
      expect(lines, hasLength(5));
      expect(lines[1], endsWith('...'));
      expect(lines[2], endsWith('...'), reason: 'artist clipped too');
      expectFits(lines, 472);
    });

    test('stays inside a narrower lens', () {
      for (final width in [250, 320, 472]) {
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
        width: 250,
      );
      expectFits(lines, 250);
    });

    test('a podcast with no artist and a stream with no duration', () {
      final lines = NowPlayingCard.lines(
        const MediaSessionInfo(
          package: 'p',
          title: 'Live radio',
          position: Duration(minutes: 12),
          playback: MediaPlayback.playing,
        ),
        width: 472,
        source: 'VLC',
      );
      expect(lines, ['Live radio', 'Playing on VLC']);
    });

    test('an artist that repeats the title is said once', () {
      final lines = NowPlayingCard.lines(
        const MediaSessionInfo(package: 'p', title: 'Bonobo', artist: 'bonobo'),
        width: 472,
      );
      expect(lines, ['Bonobo']);
    });

    test('nothing to show, no card', () {
      expect(
          NowPlayingCard.build(const MediaSessionInfo(package: 'p'), width: 472),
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
          NowPlayingCard.progressLine(Duration.zero, duration, 472)!;
      final middle =
          NowPlayingCard.progressLine(const Duration(minutes: 2), duration, 472)!;
      final end = NowPlayingCard.progressLine(duration, duration, 472)!;

      expect(start, startsWith('0:00 o-'));
      expect(end, endsWith('-o 4:00'));
      expect('o'.allMatches(middle), hasLength(1));
      expect(start.length, middle.length);
      expect(middle.length, end.length);
      expect(LensFont.measure(start), LensFont.measure(end));
    });

    test('a position past the end is held at the end', () {
      final line = NowPlayingCard.progressLine(
          const Duration(minutes: 9), const Duration(minutes: 4), 472)!;
      expect(line, endsWith('-o 4:00'));
      expect(line, startsWith('4:00 '));
    });

    test('too narrow for a bar, the times alone', () {
      expect(
        NowPlayingCard.progressLine(const Duration(seconds: 83),
            const Duration(seconds: 327), 140),
        '1:23 / 5:27',
      );
    });

    test('no duration or no position, no bar', () {
      expect(NowPlayingCard.progressLine(null, const Duration(minutes: 3), 472),
          isNull);
      expect(NowPlayingCard.progressLine(Duration.zero, null, 472), isNull);
      expect(
          NowPlayingCard.progressLine(Duration.zero, Duration.zero, 472), isNull);
    });

    test('times past an hour keep both ends in the same shape', () {
      const hour = Duration(hours: 1, minutes: 2, seconds: 7);
      expect(NowPlayingCard.formatTime(const Duration(minutes: 3, seconds: 12),
          longest: hour), '0:03:12');
      expect(NowPlayingCard.formatTime(hour), '1:02:07');
      expect(NowPlayingCard.formatTime(const Duration(seconds: 7)), '0:07');
    });
  });

  group('Spotify as it reports, in French', () {
    setUp(() => LensStrings.use(LensLanguage.french));
    tearDown(() => LensStrings.use(LensLanguage.english));

    const watson = MediaSessionInfo(
      package: 'com.spotify.music',
      title:
          'Je te laisserai des mots (Version acoustique enregistrée à Montréal)',
      artist: 'Patrick Watson',
      album: 'Wooden Arms',
      duration: Duration(minutes: 2, seconds: 41),
      position: Duration(seconds: 3),
      playback: MediaPlayback.playing,
    );

    test('every line: title over two, artist, progress, state', () {
      final lines =
          NowPlayingCard.lines(watson, width: 472, source: 'Spotify');
      expect(lines, [
        'Je te laisserai des mots (Version acoustique',
        'enregistrée à Montréal)',
        'Patrick Watson',
        allOf(startsWith('0:03 -o-'), endsWith('- 2:41')),
        'Lecture sur Spotify',
      ]);
      expectFits(lines, 472);
    });

    test('no artist: the rest is all there', () {
      final lines = NowPlayingCard.lines(
        const MediaSessionInfo(
          package: 'com.spotify.music',
          title: 'Redbone',
          duration: Duration(minutes: 5, seconds: 27),
          position: Duration(minutes: 1, seconds: 23),
          playback: MediaPlayback.paused,
        ),
        width: 472,
        source: 'Spotify',
      );
      expect(lines, [
        'Redbone',
        allOf(startsWith('1:23 '), endsWith(' 5:27')),
        'En pause sur Spotify',
      ]);
    });

    test('no duration: no bar, the rest is all there', () {
      final lines = NowPlayingCard.lines(
        const MediaSessionInfo(
          package: 'com.spotify.music',
          title: 'Redbone',
          artist: 'Childish Gambino',
          position: Duration(minutes: 1, seconds: 23),
          playback: MediaPlayback.playing,
        ),
        width: 472,
        source: 'Spotify',
      );
      expect(lines, ['Redbone', 'Childish Gambino', 'Lecture sur Spotify']);
    });

    test('from the notification alone: title, artist, state', () {
      final lines = NowPlayingCard.lines(
        const MediaSessionInfo(
          package: 'com.spotify.music',
          title: 'Redbone',
          artist: 'Childish Gambino',
          playback: MediaPlayback.playing,
        ),
        width: 472,
        source: 'Spotify',
      );
      expect(lines, ['Redbone', 'Childish Gambino', 'Lecture sur Spotify']);
    });

    test('kept: one still message carries every line, after the opener', () {
      final card = NowPlayingCard.build(watson, width: 472, source: 'Spotify')!;
      final pages = TextMessage(card, still: true).constructPages();
      expect(pages, hasLength(1), reason: 'one page, never two');
      expect(pages.single, hasLength(1), reason: 'one packet');
      final packet = pages.single.single;
      expect(packet[4], TextStatus.still);

      final emulator = LensEmulator();
      emulator.consume(TextMessage.opener());
      emulator.consume(packet);
      expect(emulator.state.text.split('\n'), card.split('\n'));
    });
  });

  group('On the lens', () {
    test('the card arrives as laid out, on one page', () {
      final card = NowPlayingCard.build(redbone, width: 472, source: 'Spotify')!;
      final emulator = LensEmulator();
      for (final packet
          in TextMessage(card).constructSendText()) {
        emulator.consume(packet);
      }

      expect(emulator.state.scrollBarHidden, isTrue);
      final shown = emulator.state.text
          .split('\n')
          .where((line) => line.isNotEmpty)
          .toList();
      expect(shown, card.split('\n'));
    });
  });
}
