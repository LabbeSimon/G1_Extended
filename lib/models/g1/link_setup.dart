import 'dart:typed_data';

/// What each temple needs once its link is up, analysed in the firmware
/// 1.6.6.
///
/// A temple sends nothing at all — no reply, no touchpad event — until one
/// of two things has happened since its last disconnection: the phone's
/// MTU request was above 99 bytes, or the phone wrote a `4D` frame. The app
/// used to count on the MTU alone; with a request of 99 or less, the
/// glasses would carry out every command and answer none. So [buildInit]
/// is written after every connection, whatever the MTU.
///
/// The same firmware switches to its update mode — the work mode its flash
/// erase command uses — when the MTU the phone *asks for* is exactly
/// [forbiddenMtu], which is also the temple's own ATT MTU. The app asks
/// for [requestedMtu] and nothing else. The value the phone then reports
/// is the smaller of the two sides', so it may well read 498 without
/// danger: Android 14 and later ask for 517 whatever the app passes. Only
/// the request matters, and that is what the tests pin.
abstract final class LinkSetup {
  static const int initCommand = 0x4D;

  /// The MTU the app asks for, as the official app does.
  static const int requestedMtu = 251;

  /// Above this, the MTU request alone is enough for the temple to start
  /// sending.
  static const int notifyingMtuFloor = 99;

  /// The request that switches the temple's work mode.
  static const int forbiddenMtu = 498;

  /// Whether asking for [mtu] is safe.
  static bool isSafeRequest(int mtu) => mtu != forbiddenMtu;

  /// Whether a request of [mtu] alone lets the temple send, without `4D`.
  static bool mtuEnablesNotifications(int mtu) => mtu > notifyingMtuFloor;

  /// `4D FB`. The firmware ignores everything after the command byte; the
  /// second byte is the official app's (251, its MTU).
  static Uint8List buildInit() =>
      Uint8List.fromList([initCommand, requestedMtu & 0xFF]);

  /// The temple's answer, `4D C9`: also the proof that it may now send.
  static bool isInitReply(List<int> data) =>
      data.length >= 2 && data[0] == initCommand && data[1] == 0xC9;
}
