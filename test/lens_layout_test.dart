import 'package:flutter_test/flutter_test.dart';

import 'package:g1_extended/models/g1/text.dart';
import 'package:g1_extended/utils/lens_layout.dart';

void main() {
  group('Wrapping for the lens', () {
    test('no line is wider than the lens', () {
      final lines = LensLayout.wrap('mot ' * 60, 40);
      expect(lines, isNotEmpty);
      for (final line in lines) {
        expect(line.length, lessThanOrEqualTo(40));
      }
    });

    test('a line break starts a new line instead of hiding in a word', () {
      expect(LensLayout.wrap('Quelle heure est-il ?\n…', 40),
          ['Quelle heure est-il ?', '…']);
    });

    test('a word wider than the lens is split, with no empty first line', () {
      final lines = LensLayout.wrap('${'x' * 45} fin', 40);
      expect(lines, ['x' * 40, 'xxxxx fin']);
    });

    test('nothing to show is no line at all', () {
      expect(LensLayout.wrap('   ', 40), isEmpty);
    });

    test('the sender pages on the same lines', () {
      // Six lines: two pages, where the line break used to be counted as
      // part of the last word and the page held one line too many.
      final text = List.filled(6, 'ligne').join('\n');
      final packets = TextMessage(text).constructSendText();
      // Header packet for a multi-page text, two pages, then the final one.
      expect(packets.length, 4);
    });
  });

  group('Fitting a sentence on one screen', () {
    test('a short sentence is left as it is, flattened', () {
      expect(LensLayout.fit('  Il fait\n21 degrés.  ', width: 40),
          'Il fait 21 degrés.');
    });

    test('a long text fits five lines and ends on a whole word', () {
      final fitted = LensLayout.fit('bonjour ' * 80, width: 40);
      expect(LensLayout.fits(fitted, width: 40), isTrue);
      expect(fitted.endsWith('bonjour…'), isTrue);
    });

    test('ends on a sentence when one ends late enough', () {
      final text = '${'Une phrase assez longue pour remplir. ' * 6}Fin';
      final fitted = LensLayout.fit(text, width: 40);
      expect(LensLayout.fits(fitted, width: 40), isTrue);
      expect(fitted.endsWith('remplir.'), isTrue);
    });

    test('respects a narrower lens and fewer lines', () {
      final fitted = LensLayout.fit('mot ' * 50, width: 20, maxLines: 2);
      expect(LensLayout.wrap(fitted, 20).length, lessThanOrEqualTo(2));
    });

    test('one endless word is cut, not dropped', () {
      final fitted = LensLayout.fit('a' * 500, width: 40);
      expect(fitted.length, 200);
      expect(fitted.endsWith('…'), isTrue);
    });
  });
}
