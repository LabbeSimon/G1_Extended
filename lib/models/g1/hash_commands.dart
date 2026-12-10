import 'dart:convert';

/// The glasses' ASCII `#` commands, and what keeps text from turning into one.
///
/// Analysed in the firmware 1.6.6: before a frame reaches the command
/// router, the firmware reads it as a C string (up to its first zero byte)
/// and looks for its debug commands in it. `#1@` to `#5@` and `#cmd@` are
/// searched for *anywhere* in that string, whatever the frame's command
/// byte; a frame that contains one is run as that debug command instead of
/// being handled. `#cmd@N@V` runs any command N with one byte V, the
/// destructive ones included. The two-character commands (`#p`, `#t`, ...)
/// and the exact frame `#c` only match at the start of a frame, that is,
/// in frames whose command byte is 0x23.
///
/// So text written by someone else — a notification, a message, a page of
/// notes — must never reach the glasses holding one of the searched-for
/// sequences. [neutralize] breaks them in text, before it is encoded;
/// [firmwareWouldIntercept] tells whether a finished frame would still be
/// taken for one, which is the last check before anything is written.
abstract final class HashCommands {
  /// Sequences the firmware looks for anywhere in a frame.
  static const List<String> searchedAnywhere = [
    '#1@',
    '#2@',
    '#3@',
    '#4@',
    '#5@',
    '#cmd@',
  ];

  /// Commands matched on the first two characters of a frame.
  static const List<String> matchedAtStart = [
    '#a', '#b', '#d', '#e', '#f', '#g', '#r', '#l', '#o', '#i', //
    '#y', '#u', '#p', '#t', '#v', '#k', '#j', '#s', '#h',
  ];

  /// Matched only as the whole frame.
  static const String wholeFrame = '#c';

  /// What goes between the `#` of a searched-for sequence and the rest: a
  /// plain space.
  ///
  /// It has to be a character the lens really draws: per the firmware
  /// 1.6.6 (analysed), a character missing from the lens font is skipped
  /// without a trace, so a lookalike such as the fullwidth `＃` — whose
  /// glyph would come from the external flash, not established — could
  /// vanish from the display. The space is in the built-in font, is one
  /// byte that every packet boundary leaves whole, and is in none of the
  /// firmware's command patterns. The `#` itself stays visible.
  static const String separator = ' ';

  static final RegExp _hookHash = RegExp(r'#(?=[1-5]@|cmd@)');

  /// [text] with every searched-for sequence broken.
  ///
  /// Only a `#` that starts one of them is touched; any other `#` (a
  /// hashtag, a "#1 priority") is left as it is. The text is whole here,
  /// before it is cut into packets, so a sequence that would straddle two
  /// packets is broken too.
  static String neutralize(String text) => text.contains('#')
      ? text.replaceAll(_hookHash, '#$separator')
      : text;

  /// UTF-8 bytes of [text], neutralized: the one way text destined for the
  /// lens is turned into bytes.
  static List<int> encode(String text) => utf8.encode(neutralize(text));

  /// The part of [frame] the firmware reads as text: up to the first zero
  /// byte, within its 256-byte copy.
  static List<int> _cString(List<int> frame) {
    final end = frame.length < 256 ? frame.length : 256;
    final zero = frame.indexOf(0);
    return frame.sublist(0, zero >= 0 && zero < end ? zero : end);
  }

  /// The searched-for sequence [frame] contains, if any — the one the
  /// firmware would run instead of handling the frame.
  static String? searchedSequenceIn(List<int> frame) {
    final text = _cString(frame);
    for (final sequence in searchedAnywhere) {
      if (_indexOf(text, sequence.codeUnits) >= 0) return sequence;
    }
    return null;
  }

  /// The `#` command the firmware would take [frame] for, or null when it
  /// would handle it as an ordinary command. Same order as the firmware:
  /// the whole-frame `#c`, then the sequences searched anywhere, then the
  /// two-character prefixes.
  static String? firmwareWouldIntercept(List<int> frame) {
    final text = _cString(frame);
    if (_equals(text, wholeFrame.codeUnits)) return wholeFrame;
    final anywhere = searchedSequenceIn(frame);
    if (anywhere != null) return anywhere;
    if (text.length >= 2 && text[0] == 0x23) {
      for (final prefix in matchedAtStart) {
        if (text[1] == prefix.codeUnitAt(1)) return prefix;
      }
    }
    return null;
  }

  static bool _equals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static int _indexOf(List<int> haystack, List<int> needle) {
    outer:
    for (var i = 0; i + needle.length <= haystack.length; i++) {
      for (var j = 0; j < needle.length; j++) {
        if (haystack[i + j] != needle[j]) continue outer;
      }
      return i;
    }
    return -1;
  }
}
