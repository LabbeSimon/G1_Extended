import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/models/media_session.dart';
import 'package:g1_extended/utils/lens_font.dart';
import 'package:g1_extended/utils/lens_layout.dart';

/// What is playing, laid out for one screen of the lens.
///
/// One page, never two: the lens shows five lines, and a card that spilled
/// onto a second page would need a tap to finish reading — the same tap that
/// may be driving the player. So every part has a fixed budget:
///
/// ```
/// Redbone                                 title, up to two lines
/// Childish Gambino                        artist, one line
/// 1:23 ---------o---------------- 5:27    where in the track
/// Paused on Spotify                       state, and which player
/// ```
///
/// Only ASCII is used for the furniture. The lens font has no published
/// glyph list, and a play triangle or a bullet that comes out as a blank box
/// costs more than the word it replaces.
abstract final class NowPlayingCard {
  static const int maxLines = 5;
  static const int titleLines = 2;

  /// Shortest bar worth drawing between the two times, in dashes.
  /// Narrower than this, the times alone say more.
  static const int minBarLength = 6;

  static const String _ellipsis = '...';

  /// The card's lines, each at most [width] pixels wide (see [LensFont]),
  /// at most [maxLines].
  /// Empty when there is nothing to show.
  static List<String> lines(
    MediaSessionInfo session, {
    required int width,
    String? source,
  }) {
    final out = <String>[];

    final title = session.title;
    final artist = session.artist;
    if (title != null) {
      out.addAll(_wrap(title, width, titleLines));
    }
    // A player that repeats the title as the artist (some podcast apps do)
    // would spend a line saying it twice.
    if (artist != null &&
        (title == null || artist.toLowerCase() != title.toLowerCase())) {
      out.add(_clip(artist, width));
    }
    if (out.isEmpty) return out;

    final progress = progressLine(session.position, session.duration, width);
    if (progress != null) out.add(progress);

    final status = statusLine(session.playback, source);
    if (status != null) out.add(_clip(status, width));

    return out.take(maxLines).toList();
  }

  /// The card as the lens takes it.
  static String? build(
    MediaSessionInfo session, {
    required int width,
    String? source,
  }) {
    final card = lines(session, width: width, source: source);
    return card.isEmpty ? null : card.join('\n');
  }

  /// "Playing on Spotify", "Paused", or null when there is nothing to say;
  /// in the lens language ([LensText]).
  static String? statusLine(MediaPlayback playback, String? source) {
    final state = switch (playback) {
      MediaPlayback.playing || MediaPlayback.buffering => LensText.playing.text,
      MediaPlayback.paused => LensText.paused.text,
      MediaPlayback.stopped => LensText.stopped.text,
      MediaPlayback.unknown => null,
    };
    if (state == null) return source;
    return source == null
        ? state
        : LensText.playbackOn.fill({'state': state, 'source': source});
  }

  /// `1:23 -----o------- 5:27` in [width] pixels, or null when the player
  /// gave no duration
  /// (a live stream has no end to measure against) or no position.
  ///
  /// The bar is drawn with one marker in a run of dashes rather than a filled
  /// part and an empty part. The lens font is proportional: two different
  /// characters would make the bar grow and shrink as the song advances,
  /// where one marker keeps it the same length from start to end.
  static String? progressLine(Duration? position, Duration? duration, int width) {
    if (position == null || duration == null || duration <= Duration.zero) {
      return null;
    }
    final at = position > duration ? duration : position;
    final left = formatTime(at, longest: duration);
    final right = formatTime(duration, longest: duration);

    // A dash and its gap are 10 pixels, as wide as the marker "o" and its
    // gap: the bar keeps its length wherever the marker is.
    const dash = 10;
    final room = width - LensFont.measure('$left  $right');
    final barLength = room ~/ dash;
    if (barLength < minBarLength) return _clip('$left / $right', width);

    final fraction = at.inMilliseconds / duration.inMilliseconds;
    final marker = (fraction * (barLength - 1)).round().clamp(0, barLength - 1);
    final bar = List.filled(barLength, '-')..[marker] = 'o';
    var line = '$left ${bar.join()} $right';
    // The gaps around the spaces differ by a pixel or two from the estimate.
    while (!LensFont.fits(line, width) && bar.length > minBarLength) {
      bar.removeLast();
      if (marker >= bar.length) bar[bar.length - 1] = 'o';
      line = '$left ${bar.join()} $right';
    }
    return line;
  }

  /// `3:07`, or `1:02:07` when the track runs past an hour. [longest] keeps
  /// both ends of the bar in the same shape: `0:03:12 / 1:02:07`, not
  /// `3:12 / 1:02:07`.
  static String formatTime(Duration value, {Duration? longest}) {
    final hours = value.inHours;
    final minutes = value.inMinutes % 60;
    final seconds = (value.inSeconds % 60).toString().padLeft(2, '0');
    final withHours = (longest ?? value).inHours > 0;
    if (!withHours) return '${value.inMinutes}:$seconds';
    return '$hours:${minutes.toString().padLeft(2, '0')}:$seconds';
  }

  /// Word-wraps [text] into at most [maxLines] lines of [width] pixels, the
  /// last one ending in an ellipsis when something had to go.
  static List<String> _wrap(String text, int width, int maxLines) {
    final lines = LensLayout.wrap(text.replaceAll(RegExp(r'\s+'), ' '), width);
    if (lines.length <= maxLines) return lines;
    final kept = lines.take(maxLines).toList();
    kept[maxLines - 1] = _clip('${kept[maxLines - 1]} ${lines[maxLines]}',
        width,
        force: true);
    return kept;
  }

  /// Cuts [text] to [width] pixels, ending in an ellipsis when it was too
  /// long or when [force] says something after it was dropped.
  static String _clip(String text, int width, {bool force = false}) {
    if (!force && LensFont.fits(text, width)) return text;
    var runes = text.runes.toList();
    while (runes.isNotEmpty &&
        !LensFont.fits(
            '${String.fromCharCodes(runes).trimRight()}$_ellipsis', width)) {
      runes = runes.sublist(0, runes.length - 1);
    }
    return '${String.fromCharCodes(runes).trimRight()}$_ellipsis';
  }
}
