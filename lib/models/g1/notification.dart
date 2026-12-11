import 'dart:convert';
import 'dart:typed_data';

import 'package:g1_extended/utils/glasses_text.dart';
import 'package:intl/intl.dart';
import 'package:g1_extended/models/g1/hash_commands.dart';

class G1Notification {
  final NCSNotification ncsNotification;
  final String type;

  G1Notification({
    required this.ncsNotification,
    this.type = "Add",
  });

  Map<String, dynamic> toJson() {
    return {
      'ncs_notification': ncsNotification.toJson(),
      // 'type': type,
    };
  }

  Uint8List toBytes() {
    return Uint8List.fromList(HashCommands.encode(jsonEncode(toJson())));
  }

  Future<List<Uint8List>> constructNotification() async {
    // Emoji to ASCII, and every character the glasses would skip without a
    // trace replaced by one they draw (see GlassesText).
    ncsNotification.message = GlassesText.prepare(ncsNotification.message);
    ncsNotification.title = GlassesText.prepare(ncsNotification.title);
    ncsNotification.subtitle = GlassesText.prepare(ncsNotification.subtitle);
    Uint8List jsonBytes = toBytes();

    int maxChunkSize = 180 - 4; // Subtract 4 bytes for header
    List<Uint8List> chunks = [];

    for (int i = 0; i < jsonBytes.length; i += maxChunkSize) {
      int end = (i + maxChunkSize < jsonBytes.length)
          ? i + maxChunkSize
          : jsonBytes.length;
      chunks.add(jsonBytes.sublist(i, end));
    }

    int totalChunks = chunks.length;
    List<Uint8List> encodedChunks = [];
    for (int index = 0; index < chunks.length; index++) {
      // Four header bytes, notifyId included. The repo this app was forked
      // from dropped the notifyId byte somewhere along the way; with three
      // bytes the firmware reads the chunk count as the id, the index as
      // the count, and the JSON's first byte as the index — and discards
      // the lot without a sound. Fahrplan, which this code originally comes
      // from, and even_glasses both send four, and both display on real
      // glasses.
      int notifyId = 1;
      List<int> header = [0x4B, notifyId, totalChunks, index];
      Uint8List encodedChunk = Uint8List.fromList(header + chunks[index]);
      encodedChunks.add(encodedChunk);
    }
    return encodedChunks;
  }
}

/// Takes a notification off the lens: `4C <id>`, the id on four bytes,
/// most significant first.
///
/// Per the firmware 1.6.6 (analysed), the glasses read those four bytes
/// whatever the frame's length: a bare `4C` makes them use what the
/// previous command left in their receive buffer as the id. So the id is
/// always sent.
abstract final class ClearNotification {
  static const int command = 0x4C;

  static Uint8List build(int msgId) => Uint8List.fromList([
        command,
        (msgId >> 24) & 0xFF,
        (msgId >> 16) & 0xFF,
        (msgId >> 8) & 0xFF,
        msgId & 0xFF,
      ]);
}

/// Ids for 0x4B notifications.
///
/// Analysed in firmware 1.6.6: the id is read as a JSON integer, saturated
/// at 2^31 - 1, and a new notification whose id is already held by one of
/// the twenty the glasses keep is dropped. The id used to be a time in
/// milliseconds, about 1.7e12: every notification became 2^31 - 1, and all
/// after the first were dropped while it stayed. These are below 2^31 and
/// never repeat within a run; seeded with the time in seconds, they do not
/// meet the last run's either unless that one sent more than one a second.
abstract final class NotificationIds {
  static const int max = 0x7FFFFFFF;
  static int _last = 0;

  static int next({DateTime? now}) {
    final seconds =
        ((now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000) % max;
    _last = _last >= seconds ? _last % max + 1 : seconds;
    return _last;
  }
}

class NCSNotification {
  final int msgId;
  final int action;
  final int type;
  final String appIdentifier;
  String title;
  String subtitle;
  String message;
  final int timeS;
  final String date;
  final String displayName;

  NCSNotification({
    required this.msgId,
    this.type = 1,
    required this.appIdentifier,
    required this.title,
    required this.subtitle,
    required this.message,
    this.action = 0,
    int? timeS,
    String? date,
    required this.displayName,
  })  : timeS = timeS ?? DateTime.now().millisecondsSinceEpoch ~/ 1000,
        date = date ?? DateFormat('yyyy-MM-dd HH:mm:ss').format(DateTime.now());

  Map<String, dynamic> toJson() {
    return {
      'msg_id': msgId,
      'action': action,
      //'type': type,
      'app_identifier': appIdentifier,
      'title': title,
      'subtitle': subtitle,
      'message': message,
      'time_s': timeS,
      'date': date,
      'display_name': displayName,
    };
  }
}
