import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/models/g1/text.dart';
import 'package:g1_extended/services/lens_emulator.dart';

/// Five lines to a page. The count used to round up twice, announcing a
/// page that never came for anything between two and five lines.
void main() {
  test('pages of five lines', () {
    expect(TextMessage.pagesFor(0), 1);
    expect(TextMessage.pagesFor(1), 1);
    expect(TextMessage.pagesFor(2), 1);
    expect(TextMessage.pagesFor(5), 1);
    expect(TextMessage.pagesFor(6), 2);
    expect(TextMessage.pagesFor(10), 2);
    expect(TextMessage.pagesFor(11), 3);
  });

  test('a three-line message is one page on the lens', () {
    final three = List.filled(3, 'x' * 30).join(' ');
    final emulator = LensEmulator();
    for (final packet in TextMessage(three).constructSendText()) {
      emulator.consume(packet);
    }
    expect(emulator.state.scrollBarHidden, isTrue);
  });

  test('streaming a short message no longer reaches past its end', () {
    final three = List.filled(3, 'x' * 30).join(' ');
    expect(() => TextMessage(three).constructStreamingText(), returnsNormally);
  });
}
