import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/utils/lc3_stream.dart';

/// Stands in for the native decoder: each decoded frame becomes one PCM
/// frame filled with the frame's first byte, each concealed frame one
/// filled with 0xEE, so the output says exactly what was asked of it.
class _FakeDecoder implements Lc3FrameDecoder {
  final calls = <String>[];
  bool closed = false;

  @override
  Uint8List decode(Uint8List? data, int frames, int frameBytes) {
    final out = Uint8List(frames * GlassesAudio.pcmFrameBytes);
    for (var i = 0; i < frames; i++) {
      final value = data == null ? 0xEE : data[i * frameBytes];
      out.fillRange(
        i * GlassesAudio.pcmFrameBytes,
        (i + 1) * GlassesAudio.pcmFrameBytes,
        value,
      );
    }
    calls.add(data == null ? 'conceal $frames' : 'decode $frames');
    return out;
  }

  @override
  void close() => closed = true;
}

/// A packet of [frames] 20-byte frames, frame k filled with [first] + k.
Uint8List _packet(int first, {int frames = 10}) {
  final bytes = Uint8List(frames * GlassesAudio.frameBytes);
  for (var k = 0; k < frames; k++) {
    bytes.fillRange(
        k * GlassesAudio.frameBytes, (k + 1) * GlassesAudio.frameBytes, first + k);
  }
  return bytes;
}

/// The value of each PCM frame in [pcm], in order.
List<int> _frames(Uint8List pcm) => [
      for (var i = 0; i < pcm.length; i += GlassesAudio.pcmFrameBytes) pcm[i],
    ];

void main() {
  group('PacketSequence', () {
    test('counts on past the wrap from 255 to 0', () {
      final sequence = PacketSequence();
      final places = [for (final seq in [253, 254, 255, 0, 1]) sequence.place(seq)];
      expect(places, [253, 254, 255, 256, 257]);
    });

    test('keeps counting when packet 255 itself is lost', () {
      final sequence = PacketSequence();
      final places = [for (final seq in [253, 254, 0, 1]) sequence.place(seq)];
      expect(places, [253, 254, 256, 257]);
    });

    test('wraps more than once', () {
      final sequence = PacketSequence();
      var last = 0;
      for (var n = 0; n < 1000; n++) {
        last = sequence.place(n & 0xFF);
      }
      expect(last, 999);
    });

    test('places a late packet behind, and a repeat on itself', () {
      final sequence = PacketSequence();
      sequence.place(254);
      sequence.place(1); // 257
      expect(sequence.place(255), 255);
      expect(sequence.place(1), 257);
      expect(sequence.place(2), 258);
    });

    test('starts afresh after reset', () {
      final sequence = PacketSequence()..place(200);
      sequence.reset();
      expect(sequence.place(3), 3);
    });

    // Packets every 100 ms, then [lost] packets that never arrive while the
    // glasses keep numbering them, then the stream carries on.
    for (final lost in [127, 130, 255, 300]) {
      test('carries on after $lost lost packets instead of calling the rest '
          'late', () {
        var now = Duration.zero;
        final sequence = PacketSequence(clock: () => now);
        final places = <int>[];
        for (var n = 0; n < 50 + lost + 300; n++) {
          now += const Duration(milliseconds: 100);
          if (n >= 50 && n < 50 + lost) continue;
          places.add(sequence.place(n & 0xFF));
        }

        // Every packet after the gap is ahead of the one before it.
        for (var i = 1; i < places.length; i++) {
          expect(places[i], greaterThan(places[i - 1]), reason: 'packet $i');
        }
        // Up to 255 lost the gap is measured exactly; beyond, 256 short.
        final jump = lost + 1;
        expect(places[50] - places[49],
            jump <= 256 ? jump : (jump - 1) % 256 + 1);

        final stream = Lc3StreamDecoder(_FakeDecoder());
        stream.addPackets(
            [for (final index in places) VoicePacket(index, _packet(1))]);
        expect(stream.droppedPackets, 0);
      });
    }

    test('a packet behind the newest is still late while packets flow', () {
      var now = Duration.zero;
      final sequence = PacketSequence(clock: () => now);
      sequence.place(10);
      now += const Duration(milliseconds: 100);
      sequence.place(12);
      now += const Duration(milliseconds: 100);
      expect(sequence.place(11), 11);
    });
  });

  group('Lc3StreamDecoder', () {
    test('decodes whole packets frame by frame', () {
      final fake = _FakeDecoder();
      final stream = Lc3StreamDecoder(fake);
      final pcm = stream.addPackets([
        VoicePacket(0, _packet(10)),
        VoicePacket(1, _packet(20)),
      ]);
      expect(_frames(pcm), [for (var k = 0; k < 10; k++) 10 + k,
                            for (var k = 0; k < 10; k++) 20 + k]);
      expect(stream.concealedFrames, 0);
    });

    test('carries the decoder over from one drain to the next', () {
      final fake = _FakeDecoder();
      final stream = Lc3StreamDecoder(fake);
      stream.addPackets([VoicePacket(5, _packet(0))]);
      stream.addPackets([VoicePacket(6, _packet(0))]);
      expect(fake.closed, isFalse);
      expect(stream.concealedFrames, 0);
    });

    test('conceals a lost packet for as long as it lasted', () {
      final fake = _FakeDecoder();
      final stream = Lc3StreamDecoder(fake);
      final pcm = stream.addPackets([
        VoicePacket(0, _packet(10)),
        VoicePacket(2, _packet(30)),
      ]);
      final frames = _frames(pcm);
      expect(frames.length, 30);
      expect(frames.sublist(10, 20), List.filled(10, 0xEE));
      expect(frames.sublist(20), [for (var k = 0; k < 10; k++) 30 + k]);
      expect(stream.concealedFrames, 10);
    });

    test('notices a loss between two drains', () {
      final stream = Lc3StreamDecoder(_FakeDecoder());
      stream.addPackets([VoicePacket(254, _packet(0))]);
      final pcm = stream.addPackets([VoicePacket(256, _packet(0))]);
      expect(_frames(pcm).take(10), List.filled(10, 0xEE));
    });

    test('caps concealment of a long dropout', () {
      final stream = Lc3StreamDecoder(_FakeDecoder(), maxConcealedFrames: 25);
      final pcm = stream.addPackets([
        VoicePacket(0, _packet(0)),
        VoicePacket(100, _packet(0)),
      ]);
      expect(_frames(pcm).length, 10 + 25 + 10);
      expect(stream.concealedFrames, 25);
    });

    test('sizes a concealed packet from the packets actually received', () {
      final stream = Lc3StreamDecoder(_FakeDecoder());
      final pcm = stream.addPackets([
        VoicePacket(0, _packet(0, frames: 4)),
        VoicePacket(2, _packet(0, frames: 4)),
      ]);
      expect(stream.concealedFrames, 4);
      expect(_frames(pcm).length, 12);
    });

    test('does not conceal anything before the first packet', () {
      final stream = Lc3StreamDecoder(_FakeDecoder());
      stream.addPackets([VoicePacket(42, _packet(0))]);
      expect(stream.concealedFrames, 0);
    });

    test('drops a packet that arrives after a later one was decoded', () {
      final stream = Lc3StreamDecoder(_FakeDecoder());
      stream.addPackets([VoicePacket(3, _packet(0))]);
      final pcm = stream.addPackets([
        VoicePacket(2, _packet(50)),
        VoicePacket(3, _packet(60)),
        VoicePacket(4, _packet(70)),
      ]);
      expect(_frames(pcm), [for (var k = 0; k < 10; k++) 70 + k]);
      expect(stream.droppedPackets, 2);
    });

    test('joins a frame split across two packets', () {
      final stream = Lc3StreamDecoder(_FakeDecoder());
      final all = _packet(1, frames: 3); // 60 bytes, frames 1, 2, 3
      final pcm1 = stream.addPackets([
        VoicePacket(0, Uint8List.sublistView(all, 0, 30)),
      ]);
      final pcm2 = stream.addPackets([
        VoicePacket(1, Uint8List.sublistView(all, 30)),
      ]);
      expect(_frames(pcm1), [1]);
      expect(_frames(pcm2), [2, 3]);
      expect(stream.droppedBytes, 0);
    });

    test('drops the half frame a lost packet would have finished', () {
      final stream = Lc3StreamDecoder(_FakeDecoder());
      final pcm = stream.addPackets([
        VoicePacket(0, Uint8List.fromList(List.filled(30, 7))),
        VoicePacket(2, _packet(40, frames: 1)),
      ]);
      // One frame of packet 0, the gap, then packet 2 frame-aligned again.
      final frames = _frames(pcm);
      expect(frames.first, 7);
      expect(frames.last, 40);
      expect(stream.droppedBytes, 10);
    });

    test('addBytes decodes a stored block and drops a trailing half frame',
        () {
      final fake = _FakeDecoder();
      final stream = Lc3StreamDecoder(fake);
      final bytes = Uint8List(45)..fillRange(0, 45, 9);
      expect(_frames(stream.addBytes(bytes)), [9, 9]);
      stream.close();
      expect(stream.droppedBytes, 5);
      expect(fake.closed, isTrue);
    });

    test('decodes nothing once closed', () {
      final stream = Lc3StreamDecoder(_FakeDecoder())..close();
      expect(() => stream.addBytes(_packet(0)), throwsStateError);
    });
  });
}
