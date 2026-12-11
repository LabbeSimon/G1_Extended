import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/models/g1/lens_screen.dart';
import 'package:g1_extended/services/glasses_teleprompter.dart';

/// Asks the right temple what it is showing (see [LensScreen]). Null when
/// it did not answer or the answer could not be read.
Future<int?> readLensScreen(
  TeleprompterLink link, {
  Duration timeout = const Duration(milliseconds: 800),
}) async {
  if (!link.isConnected) return null;
  final reply = await link.exchange(
    GlassSide.right,
    LensScreen.query(_seq++),
    accept: LensScreen.answers,
    timeout: timeout,
  );
  return LensScreen.parse(reply);
}

int _seq = 0;

/// Asks again until the lens is at rest or [within] has passed, and
/// returns the last answer. A function that ends waits up to 800 ms on the
/// right temple before the lens is back at rest (firmware 1.6.6).
Future<int?> awaitFreeLens(
  TeleprompterLink link, {
  Duration within = const Duration(seconds: 2),
  Duration every = const Duration(milliseconds: 250),
}) async {
  final attempts = within.inMilliseconds ~/ every.inMilliseconds;
  int? screen;
  for (var attempt = 0;; attempt++) {
    screen = await readLensScreen(link);
    if (screen != null && LensScreen.isFree(screen)) return screen;
    if (attempt >= attempts) return screen;
    await Future<void>.delayed(every);
  }
}
