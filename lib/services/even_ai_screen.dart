import 'dart:async';
import 'dart:typed_data';

import 'package:g1_extended/models/g1/even_ai.dart';
import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/models/g1/lens_screen.dart';
import 'package:g1_extended/services/glasses_teleprompter.dart';
import 'package:g1_extended/services/lens_screen_reader.dart';

/// Closes the glasses' AI screen the way the official app does.
///
/// Holding the left temple opens it; the answer is drawn into it; and it
/// stays open, scroll bar and all, until something ends the session. The
/// official app sends status 0 to the left temple, then to the right one if
/// the left took it, up to three times 100 ms apart.
///
/// Analysed in the firmware 1.6.6:
///  * nothing closes that screen by itself once a hold opened it or an
///    answer is shown: no timer runs for it, and a text sent with `4E` over
///    it does not end it either. Only status 0 on the right temple does
///    (or a gesture, `18`, taking the glasses off);
///  * status 0 is answered C9 whether a session was open or not, so its
///    answer proves nothing. `55` does: the right temple answers C9 while a
///    session is open there, CA otherwise;
///  * a text sent with `4E` outside a session is not closed by status 0 at
///    all; that takes `18`.
class EvenAiScreen {
  EvenAiScreen({TeleprompterLink? link})
      : _link = link ?? BluetoothTeleprompterLink();

  static final EvenAiScreen singleton = EvenAiScreen();

  /// The same left-then-right exchange the teleprompter uses: nothing in it
  /// is specific to the teleprompter.
  final TeleprompterLink _link;
  int _seq = 0;
  int _heartbeatSeq = 0;

  static const Duration timeout = Duration(seconds: 2);
  static const int attempts = 3;
  static const Duration retryPause = Duration(milliseconds: 100);

  /// True once nothing of the AI screen or of a `4E` text is left on the
  /// lens: the session was seen to end, or there was none and the lens
  /// shows something else. False means the lens still holds one of them,
  /// or could not say: what the caller does then is `18`.
  Future<bool> close() async {
    if (!_link.isConnected) return false;

    if (await _sessionOpen() != false) {
      final frame = EvenAiProtocol.exit(seq: _seq++);
      for (var attempt = 0; attempt < attempts; attempt++) {
        if (await _accepted(GlassSide.left, frame) &&
            await _accepted(GlassSide.right, frame)) {
          if (await _sessionOpen() == false) return true;
          break;
        }
        await Future.delayed(retryPause);
      }
    }

    final screen = await readLensScreen(_link);
    return screen != null &&
        screen != LensScreen.text &&
        screen != LensScreen.evenAi;
  }

  /// Whether the right temple has a session open; null if it did not say.
  Future<bool?> _sessionOpen() async {
    final reply = await _link.exchange(
      GlassSide.right,
      EvenAiProtocol.heartbeat(seq: _heartbeatSeq++),
      accept: EvenAiProtocol.answersHeartbeat,
      timeout: timeout,
    );
    return EvenAiProtocol.sessionOpen(reply);
  }

  Future<bool> _accepted(GlassSide side, Uint8List frame) async {
    final reply = await _link.exchange(
      side,
      frame,
      accept: EvenAiProtocol.acceptsStatus,
      timeout: timeout,
    );
    return reply != null && EvenAiProtocol.acceptsStatus(reply);
  }
}
