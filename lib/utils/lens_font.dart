/// How wide a string is on the lens, in pixels, as the glasses draw it.
///
/// Analysed in firmware 1.6.6. Every text the phone sends is drawn in one
/// built-in font, 26 pixels high, whose 413 glyphs are listed below by
/// width only (the drawings are not reproduced). A character advances by
/// its width plus a gap of `min(2, n(c) + n(next))`, where `n` is how many
/// times a character appears in that font's index: once for most, twice
/// for the 32 ASCII punctuation signs, never for a glyph from the glasses'
/// second font in flash memory. Forty "a" take 479 pixels.
///
/// A character without a glyph is skipped: drawn as nothing, advancing by
/// nothing. That is proven for the control characters, U+007F to U+00A1
/// (the no-break space among them), U+FFE6 and up, and everything past
/// U+FFFF. Between U+00A4 and U+FFE5, a character missing from the built-in
/// font is looked up in the flash font, whose content is not part of the
/// firmware: it may be 16, 18 or 24 pixels wide, or absent. It is counted
/// at its widest, so a line measured here never overflows on the lens.
abstract final class LensFont {
  /// Pixels from one line to the next: the glyph height plus one.
  static const int lineHeight = 27;

  /// Widths of the built-in glyphs, in half-pixels written as hexadecimal
  /// digits, by runs of consecutive code points.
  static const List<(int, String)> _runs = [
    (
      0x0020,
      '2126567122341413535555555511444576555445523547555555556766523243'
          '2544444441241744443435575543137'
    ),
    (0x00A2, '56'),
    (0x00A5, '51538'),
    (0x00AB, '55'),
    (0x00AE, '5324'),
    (0x00B4, '2'),
    (0x00B6, '712'),
    (
      0x00BB,
      '566756666668544442233555555546555565455555584444422335444444455555'
          '545'
    ),
    (0x0102, '656554'),
    (0x010C, '5456'),
    (0x0118, '4444'),
    (0x011E, '54'),
    (0x0131, '142'),
    (0x0141, '5354'),
    (0x0147, '54'),
    (0x0150, '54'),
    (0x0158, '5354'),
    (0x015E, '5454'),
    (0x0164, '53'),
    (0x016E, '5555'),
    (0x0178, '6545454'),
    (0x01CE, '5'),
    (0x01D0, '3'),
    (0x01D2, '4'),
    (0x01D4, '5'),
    (0x01D6, '5'),
    (0x01D8, '5'),
    (0x01DA, '5'),
    (0x01DC, '5'),
    (0x0218, '5453'),
    (0x02C6, '33'),
    (0x02D8, '412234'),
    (0x0401, '58465234ca75'),
    (
      0x040E,
      '667664758666568665566686668987668655546565554565545556655566665565'
    ),
    (0x0451, '554551229854'),
    (0x045E, '64'),
    (0x0490, '54'),
    (0x0E3F, '5'),
    (0x1E9E, '5'),
    (0x2013, '66'),
    (0x2018, '111'),
    (0x201C, '333'),
    (0x2020, '553'),
    (0x2026, '4'),
    (0x2030, '7'),
    (0x2039, '33'),
    (0x2044, '4'),
    (0x2070, '3666333333'),
    (0x2080, '3233333333'),
    (0x20AC, '7'),
    (0x20BF, '5'),
    (0x2122, '6'),
    (0x215B, '6776'),
    (0x2190, '7676866666'),
    (0x2202, '5'),
    (0x220F, '5'),
    (0x2211, '54'),
    (0x221A, '5'),
    (0x221E, '8'),
    (0x222B, '5'),
    (0x2248, '5'),
    (0x2260, '4'),
    (0x2264, '44'),
    (0x25CA, '5'),
    (0x25CC, '9'),
    (0x2610, 'b'),
    (0x2713, 'b'),
  ];

  static final Map<int, int> _widths = () {
    final widths = <int, int>{};
    for (final (start, halves) in _runs) {
      for (var i = 0; i < halves.length; i++) {
        widths[start + i] = int.parse(halves[i], radix: 16) * 2;
      }
    }
    return widths;
  }();

  /// The ASCII punctuation signs, listed twice in the built-in font.
  static bool _listedTwice(int c) =>
      (c >= 0x21 && c <= 0x2F) ||
      (c >= 0x3A && c <= 0x40) ||
      (c >= 0x5B && c <= 0x60) ||
      (c >= 0x7B && c <= 0x7E);

  /// Times [c] appears in the built-in font's index: 0, 1 or 2.
  static int _listings(int c) {
    if (!_widths.containsKey(c)) return 0;
    return _listedTwice(c) ? 2 : 1;
  }

  /// True when [c] has a glyph in the built-in font.
  static bool isBuiltIn(int c) => _widths.containsKey(c);

  /// True when the glasses never draw [c], whatever their flash holds.
  static bool isSkipped(int c) =>
      !_widths.containsKey(c) && (c < 0xA4 || c >= 0xFFE6);

  /// Ranges where the flash font may answer with a 24-pixel glyph: Hangul
  /// and its jamo, a few CJK symbols, full-width Latin.
  static bool _wideInFlash(int c) =>
      (c >= 0x1100 && c <= 0x11F9) ||
      (c >= 0x302E && c <= 0x302F) ||
      (c >= 0x3131 && c <= 0x318E) ||
      (c >= 0x3200 && c <= 0x327F) ||
      (c >= 0xAC00 && c <= 0xD7AB) ||
      (c >= 0xFF01 && c <= 0xFF5E);

  /// The width of [c] in pixels, gap excluded: exact for the built-in font,
  /// the widest possible for the flash font, 0 for a skipped character.
  static int glyphWidth(int c) {
    final builtIn = _widths[c];
    if (builtIn != null) return builtIn;
    if (isSkipped(c)) return 0;
    return _wideInFlash(c) ? 24 : 18;
  }

  /// How far [c] moves the pen when [next] follows it (0 at the end).
  static int advance(int c, int next) {
    final width = glyphWidth(c);
    if (width == 0) return 0;
    final gap = _listings(c) + _listings(next);
    return width + (gap > 2 ? 2 : gap);
  }

  /// The width of [line] as the firmware adds it up before deciding to
  /// break: a line fits a box of `w` pixels when this is at most `w`.
  /// [line] holds no line break.
  static int measure(String line) {
    final codes = line.runes.toList();
    var total = 0;
    for (var i = 0; i < codes.length; i++) {
      total += advance(codes[i], i + 1 < codes.length ? codes[i + 1] : 0);
    }
    return total;
  }

  /// True when [line] fits [width] pixels.
  static bool fits(String line, int width) => measure(line) <= width;
}
