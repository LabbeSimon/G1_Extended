import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/models/g1/glasses_state.dart';
import 'package:g1_extended/models/g1/state_event.dart';
import 'package:g1_extended/models/g1/text.dart';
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

  group('Taps on the app\'s own pages', () {
    // Status byte of a 4E packet.
    int status(List<int> packet) => packet[4];

    test('every page the app sends keeps its taps reported', () {
      // The question and the music card both go through this path; a tap
      // on them is their whole point.
      for (final text in [
        'Short question?',
        List.filled(12, 'A longer answer that runs over pages.').join(' '),
      ]) {
        final message = TextMessage(text);
        for (final packet in [
          ...message.constructSendText(),
          ...message.constructStreamingText(),
        ]) {
          expect(TouchpadTapReport.onTextPage(status(packet)), isTrue,
              reason: '0x${status(packet).toRadixString(16)}');
        }
      }
    });

    test('the plain-text status stops them', () {
      expect(TouchpadTapReport.onTextPage(TextMessage.statusTextShow),
          isFalse);
      expect(TouchpadTapReport.onTextPage(0x70), isFalse);
      expect(TouchpadTapReport.onTextPage(TextMessage.statusToday), isTrue);
    });
  });

  group('Which microphone a tap or a closing touches', () {
    CaptureStep step(int event,
            {bool capturing = false,
            ScreenCloseCause cause = ScreenCloseCause.wearerOrOther}) =>
        TouchpadCapture.step(event: event, capturing: capturing, cause: cause);

    test('a tap never closes a microphone, captions included', () {
      for (final capturing in [false, true]) {
        expect(step(StateEvent.touchbarSingleTap.id, capturing: capturing),
            CaptureStep.keep);
      }
    });

    test('a closing with no touchpad capture leaves the microphone alone',
        () {
      for (final cause in ScreenCloseCause.values) {
        expect(step(StateEvent.touchbarDoubleTap.id, cause: cause),
            CaptureStep.keep);
      }
    });

    test('the wearer closing the screen drops the capture on it', () {
      expect(
          step(StateEvent.touchbarDoubleTap.id,
              capturing: true, cause: ScreenCloseCause.wearerOrOther),
          CaptureStep.cancel);
    });

    test('the glasses closing it themselves keep what was said', () {
      for (final cause in [
        ScreenCloseCause.notWorn,
        ScreenCloseCause.silentMode,
      ]) {
        expect(
            step(StateEvent.touchbarDoubleTap.id,
                capturing: true, cause: cause),
            CaptureStep.finish);
      }
    });
  });
}
