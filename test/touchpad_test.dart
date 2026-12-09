import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/models/g1/state_event.dart';
import 'package:g1_extended/models/g1/touchpad.dart';

void main() {
  group('Holds', () {
    test('a hold starts a capture, whichever temple sent it', () {
      // The step takes no side: the temple that sends 0x17 is the one that
      // runs Even AI, and which one that is is not assumed.
      expect(
        TouchpadHold.step(
            event: StateEvent.touchbarHoldStart.id, capturing: false),
        HoldStep.begin,
      );
    });

    test('its release ends the capture', () {
      expect(
        TouchpadHold.step(
            event: StateEvent.touchbarHoldEnd.id, capturing: true),
        HoldStep.finish,
      );
    });

    test('a release is never a tap: without a capture it does nothing', () {
      expect(
        TouchpadHold.step(
            event: StateEvent.touchbarHoldEnd.id, capturing: false),
        HoldStep.none,
      );
    });

    test('a second hold does not end the first one: it joins it', () {
      // The old right-temple toggle ended a capture on a second 0x17. That
      // temple never sends one; on the other, a second hold means the
      // first release was skipped, and its own release ends the capture.
      expect(
        TouchpadHold.step(
            event: StateEvent.touchbarHoldStart.id, capturing: true),
        HoldStep.begin,
      );
    });

    test('taps and closings are not holds', () {
      for (final event in [0x00, 0x01, 0x04, 0x20]) {
        expect(TouchpadHold.step(event: event, capturing: true),
            HoldStep.none);
      }
    });
  });
}
