import 'dart:typed_data';

import 'package:g1_extended/models/g1/glass.dart';

/// What the glasses say about themselves, read the way the official app
/// reads it for its "Device information" page (analysed for
/// interoperability). Pure parsers only: no I/O, testable without glasses.

/// The serial number each temple broadcasts in its advertisement.
///
/// The official app keeps 20 bytes of manufacturer data per temple: byte 0
/// names the temple (1 right, 2 left), bytes 1 to 17 are a serial number as
/// text, and it shows the left one as "Serial number". It is only visible
/// while scanning, so callers cache it.
///
/// Analysed in firmware 1.6.6, each temple broadcasts its own number: the
/// one its `34` reply carries (logged as DEVICE_SN), not the `33` one
/// (GLASSES_SN). So the two temples broadcast different numbers, and which
/// of them is printed on the box is not established: the label says which
/// temple the number comes from ([shown]).
abstract final class GlassesAdvertisement {
  /// The serial to show and its label: the left temple's, as the official
  /// app shows it, the right one's when only that one was seen, and the
  /// label naming the temple it came from.
  static ({String label, String? serial}) shown({
    String? left,
    String? right,
  }) {
    if (left != null) return (label: 'Serial number · left', serial: left);
    if (right != null) return (label: 'Serial number · right', serial: right);
    return (label: 'Serial number', serial: null);
  }

  /// Length of the manufacturer block the official app accepts.
  static const int length = 20;

  static const int _right = 0x01;
  static const int _left = 0x02;

  /// Rebuilds the raw manufacturer block from what flutter_blue_plus reports.
  ///
  /// The plugin takes the first two bytes of the block as a Bluetooth
  /// "company id", little endian, and hands over the rest separately. Here
  /// those two bytes are the temple flag and the first character of the
  /// serial, so they are put back in front: `[id & 0xFF, id >> 8, ...data]`.
  static List<int> reassemble(int companyId, List<int> data) =>
      [companyId & 0xFF, (companyId >> 8) & 0xFF, ...data];

  /// The first manufacturer entry that decodes as a G1 temple, if any.
  static ({GlassSide side, String serial})? fromManufacturerData(
    Map<int, List<int>> manufacturerData,
  ) {
    for (final entry in manufacturerData.entries) {
      final decoded = decode(reassemble(entry.key, entry.value));
      if (decoded != null) return decoded;
    }
    return null;
  }

  /// Decodes a raw 20-byte block, or returns null when it is not one.
  ///
  /// Control characters (0x00 to 0x1F and 0x7F) are removed, as the official
  /// app does; nothing else is touched.
  static ({GlassSide side, String serial})? decode(List<int> raw) {
    if (raw.length != length) return null;
    final GlassSide side;
    switch (raw[0]) {
      case _right:
        side = GlassSide.right;
      case _left:
        side = GlassSide.left;
      default:
        return null;
    }
    final serial = String.fromCharCodes(
      raw.sublist(1, 18).where((b) => b > 0x1F && b != 0x7F),
    );
    if (serial.isEmpty) return null;
    return (side: side, serial: serial);
  }

  /// The name the official app gives the pair: "Even G1" followed by the
  /// serial once it is a full one (14 characters or more), "Even G1" alone
  /// otherwise.
  static String displayName(String? serial) =>
      serial != null && serial.length >= 14 ? 'Even G1 $serial' : 'Even G1';
}

/// The firmware versions carried by the `2C` device-information reply.
///
/// The reply holds two version triplets, and per the firmware 1.6.6
/// (analysed) they are the same in either temple's reply: bytes 7 to 9 are
/// the version of the master temple, bytes 10 to 12 that of the slave.
/// Which temple is the master is set by the hardware, and per the same
/// analysis the master is the right temple: the one that advertises itself
/// `_R_`. The official app reads the first triplet when the right temple
/// answered and the second when the left one did, which comes to the same.
/// This app reads both from one reply and names them master and slave.
/// "0.0.0" means "not known".
abstract final class FirmwareVersion {
  static const int command = 0x2C;

  /// `2C 01`, the Android form of the request (the iOS app sends `2C 02`).
  /// The same bytes the battery poll sends: one request feeds both.
  static Uint8List buildCommand() => Uint8List.fromList([command, 0x01]);

  /// Both versions from one reply, whichever temple sent it.
  static ({String? master, String? slave})? fromDeviceInfo(List<int> data) {
    if (data.length < 13 || data[0] != command) return null;
    String? at(int i) {
      final version = '${data[i]}.${data[i + 1]}.${data[i + 2]}';
      return version == '0.0.0' ? null : version;
    }

    final master = at(7);
    final slave = at(10);
    if (master == null && slave == null) return null;
    return (master: master, slave: slave);
  }

  /// The version inside the `23 74` build string ("... ver 1.4.5, ...").
  static String? fromBuildString(String? build) {
    if (build == null) return null;
    return RegExp(r'ver\s*(\d+\.\d+\.\d+)').firstMatch(build)?.group(1);
  }

  /// The `2C` versions as one line: one number when they agree.
  static String? describe({String? master, String? slave}) {
    if (master == null && slave == null) return null;
    if (master == null || slave == null || master == slave) {
      return 'V ${master ?? slave}';
    }
    return 'Master V $master · Slave V $slave';
  }

  /// The versions each temple gives of itself in its build string, for
  /// when `2C` goes unanswered: here the side is known.
  static String? describeTemples({String? left, String? right}) {
    if (left == null && right == null) return null;
    if (left == null || right == null || left == right) {
      return 'V ${left ?? right}';
    }
    return 'L V $left · R V $right';
  }
}

/// Tells the glasses to forget this phone.
abstract final class Unpair {
  /// `47`, sent to each temple. The official app does not read the reply,
  /// waits a second, then drops both links.
  static Uint8List buildCommand() => Uint8List.fromList([0x47]);
}
