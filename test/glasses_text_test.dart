import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/utils/glasses_text.dart';
import 'package:g1_extended/utils/lens_font.dart';

/// Analysed in firmware 1.6.6: a character without a glyph is skipped, with
/// neither a box nor a space; Cyrillic is in the built-in font.
void main() {
  test('passes what the display carries', () {
    expect(GlassesText.canDisplay('Turn right onto Rue de la Paix'), isTrue);
    expect(GlassesText.canDisplay('21°C · 78%'), isTrue);
    expect(GlassesText.canDisplay('Café, naïve, œuf'), isTrue);
  });

  test('Cyrillic and the baht sign go through untouched', () {
    expect(GlassesText.canDisplay('Привет'), isTrue);
    expect(GlassesText.prepare('Привет, мир'), 'Привет, мир');
    expect(GlassesText.prepare('99 ฿'), '99 ฿');
  });

  test('passes the CJK the flash font may carry', () {
    expect(GlassesText.prepare('こんにちは'), 'こんにちは');
    expect(GlassesText.prepare('안녕하세요'), '안녕하세요');
    expect(GlassesText.prepare('你好'), '你好');
  });

  test('spots the scripts no font has', () {
    expect(GlassesText.unsupportedScripts('مرحبا'), ['Arabic']);
    expect(GlassesText.unsupportedScripts('नमस्ते'), ['Devanagari']);
    expect(GlassesText.unsupportedScripts('হ্যালো'), ['Bengali']);
    expect(GlassesText.unsupportedScripts('Привет'), isEmpty);
  });

  test('works character by character, not on the whole message', () {
    expect(GlassesText.prepare('Bonjour مرحبا à tous'), 'Bonjour ? à tous');
  });

  test('a message mostly in a script no font has says so', () {
    expect(GlassesText.prepare('مرحبا'), contains('cannot show'));
    expect(GlassesText.prepare('مرحبا'), contains('Arabic'));
  });

  test('no-break spaces become spaces, the words stay apart', () {
    expect(GlassesText.prepare('«\u00A0oui\u00A0»\u202F: 10\u00A0h'),
        '« oui » : 10 h');
  });

  test('what the built-in font lacks gets a visible equivalent', () {
    expect(GlassesText.prepare('cœur Œuvre'), 'coeur OEuvre');
    expect(GlassesText.prepare('m² x³ 5 µs'), 'm2 x3 5 us');
    expect(GlassesText.prepare('¡Hola!'), 'Hola!');
    expect(GlassesText.prepare('a\tb'), 'a b');
  });

  test('emoji become ASCII or nothing, never a silent hole', () {
    expect(GlassesText.prepare('ok 🙂'), 'ok :)');
    expect(GlassesText.prepare('ok 🦄 fin'), 'ok  fin');
    expect(GlassesText.prepare('👍🏽'), '');
  });

  test('everything left is drawn, or comes from the flash font', () {
    const sample = 'Ça va ? « oui » cœur m² ¡ 🦄 — Привет';
    for (final rune in GlassesText.prepare(sample).runes) {
      expect(LensFont.isSkipped(rune), isFalse,
          reason: 'U+${rune.toRadixString(16)}');
    }
  });

  test('prepare is idempotent', () {
    const sample = 'cœur « oui » 🙂 Привет مرحبا x';
    final once = GlassesText.prepare(sample);
    expect(GlassesText.prepare(once), once);
  });

  test('leaves displayable text untouched', () {
    const line = 'Turn right in 200 m';
    expect(GlassesText.prepare(line), line);
    expect(GlassesText.prepare(''), '');
  });

  test('labels keep only what the small label font has', () {
    expect(GlassesText.label('3,2 km'), '3,2 km');
    expect(GlassesText.label('Arrivée à 14:32'), 'Arrivee a 14:32');
    expect(GlassesText.label('12 €'), '12 EUR');
    expect(GlassesText.label('50 %!'), '50 pct');
    for (final rune in GlassesText.label('→ ½ ✓ € 你').runes) {
      expect(rune, lessThan(0x7F));
    }
  });
}
