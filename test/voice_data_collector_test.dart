import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/services/voice_data_collector.dart';

void main() {
  group('VoiceDataCollector', () {
    test('returns packets across the wrap in the order they were sent',
        () async {
      final collector = VoiceDataCollector()..isRecording = true;
      for (final seq in [254, 255, 0, 1]) {
        await collector.addChunk(seq, [seq]);
      }
      expect(await collector.getAllDataAndReset(), [254, 255, 0, 1]);
    });

    test('does not overwrite packet 255 at the second wrap', () async {
      final collector = VoiceDataCollector()..isRecording = true;
      for (var n = 0; n < 600; n++) {
        await collector.addChunk(n & 0xFF, [n & 0xFF]);
      }
      final data = await collector.getAllDataAndReset();
      expect(data.length, 600);
      expect(data, [for (var n = 0; n < 600; n++) n & 0xFF]);
    });

    test('puts a late packet back in its place', () async {
      final collector = VoiceDataCollector()..isRecording = true;
      for (final seq in [10, 12, 11]) {
        await collector.addChunk(seq, [seq]);
      }
      expect(await collector.getAllDataAndReset(), [10, 11, 12]);
    });

    test('a drain keeps the stream going, so the next one is placed after',
        () async {
      final collector = VoiceDataCollector()..isRecording = true;
      await collector.addChunk(254, [1]);
      await collector.addChunk(255, [2]);
      final first = await collector.takePackets();
      await collector.addChunk(1, [3]);
      final second = await collector.takePackets();

      expect(first.map((p) => p.index), [254, 255]);
      // Packet 0 was lost between the drains; the gap shows.
      expect(second.map((p) => p.index), [257]);
    });

    test('a new recording forgets the old stream', () async {
      final collector = VoiceDataCollector()..isRecording = true;
      await collector.addChunk(200, [1]);
      collector
        ..isRecording = false
        ..reset()
        ..isRecording = true;
      await collector.addChunk(5, [2]);
      expect((await collector.takePackets()).single.index, 5);
    });
  });
}
