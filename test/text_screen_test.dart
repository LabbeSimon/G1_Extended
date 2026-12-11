import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/models/g1/lens_screen.dart';
import 'package:g1_extended/models/g1/text.dart';
import 'package:g1_extended/models/g1/text_screen.dart';

/// Verified in emulation of the firmware 1.6.6 and of the one of
/// 2024-11-14: the `4E` message that opens the text screen is not drawn
/// (both lenses show "Even AI listening…"), the next one is. The app sends
/// a blank opener first whenever the screen may be closed.
void main() {
  group('opener', () {
    test('one blank packet, kept up, that ends its message', () {
      final opener = TextMessage.opener();
      expect(opener[0], 0x4E);
      expect(opener[2], 1, reason: 'one packet');
      expect(opener[3], 0, reason: 'index 0');
      expect(opener[4], TextStatus.showing);
      expect(opener.sublist(TextMessage.headerLength), [0x20]);
      expect(TextMessage.endsPage(opener), isTrue);
    });

    test('numbered apart from the page before and after it', () {
      final page = TextMessage('Bonjour').constructPages().first;
      final opener = TextMessage.opener();
      final next = TextMessage('Bonjour').constructPages().first;
      expect(opener[1], isNot(page.first[1]));
      expect(opener[1], isNot(next.first[1]));
    });
  });

  group('TextScreenTracker', () {
    late DateTime now;
    late TextScreenTracker tracker;

    setUp(() {
      now = DateTime(2026, 12, 11, 10);
      tracker = TextScreenTracker(clock: () => now);
    });

    List<int> page(String text, int status) =>
        TextMessage.message(text, status: status).last;

    test('closed until a text is sent', () {
      expect(tracker.isUp, isFalse);
    });

    test('a still text stays up', () {
      tracker.sent(page('a', TextStatus.still), ok: true);
      now = now.add(const Duration(minutes: 5));
      expect(tracker.isUp, isTrue);
    });

    test('counts what goes on the lens, not reads or the heartbeat', () {
      expect(tracker.contentVersion, 0);
      expect(tracker.lastContentAt, isNull);
      tracker.sent(page('a', TextStatus.still), ok: true);
      expect(tracker.contentVersion, 1);
      expect(tracker.lastContentAt, now);

      now = now.add(const Duration(seconds: 20));
      tracker.sent([0x25, 0x06, 0x00, 0x01, 0x04, 0x01], ok: true);
      tracker.sent(LensScreen.query(3), ok: true);
      expect(tracker.contentVersion, 1);

      tracker.sent([0x4B, 0x01, 0x01, 0x00, 0x7B, 0x7D], ok: true);
      expect(tracker.contentVersion, 2, reason: 'a notification');
      expect(tracker.lastContentAt, now);
    });

    test('a text kept up stays up', () {
      tracker.sent(page('a', TextStatus.showing), ok: true);
      now = now.add(const Duration(minutes: 5));
      expect(tracker.isUp, isTrue);
    });

    test('a text the glasses close is taken as closed before they do', () {
      tracker.sent(page('a', TextStatus.complete), ok: true);
      expect(tracker.isUp, isTrue);
      now = now.add(TextScreenTracker.completeLifetime);
      expect(tracker.isUp, isFalse);
    });

    test('a text that did not reach both temples opens nothing', () {
      tracker.sent(page('a', TextStatus.showing), ok: false);
      expect(tracker.isUp, isFalse);
    });

    test('only the packet that ends a message counts', () {
      final packets =
          TextMessage.message('é' * 150, status: TextStatus.showing);
      expect(packets.length, greaterThan(1));
      tracker.sent(packets.first, ok: true);
      expect(tracker.isUp, isFalse);
      tracker.sent(packets.last, ok: true);
      expect(tracker.isUp, isTrue);
    });

    test('reads, the heartbeat and the microphone leave it up', () {
      tracker.sent(page('a', TextStatus.showing), ok: true);
      for (final frame in [
        LensScreen.query(1),
        [0x2C, 0x01],
        [0x25, 0x06, 0x00, 0x01, 0x04, 0x01],
        [0x0E, 0x01],
        [0x0B, 0x20, 0x01],
      ]) {
        tracker.sent(frame, ok: true);
        expect(tracker.isUp, isTrue, reason: frame.toString());
      }
    });

    test('another screen, an exit or an unknown frame closes it', () {
      for (final frame in [
        [0x18],
        [0x4B, 0x01, 0x01, 0x00],
        [0x0A, 0x06, 0x00, 0x01, 0x00, 0x01],
        [0x15, 0x00],
        [0x03, 0x01],
      ]) {
        tracker.sent(page('a', TextStatus.showing), ok: true);
        tracker.sent(frame, ok: true);
        expect(tracker.isUp, isFalse, reason: frame.toString());
      }
    });

    test('a single tap leaves it up, a closed screen or head up does not', () {
      tracker.sent(page('a', TextStatus.showing), ok: true);
      tracker.event(0x01);
      expect(tracker.isUp, isTrue);
      tracker.event(0x00);
      expect(tracker.isUp, isFalse);

      tracker.sent(page('a', TextStatus.showing), ok: true);
      tracker.event(0x02);
      expect(tracker.isUp, isFalse);
    });

    test('a lost link closes it', () {
      tracker.sent(page('a', TextStatus.showing), ok: true);
      tracker.reset();
      expect(tracker.isUp, isFalse);
    });
  });
}
