import 'dart:typed_data';

/// What a temple is showing, read with `39 05 00 seq 01`.
///
/// Analysed in the firmware 1.6.6: the reply is six bytes, the first five
/// echoed and byte 5 the id of the screen on that temple, 0 when it is at
/// rest (0xFF when the frame's length was wrong). The right temple is the
/// one that runs the screens, so it is the one to ask.
///
/// The same firmware takes a function screen (teleprompter, navigation,
/// translation, transcription, QuickNote…) only when the lens is at rest
/// ([idle] or [waitingHeadDown]), or over the dashboard after `56 … 08 00`.
/// Over anything else the request is dropped without a trace while its
/// reply still says it went through: asking first is the only way to know.
abstract final class LensScreen {
  static const int command = 0x39;
  static const int _sub = 0x01;

  static const int idle = 0x00;

  /// A function ended with the head up: the lens waits for it to go down.
  static const int waitingHeadDown = 0x01;
  static const int notification = 0x04;
  static const int newMessage = 0x05;
  static const int dashboard = 0x06;
  static const int teleprompter = 0x09;
  static const int navigation = 0x0A;
  static const int translation = 0x0B;
  static const int quickNote = 0x0C;
  static const int onboarding = 0x0E;
  static const int heightSetting = 0x0F;

  /// Text sent with `4E`, which is also how this app answers a dictation.
  static const int text = 0x10;
  static const int calibration = 0x11;
  static const int prompt = 0x12;
  static const int transcription = 0x13;

  /// The Even AI screen a left hold opens (`54`).
  static const int evenAi = 0x14;

  static const int _wrongLength = 0xFF;

  static Uint8List query(int seq) =>
      Uint8List.fromList([command, 0x05, 0x00, seq % 255, _sub]);

  static bool answers(List<int> reply) =>
      reply.length >= 6 && reply[0] == command && reply[4] == _sub;

  /// The screen id in [reply], or null when it is not a readable answer.
  static int? parse(List<int>? reply) {
    if (reply == null || !answers(reply)) return null;
    final id = reply[5];
    return id == _wrongLength ? null : id;
  }

  /// `56 06 00 seq 08 00`, the official app's exitDashboardWhileBeAwake:
  /// the next function asked for replaces the dashboard instead of being
  /// dropped. Left then right.
  static Uint8List leaveDashboard(int seq) =>
      Uint8List.fromList([0x56, 0x06, 0x00, seq & 0xFF, 0x08, 0x00]);

  /// `56 07 00 seq 08 00 x`: byte 5 is 0 when it was taken.
  static bool leftDashboard(List<int> reply) =>
      reply.length > 5 && reply[0] == 0x56 && reply[4] == 0x08 && reply[5] == 0;

  /// Whether a function screen asked for now would be taken.
  static bool isFree(int id) => id == idle || id == waitingHeadDown;

  /// How to name [id] to the wearer.
  static String describe(int id) => switch (id) {
        idle || waitingHeadDown => 'nothing',
        notification || newMessage => 'a notification',
        dashboard => 'the dashboard',
        teleprompter => 'the teleprompter',
        navigation => 'navigation',
        translation => 'captions',
        quickNote => 'a QuickNote',
        onboarding => 'the pairing guide',
        heightSetting => 'the display height setting',
        text => 'a text',
        calibration => 'the head calibration',
        prompt => 'a prompt',
        transcription => 'a transcription',
        evenAi => 'Even AI',
        _ => 'screen 0x${id.toRadixString(16).padLeft(2, '0')}',
      };
}
