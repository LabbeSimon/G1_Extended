import 'package:g1_extended/utils/lens_font.dart';

/// How text falls into lines on the lens, worked out before it is sent.
///
/// As analysed in firmware 1.6.6, the glasses break a line at the character,
/// in the middle of a word, as soon as the next one would cross the edge of
/// the box; `\n` and `\r` each start a new line; lines are 27 pixels apart,
/// five to a screen, and whatever comes after the fifth is dropped without
/// a sign. So the phone breaks the lines itself, at the word, measured in
/// pixels with [LensFont], and the firmware never has to.
abstract final class LensLayout {
  /// Lines on one screen of the lens.
  static const int linesPerScreen = 5;

  /// Pixels from one line to the next.
  static const int lineHeight = LensFont.lineHeight;

  /// The text box of 0x4E with the Even AI statuses (0x30 to 0x60), of the
  /// glasses' own Even AI screen and of the teleprompter.
  static const int textWidth = 472;

  /// The text box of 0x4E with status 0x70: wider, with no scroll bar.
  static const int plainTextWidth = 576;

  /// The text box of the translation and transcription screens.
  static const int captionWidth = 488;

  /// About how many characters of ordinary prose fill [width] pixels: a
  /// lowercase letter and its gap average ten. For prompts and estimates,
  /// never for breaking lines.
  static int charsAbout(int width) => width ~/ 10;

  /// Breaks [text] into lines no wider than [width] pixels.
  ///
  /// A line break in the text starts a new line, as the reader expects of
  /// "question\n…", and so does a lone `\r`, as it does on the lens. A word
  /// wider than the lens (an address, a URL) is split rather than run off
  /// the edge.
  static List<String> wrap(String text, int width) {
    if (text.trim().isEmpty) return const [];

    final lines = <String>[];
    final paragraphs =
        text.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');
    for (final paragraph in paragraphs) {
      var line = '';
      for (var word in paragraph.split(' ')) {
        if (word.isEmpty) continue;
        while (!LensFont.fits(word, width)) {
          if (line.isNotEmpty) {
            lines.add(line);
            line = '';
          }
          final head = _longestPrefix(word, width);
          lines.add(head);
          word = word.substring(head.length);
        }
        if (word.isEmpty) continue;
        if (line.isEmpty) {
          line = word;
        } else if (LensFont.fits('$line $word', width)) {
          line = '$line $word';
        } else {
          lines.add(line);
          line = word;
        }
      }
      lines.add(line);
    }

    while (lines.isNotEmpty && lines.last.isEmpty) {
      lines.removeLast();
    }
    return lines;
  }

  /// The longest start of [word] that fits [width], at least one character
  /// so that wrapping always moves on.
  static String _longestPrefix(String word, int width) {
    final runes = word.runes.toList();
    var count = 1;
    while (count < runes.length &&
        LensFont.fits(String.fromCharCodes(runes.take(count + 1)), width)) {
      count++;
    }
    return String.fromCharCodes(runes.take(count));
  }

  /// [text], flattened to one paragraph and cut to [maxLines] lines of
  /// [width] pixels.
  ///
  /// For a sentence or two — an answer, a question — not for laid-out
  /// text. Cut at the end of a sentence when one ends late enough to keep
  /// most of it, otherwise after the last word that fits, with an ellipsis,
  /// so the wearer never reads half a word.
  static String fit(
    String text, {
    required int width,
    int maxLines = linesPerScreen,
  }) {
    final flat = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (wrap(flat, width).length <= maxLines) return flat;

    var kept = '';
    for (final word in flat.split(' ')) {
      final next = kept.isEmpty ? word : '$kept $word';
      if (wrap('$next…', width).length > maxLines) break;
      kept = next;
    }

    if (kept.isEmpty) {
      // One word longer than the whole screen: as much of it as the lines
      // hold, less what the ellipsis needs.
      final word = flat.split(' ').first;
      final runes = wrap(word, width).take(maxLines).join().runes.toList();
      var count = runes.length;
      while (count > 0 &&
          wrap('${String.fromCharCodes(runes.take(count))}…', width).length >
              maxLines) {
        count--;
      }
      return '${String.fromCharCodes(runes.take(count))}…';
    }

    final stop = kept.lastIndexOf(RegExp(r'[.!?](?= |$)'));
    if (stop > kept.length ~/ 2) return kept.substring(0, stop + 1);
    return '$kept…';
  }

  /// True when [text] fits on [maxLines] lines of [width] pixels.
  static bool fits(
    String text, {
    required int width,
    int maxLines = linesPerScreen,
  }) =>
      wrap(text, width).length <= maxLines;
}
