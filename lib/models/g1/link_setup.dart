import 'dart:typed_data';

/// What each temple needs once its link is up, analysed in the firmware
/// 1.6.6.
///
/// A temple sends nothing at all — no reply, no touchpad event — until one
/// of two things has happened since its last disconnection: an MTU above
/// 99 bytes was negotiated, or the phone wrote a `4D` frame. The app used
/// to count on the MTU alone; when the negotiation came out at 99 or less,
/// the glasses carried out every command and answered none. So [buildInit]
/// is written after every connection, whatever the MTU.
///
/// The same firmware switches to another work mode — the one its flash
/// erase command uses — when the MTU is updated to exactly
/// [forbiddenMtu]. The app never asks for it, and drops a link that ends
/// up there anyway.
abstract final class LinkSetup {
  static const int initCommand = 0x4D;

  /// The MTU the app asks for, as the official app does. The negotiated
  /// value is the smaller of this and what the temple offers.
  static const int requestedMtu = 251;

  /// Above this, the MTU alone is enough for the temple to start sending.
  static const int notifyingMtuFloor = 99;

  static const int forbiddenMtu = 498;

  /// Whether a link that negotiated [mtu] may be used.
  static bool acceptsMtu(int mtu) => mtu != forbiddenMtu;

  /// Whether [mtu] alone lets the temple send, without `4D`.
  static bool mtuEnablesNotifications(int mtu) => mtu > notifyingMtuFloor;

  /// `4D FB`. The firmware ignores everything after the command byte; the
  /// second byte is the official app's (251, its MTU).
  static Uint8List buildInit() =>
      Uint8List.fromList([initCommand, requestedMtu & 0xFF]);

  /// The temple's answer, `4D C9`: also the proof that it may now send.
  static bool isInitReply(List<int> data) =>
      data.length >= 2 && data[0] == initCommand && data[1] == 0xC9;
}

/// Thrown when a temple negotiated [LinkSetup.forbiddenMtu].
class UnsafeMtuException implements Exception {
  UnsafeMtuException(this.mtu);

  final int mtu;

  @override
  String toString() => 'UnsafeMtuException: negotiated MTU $mtu';
}
