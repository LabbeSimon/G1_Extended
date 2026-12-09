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
/// board and not established here, so nothing below looks at the side: a
/// hold is whatever temple sent `F5 17`.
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
