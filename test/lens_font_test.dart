import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/utils/lens_font.dart';

/// Widths as analysed in firmware 1.6.6: glyph width plus a gap of
/// min(2, listings of the character and of the next one).
void main() {
  test('forty "a" take 479 pixels', () {
    expect(LensFont.measure('a' * 40), 479);
  });

  test('a French sentence measures as the firmware adds it up', () {
    expect(LensFont.measure('Bonjour, comment ça va ?'), 234);
  });

  test('ASCII widths', () {
    expect(LensFont.glyphWidth(0x20), 4);
    expect(LensFont.glyphWidth('i'.codeUnitAt(0)), 2);
    expect(LensFont.glyphWidth('m'.codeUnitAt(0)), 14);
    expect(LensFont.glyphWidth('W'.codeUnitAt(0)), 14);
    expect(LensFont.glyphWidth('0'.codeUnitAt(0)), 10);
    expect(LensFont.glyphWidth('1'.codeUnitAt(0)), 6);
  });

  test('the gap: 2 between built-in glyphs, 1 at the end', () {
    expect(LensFont.measure('a'), 11);
    expect(LensFont.measure('aa'), 23);
    // Punctuation is listed twice: it keeps a full gap even at the end.
    expect(LensFont.measure('.'), 4);
  });

  test('skipped characters take no room at all', () {
    expect(LensFont.isSkipped(0xA0), isTrue, reason: 'no-break space');
    expect(LensFont.isSkipped(0xA1), isTrue, reason: '¡');
    expect(LensFont.isSkipped(0x09), isTrue, reason: 'tab');
    expect(LensFont.measure(' '), 0);
    expect(LensFont.measure('😀'), 0);
  });

  test('Cyrillic is built in', () {
    expect(LensFont.isBuiltIn('Д'.codeUnitAt(0)), isTrue);
    expect(LensFont.isBuiltIn('ж'.codeUnitAt(0)), isTrue);
    expect(LensFont.isBuiltIn('œ'.codeUnitAt(0)), isFalse);
  });

  test('flash glyphs are counted at their widest, with no gap between',
      () {
    expect(LensFont.measure('你好'), 36);
    expect(LensFont.measure('안녕'), 48);
    // One gap between a built-in glyph and a flash one.
    expect(LensFont.measure('a你'), 10 + 1 + 18);
  });
}
