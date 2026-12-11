import 'dart:typed_data';

import 'package:mutex/mutex.dart';

import 'package:g1_extended/utils/lc3_stream.dart';

/// Buffers the glasses microphone (`F1 seq …` packets) for whoever opened
/// it: dictation, a yes/no question, live captions, the teleprompter.
///
/// Packets are kept by their place in the stream, so a drain hands them
/// back in order whatever order they came in. The sequence number used to
/// be unwrapped by adding 255 when the packet 255 itself showed up: off by
/// one, that packet then sorted after the 255 following it and was
/// overwritten at the next wrap, and a lost 255 broke the order for good.
class VoiceDataCollector {
  VoiceDataCollector({PacketSequence? sequence})
      : _sequence = sequence ?? PacketSequence();

  final Map<int, Uint8List> _chunks = {};
  final PacketSequence _sequence;
  final m = Mutex();

  bool _isRecording = false;

  bool get isRecording => _isRecording;

  /// Turning it on starts a new stream: the sequence of the last one means
  /// nothing to the next, which may begin anywhere.
  set isRecording(bool value) {
    if (value && !_isRecording) _sequence.reset();
    _isRecording = value;
  }

  Future<void> addChunk(int seq, List<int> data) async {
    await m.acquire();
    try {
      // A repeat keeps the first copy.
      _chunks.putIfAbsent(
        _sequence.place(seq),
        () => data is Uint8List ? data : Uint8List.fromList(data),
      );
    } finally {
      m.release();
    }
  }

  List<VoicePacket> _packets() {
    final keys = _chunks.keys.toList()..sort();
    return [for (final key in keys) VoicePacket(key, _chunks[key]!)];
  }

  static List<int> _join(List<VoicePacket> packets) => [
        for (final packet in packets) ...packet.data,
      ];

  List<int> getAllData() => _join(_packets());

  /// Everything buffered, in order, with its place in the stream; the
  /// buffer is emptied but the stream goes on, so the next drain carries on
  /// from here and a gap between the two can still be seen.
  Future<List<VoicePacket>> takePackets() async {
    await m.acquire();
    try {
      final packets = _packets();
      _chunks.clear();
      return packets;
    } finally {
      m.release();
    }
  }

  /// The packets buffered after the one at [index] (all of them for null),
  /// in order, left in the buffer: for a listener that watches the stream
  /// while the whole of it is kept for later, as the wake word's question.
  Future<List<VoicePacket>> packetsAfter(int? index) async {
    await m.acquire();
    try {
      return [
        for (final packet in _packets())
          if (index == null || packet.index > index) packet,
      ];
    } finally {
      m.release();
    }
  }

  /// Everything buffered as one block of codec bytes, emptying the buffer.
  Future<List<int>> getAllDataAndReset() async => _join(await takePackets());

  /// Get a snapshot of all buffered data without clearing the buffer.
  /// Used for periodic live transcription during ongoing recording.
  Future<List<int>> getBufferedDataSnapshot() async {
    await m.acquire();
    try {
      return getAllData();
    } finally {
      m.release();
    }
  }

  /// Drops what is buffered and forgets the stream.
  void reset() {
    _chunks.clear();
    _sequence.reset();
  }
}
