import 'package:g1_extended/models/g1/glasses_state.dart';
import 'package:g1_extended/models/g1/state_event.dart';

/// What a touchpad hold asks of the app's capture.
enum HoldStep {
  /// Start capturing (a no-op when one is already running: the audio of a
  /// second hold then joins it, and its release ends it).
  begin,

  /// End the running capture and transcribe it.
  finish,

  /// Nothing to do.
  none,
}

/// The holds, as the firmware reports them.
///
/// Analysed in the firmware 1.6.6: only one temple sends `F5 17` on a hold,
/// the one that runs Even AI, and it sends `F5 18` when the hold is let go
/// (or after 32 s). A hold on the other temple records the firmware's own
/// quick note and sends no event at all; the recording reaches the app
/// later, as a `21` list it fetches. Which temple is which is wired on the
/// board; analysed in the firmware 1.6.6, the master is the one that
/// advertises itself as `_R_`, so the right temple records quick notes and
/// the left one runs Even AI. Nothing below looks at the side all the same,
/// since it costs nothing: a hold is whatever temple sent `F5 17`.
///
/// The press-and-hold setting (`26 … 07`, Even AI or quick note) is
/// stored by firmware 1.6.6 but read by nothing: it changes neither temple.
abstract final class TouchpadHold {
  static HoldStep step({required int event, required bool capturing}) {
    if (event == StateEvent.touchbarHoldStart.id) return HoldStep.begin;
    if (event == StateEvent.touchbarHoldEnd.id) {
      return capturing ? HoldStep.finish : HoldStep.none;
    }
    return HoldStep.none;
  }
}

/// What a tap or a closed screen does to the app's own capture.
enum CaptureStep {
  /// Nothing: the microphone, whoever holds it, is left as it is.
  keep,

  /// End the capture and transcribe what was said.
  finish,

  /// Drop the capture: the wearer closed the screen it was on.
  cancel,
}

/// Which microphone a tap or a closing may touch: only the capture the
/// gesture is about.
///
/// A tap (F5 01) turns a page or answers what the page asks; whatever owns
/// the page — a question, the teleprompter, the music card — takes it
/// first. It never closes a microphone: the captions, the teleprompter
/// following a voice or a question listening for "oui" keep theirs. Both
/// used to be cut by a stray `0E 00` on every tap.
///
/// A closed screen (F5 00) ends the touchpad capture, if one runs, since its
/// screen is gone: dropped when the wearer closed it, kept and transcribed
/// when the glasses closed it themselves ([ScreenCloseCause]). Any other
/// microphone is left to the function that opened it.
abstract final class TouchpadCapture {
  static CaptureStep step({
    required int event,
    required bool capturing,
    required ScreenCloseCause cause,
  }) {
    if (!capturing) return CaptureStep.keep;
    if (event != StateEvent.touchbarDoubleTap.id) return CaptureStep.keep;
    return cause.byTheGlasses ? CaptureStep.finish : CaptureStep.cancel;
  }
}

/// What several taps in a row do on the glasses, whatever the app wants.
///
/// Analysed in the firmware 1.6.6: taps less than about 0.3 s apart are
/// counted together, and some counts act at once without telling the
/// phone. The app never asks for these counts and has no way to send them;
/// they are listed so the screens that invite tapping can warn about them.
abstract final class TouchpadTaps {
  /// Taps closer together than this count as one multiple tap.
  static const Duration grouping = Duration(milliseconds: 305);

  /// Counts the firmware acts on by itself, with no event to the phone.
  static const Map<int, String> firmwareOnly = {
    5: 'restarts the glasses',
    6: 'unpairs them',
    10: 'erases everything on them and restarts',
    11: 'erases everything on them and powers off',
  };

  /// For a screen where repeated taps are likely: skipping tracks, turning
  /// pages.
  static const String rapidTapWarning =
      'Leave a short pause between taps: taps less than about 0.3 s apart '
      'count together. Two close what is shown, three switch silent mode, '
      'five restart the glasses, six unpair them, and ten or eleven erase '
      'them.';
}

/// When a single tap reaches the phone.
///
/// Analysed in the firmware 1.6.6, the touched temple sends F5 01 and does
/// nothing else on a text page the phone sent (`4E`) with one of
/// [textStatuses], on the teleprompter (`09`), during the head-angle
/// calibration (`10`) and in onboarding. A text page sent with 0x70 or 0x71
/// does not report taps. On the dashboard, a notification or the idle lens a
/// tap is never sent: the glasses turn the dashboard page on one temple,
/// move to the next notification on the other, or do nothing.
abstract final class TouchpadTapReport {
  static const Set<int> textStatuses = {0x30, 0x40, 0x50, 0x60};

  /// Whether a text page sent with [status] reports the taps made on it.
  static bool onTextPage(int status) => textStatuses.contains(status);
}
