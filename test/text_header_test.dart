import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/models/g1/text.dart';

/// The 0x4E header as analysed in firmware 1.6.6: byte 7 places the scroll
/// bar's cursor as a percentage, byte 8 at 1 hides the bar, and only the
/// high nibble of the status counts — 0x40 closes itself about eight
/// seconds later, 0x30 never does.
void main() {
  final long = List.filled(16, 'une ligne de texte assez longue').join('\n');

  test('one page: no scroll bar, and it closes itself', () {
    final pages = TextMessage('bonjour').constructPages();
    expect(pages, hasLength(1));
    final header = pages.single.first;
    expect(header[4], TextStatus.complete);
    expect(header[7], 0);
    expect(header[8], 1);
  });

  test('several pages: the bar follows the page, the last one closes', () {
    final pages = TextMessage(long).constructPages();
    expect(pages, hasLength(TextMessage.pagesFor(16)));
    final percents = [for (final page in pages) page.first[7]];
    expect(percents.first, 0);
    expect(percents.last, 100);
    for (var i = 1; i < percents.length; i++) {
      expect(percents[i], greaterThan(percents[i - 1]));
    }
    for (final page in pages) {
      expect(page.first[8], 0, reason: 'bar shown');
    }
    for (final page in pages.take(pages.length - 1)) {
      expect(page.first[4], TextStatus.showing);
    }
    expect(pages.last.first[4], TextStatus.complete);
  });

  test('a held text stays up on its last page', () {
    final pages = TextMessage('Oui ou non ?', hold: true).constructPages();
    expect(pages.single.first[4], TextStatus.showing);
  });

  test('streaming leaves the page up', () {
    expect(TextMessage(long).constructStreamingText().first[4],
        TextStatus.showing);
  });

  test('each message has its own sequence, shared by its packets', () {
    final pages = TextMessage('你好世界' * 60).constructPages();
    final seqs = <int>{};
    for (final page in pages) {
      final seq = page.first[1];
      for (final packet in page) {
        expect(packet[1], seq);
      }
      seqs.add(seq);
    }
    final again = TextMessage('bonjour').constructPages().single.first[1];
    expect(seqs.contains(again), isFalse);
  });

  test('scroll positions run from top to bottom', () {
    expect(TextMessage.scrollPercent(1, 1), 0);
    expect(TextMessage.scrollPercent(1, 3), 0);
    expect(TextMessage.scrollPercent(2, 3), 50);
    expect(TextMessage.scrollPercent(3, 3), 100);
  });
}
