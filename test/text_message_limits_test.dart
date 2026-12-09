import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/models/g1/text.dart';

/// Reassembles 0x4E packets into messages the way the firmware does: a
/// packet with index 0 starts one, the packet with index total - 1 ends it.
List<List<int>> messagesOf(List<List<int>> packets) {
  final messages = <List<int>>[];
  var current = <int>[];
  for (final packet in packets) {
    expect(packet[0], 0x4E);
    final total = packet[2];
    final index = packet[3];
    if (index == 0) current = <int>[];
    current.addAll(packet.sublist(9));
    if (index == total - 1) messages.add(current);
  }
  return messages;
}

/// Past 479 bytes of text in one 0x4E message the glasses overwrite their
/// own memory and crash (analysed in firmware 1.6.6). Whatever is asked of
/// the sender, no message may come near it.
void main() {
  final samples = <String, String>{
    'latin prose': 'Le soleil se lève sur la ville endormie. ' * 40,
    'one endless word': 'a' * 3000,
    'accents': 'é' * 1500,
    'cjk': '你好世界' * 400,
    'hangul': '안녕하세요' * 300,
    'cyrillic': 'Привет мир ' * 200,
    'line breaks': 'ligne\n' * 300,
  };

  for (final entry in samples.entries) {
    test('no message over the limit: ${entry.key}', () {
      final message = TextMessage(entry.value);
      final packets = [
        ...message.constructSendText(),
        ...message.constructStreamingText(),
        ...message.constructPageWithStatus(
            screenStatus: TextMessage.statusToday),
      ];
      for (final text in messagesOf(packets)) {
        expect(text.length, lessThanOrEqualTo(TextMessage.maxMessageBytes));
        expect(text.length, lessThanOrEqualTo(TextMessage.firmwareMaxBytes));
      }
    });
  }

  for (final entry in samples.entries) {
    test('every write fits what the glasses accept: ${entry.key}', () {
      // A write over 256 bytes is dropped without an answer.
      for (final packet in TextMessage(entry.value).constructSendText()) {
        expect(packet.length, lessThanOrEqualTo(256));
      }
    });

    test('no packet ends inside a character: ${entry.key}', () {
      for (final packet in TextMessage(entry.value).constructSendText()) {
        expect(() => utf8.decode(packet.sublist(9)), returnsNormally);
      }
    });
  }

  test('a page too long for one write goes out as one message in pieces',
      () {
    final packets = TextMessage('你好世界' * 30).constructPageWithStatus(
        screenStatus: TextMessage.statusToday);
    expect(packets.length, greaterThan(1));
    for (var i = 0; i < packets.length; i++) {
      expect(packets[i][1], packets.first[1], reason: 'same sequence');
      expect(packets[i][2], packets.length, reason: 'total');
      expect(packets[i][3], i, reason: 'index from 0');
    }
    expect(messagesOf(packets), hasLength(1));
  });

  test('chunks are cut between characters and lose nothing', () {
    final bytes = utf8.encode('aé你😀' * 50);
    for (final size in [4, 5, 7, 191]) {
      final chunks = TextMessage.utf8Chunks(bytes, size: size);
      expect([for (final c in chunks) ...c], bytes);
      for (final chunk in chunks) {
        expect(chunk.length, lessThanOrEqualTo(size));
        expect(() => utf8.decode(chunk), returnsNormally);
      }
    }
  });

  test('the margin stays under what the firmware survives', () {
    expect(TextMessage.firmwareMaxBytes, 479);
    expect(TextMessage.maxMessageBytes, lessThan(TextMessage.firmwareMaxBytes));
  });

  test('a cut never falls inside a character', () {
    for (var limit = 0; limit < 40; limit++) {
      final bytes = TextMessage.utf8Capped('aé你😀' * 10, limit: limit);
      expect(bytes.length, lessThanOrEqualTo(limit));
      expect(() => utf8.decode(bytes), returnsNormally);
    }
  });
}
