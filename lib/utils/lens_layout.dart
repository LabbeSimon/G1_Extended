/// How text falls into lines on the lens, worked out before it is sent.
///
/// The glasses draw what they are given, five lines to a screen; breaking
/// a sentence into those lines is the phone's job. Doing it in one place
/// means the sender, and whoever needs to know whether a question fits on
/// one screen, agree on the answer.
abstract final class LensLayout {
  /// Lines on one screen of the lens.
  static const int linesPerScreen = 5;

  /// Breaks [text] into lines no wider than [width] characters.
  ///
  /// A line break in the text starts a new line, as the reader expects of
  /// "question\n…": treated as part of a word, it was counted as one line
  /// and drawn as two, pushing a full page past the bottom of the lens. A
  /// word wider than the lens (an address, a URL) is split rather than run
  /// off the edge.
  static List<String> wrap(String text, int width) {
    if (text.trim().isEmpty) return const [];

    final lines = <String>[];
    for (final paragraph in text.replaceAll('\r\n', '\n').split('\n')) {
      var line = '';
      for (var word in paragraph.split(' ')) {
        if (word.isEmpty) continue;
        while (word.length > width) {
          if (line.isNotEmpty) {
            lines.add(line);
            line = '';
          }
          lines.add(word.substring(0, width));
          word = word.substring(width);
        }
        if (word.isEmpty) continue;
        if (line.isEmpty) {
          line = word;
        } else if (line.length + 1 + word.length <= width) {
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

  /// [text], flattened to one paragraph and cut to [maxLines] lines of
  /// [width] characters.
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
      // One word longer than the whole screen.
      return '${flat.substring(0, width * maxLines - 1)}…';
    }

    final stop = kept.lastIndexOf(RegExp(r'[.!?](?= |$)'));
    if (stop > kept.length ~/ 2) return kept.substring(0, stop + 1);
    return '$kept…';
  }

  /// True when [text] fits on [maxLines] lines of [width] characters.
  static bool fits(
    String text, {
    required int width,
    int maxLines = linesPerScreen,
  }) =>
      wrap(text, width).length <= maxLines;
}
