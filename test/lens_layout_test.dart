import 'package:flutter_test/flutter_test.dart';

import 'package:g1_extended/models/g1/text.dart';
import 'package:g1_extended/utils/lens_font.dart';
import 'package:g1_extended/utils/lens_layout.dart';

void main() {
  group('Wrapping for the lens', () {
    test('no line is wider than the lens', () {
      final lines = LensLayout.wrap('mot ' * 60, LensLayout.textWidth);
      expect(lines, isNotEmpty);
      for (final line in lines) {
        expect(LensFont.fits(line, LensLayout.textWidth), isTrue);
      }
    });

    test('a line break starts a new line instead of hiding in a word', () {
      expect(LensLayout.wrap('Quelle heure est-il ?\n…', 472),
          ['Quelle heure est-il ?', '…']);
    });

    test('a lone carriage return breaks a line too, as on the lens', () {
      expect(LensLayout.wrap('un\rdeux\r\ntrois', 472),
          ['un', 'deux', 'trois']);
    });

    test('a word wider than the lens is split, with no empty first line', () {
      // "x" and its gap take 12 pixels: 39 of them fit 472.
      final lines = LensLayout.wrap('${'x' * 45} fin', 472);
      expect(lines, ['x' * 39, 'xxxxxx fin']);
    });

    test('nothing to show is no line at all', () {
      expect(LensLayout.wrap('   ', 472), isEmpty);
    });

    test('the sender pages on the same lines', () {
      // Six lines: two pages, where the line break used to be counted as
      // part of the last word and the page held one line too many.
      final text = List.filled(6, 'ligne').join('\n');
      final packets = TextMessage(text).constructSendText();
      // Two pages, one packet each.
      expect(packets.length, 2);
    });
  });

  group('Fitting a sentence on one screen', () {
    test('a short sentence is left as it is, flattened', () {
      expect(LensLayout.fit('  Il fait\n21 degrés.  ', width: 472),
          'Il fait 21 degrés.');
    });

    test('a long text fits five lines and ends on a whole word', () {
      final fitted = LensLayout.fit('bonjour ' * 80, width: 472);
      expect(LensLayout.fits(fitted, width: 472), isTrue);
      expect(fitted.endsWith('bonjour…'), isTrue);
    });

    test('ends on a sentence when one ends late enough', () {
      final text = '${'Une phrase assez longue pour remplir. ' * 12}Fin';
      final fitted = LensLayout.fit(text, width: 472);
      expect(LensLayout.fits(fitted, width: 472), isTrue);
      expect(fitted.endsWith('remplir.'), isTrue);
    });

    test('respects a narrower lens and fewer lines', () {
      final fitted = LensLayout.fit('mot ' * 50, width: 250, maxLines: 2);
      expect(LensLayout.wrap(fitted, 250).length, lessThanOrEqualTo(2));
    });

    test('one endless word is cut, not dropped', () {
      final fitted = LensLayout.fit('a' * 500, width: 472);
      expect(LensLayout.wrap(fitted, 472).length, 5);
      expect(fitted.length, greaterThan(150));
      expect(fitted.endsWith('…'), isTrue);
    });
  });
}
