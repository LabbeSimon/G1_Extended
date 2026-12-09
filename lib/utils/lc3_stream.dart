import 'dart:math' as math;
import 'dart:typed_data';

/// The glasses microphone, as it arrives: LC3 at 16 kHz, 10 ms frames of 20
/// bytes, ten frames to a `F1 seq …` packet.
///
/// Analysed in firmware 1.6.6: a live packet is `F1 | seq | 200 bytes`, ten
/// whole frames, one packet per 100 ms of audio — ten a second. Recordings
/// fetched from the glasses' flash are the same frames, joined end to end
/// and cut into 190-byte chunks, so there a frame can straddle two chunks.
class GlassesAudio {
  GlassesAudio._();

  static const int sampleRate = 16000;
  static const int frameBytes = 20;
  static const int frameSamples = 160;

  /// Bytes of PCM16 one frame decodes to.
  static const int pcmFrameBytes = frameSamples * 2;

  /// What one packet carries when nothing tells us otherwise.
  static const int framesPerPacket = 10;
}

/// One microphone packet's codec bytes, at its place in the stream.
class VoicePacket {
  const VoicePacket(this.index, this.data);

  /// Position in the stream, counting the wraps of the one-byte sequence
  /// number — see [PacketSequence].
  final int index;
  final Uint8List data;
}

/// Turns the one-byte sequence number of `F1` packets into a position that
/// keeps counting past 255.
///
/// The sequence wraps from 255 to 0. A packet is placed at the distance
/// nearest to the newest one seen: up to 127 ahead is new (more than one
/// ahead means packets were lost in between), up to 128 behind is a late
/// arrival, zero is a repeat. Nothing here assumes the packet 255 arrives,
/// which is what the wrap used to hinge on.
///
/// Analysed in firmware 1.6.6, the number is one counter for the life of
/// the glasses: it is never set back to zero between two sessions, so a
/// stream starts anywhere and [reset] is needed at every new one. It is
/// taken when a packet is sent, not when its audio is captured: a missing
/// number is a packet lost on the way to the phone, but audio the glasses
/// dropped themselves leaves no gap in the numbers (see [Lc3StreamDecoder]).
///
/// The number also moves on at every send the glasses attempt, whether it
/// reaches the phone or not (same analysis). After 127 lost packets or
/// more, the next one that arrives is 128 or more ahead, which the nearest
/// distance alone reads as behind: it, and everything after it for up to
/// another 12.8 s, would be taken for late arrivals and thrown away. So the
/// time a packet arrives counts too. Packets come ten a second and the link
/// delivers them in order; after [stallAfter] with nothing at all, a number
/// at or behind the newest is not a straggler but the counter having gone
/// round, and it is placed ahead. A gap of 256 packets or more still looks
/// 256 shorter than it was, which costs nothing: whatever its length, a
/// gap that long is concealed with the same capped silence.
class PacketSequence {
  PacketSequence({
    Duration Function()? clock,
    this.stallAfter = const Duration(seconds: 1),
  }) : _clock = clock ?? _monotonic;

  static final Stopwatch _watch = Stopwatch()..start();
  static Duration _monotonic() => _watch.elapsed;

  final Duration Function() _clock;

  /// How long without any packet before a number at or behind the newest is
  /// read as the counter having wrapped rather than as a late packet.
  final Duration stallAfter;

  int? _newest;
  Duration? _lastArrival;

  /// Places a packet carrying [seq] (only its low byte counts).
  int place(int seq) {
    final now = _clock();
    final lastArrival = _lastArrival;
    _lastArrival = now;

    final newest = _newest;
    final byte = seq & 0xFF;
    if (newest == null) {
      _newest = byte;
      return byte;
    }
    var delta = ((byte - newest + 128) & 0xFF) - 128;
    if (delta <= 0 &&
        lastArrival != null &&
        now - lastArrival > stallAfter) {
      delta += 256;
    }
    final index = newest + delta;
    if (delta > 0) _newest = index;
    return index;
  }

  /// Forgets the stream: the next packet starts a new one.
  void reset() {
    _newest = null;
    _lastArrival = null;
  }
}

/// Decodes LC3 frames with one decoder kept for the whole stream.
///
/// Implemented natively in production (see lc3_native.dart); the logic around
/// it is pure Dart and tested against a fake.
abstract class Lc3FrameDecoder {
  /// Decodes [frames] consecutive frames of [frameBytes] from [data], or,
  /// with [data] null, conceals [frames] frames that never arrived. Returns
  /// 16-bit little-endian mono PCM, [GlassesAudio.pcmFrameBytes] per frame.
  Uint8List decode(Uint8List? data, int frames, int frameBytes);

  /// Releases the decoder. Nothing may be decoded afterwards.
  void close();
}

/// Cuts the microphone stream into frames, notices what went missing, and
/// hands both to one long-lived decoder.
///
/// Decoding each drained chunk on a fresh decoder, as everything did before,
/// restarts the codec at every boundary — a few times a second during live
/// captions — and a lost packet simply vanished, its neighbours glued
/// together. Here the decoder carries over, a gap is concealed for as long
/// as it lasted (up to [maxConcealedFrames]), and the bytes of a frame split
/// across two packets are joined.
///
/// Only losses on the link can be concealed. Analysed in firmware 1.6.6,
/// the glasses queue ten packets (one second); when the link falls further
/// behind they drop the oldest, and while the stream is paused with `1C`
/// nothing is sent at all — and the sequence number skips neither time,
/// since it is given at sending. That audio is gone without a trace: the
/// packets on either side of it decode as if they followed on.
class Lc3StreamDecoder {
  Lc3StreamDecoder(
    this._decoder, {
    this.frameBytes = GlassesAudio.frameBytes,
    this.maxConcealedFrames = 50,
  });

  final Lc3FrameDecoder _decoder;
  final int frameBytes;

  /// The longest gap filled in, in frames. 50 is half a second: the codec's
  /// concealment has faded to silence well before, and a dropout of several
  /// seconds is not worth as many seconds of nothing handed to a recogniser.
  final int maxConcealedFrames;

  int? _lastIndex;
  Uint8List _carry = Uint8List(0);
  int _framesPerPacket = GlassesAudio.framesPerPacket;
  bool _closed = false;

  /// Frames filled in for packets that never arrived.
  int concealedFrames = 0;

  /// Packets that came after a later one had already been decoded, or twice.
  int droppedPackets = 0;

  /// Bytes that never made up a whole frame.
  int droppedBytes = 0;

  bool get isClosed => _closed;

  /// Decodes [packets], which must be in stream order, and returns their PCM.
  Uint8List addPackets(Iterable<VoicePacket> packets) {
    _checkOpen();
    final out = BytesBuilder(copy: false);
    for (final packet in packets) {
      final last = _lastIndex;
      if (last != null && packet.index <= last) {
        // Too late: what followed it has been decoded already.
        droppedPackets++;
        continue;
      }
      if (last != null && packet.index > last + 1) {
        _conceal(packet.index - last - 1, out);
      }
      _lastIndex = packet.index;
      if (packet.data.length >= frameBytes) {
        _framesPerPacket = (packet.data.length / frameBytes).round();
      }
      _decodeBytes(packet.data, out);
    }
    return out.takeBytes();
  }

  /// Decodes bytes known to follow on without a gap — a recording that was
  /// stored as one block.
  Uint8List addBytes(Uint8List data) {
    _checkOpen();
    final out = BytesBuilder(copy: false);
    _decodeBytes(data, out);
    return out.takeBytes();
  }

  /// Ends the stream and frees the decoder. An incomplete last frame is
  /// counted in [droppedBytes].
  void close() {
    if (_closed) return;
    _closed = true;
    droppedBytes += _carry.length;
    _carry = Uint8List(0);
    _decoder.close();
  }

  void _conceal(int missingPackets, BytesBuilder out) {
    // The half frame waiting for its other half will not get it: the
    // packet that had it is the one lost.
    droppedBytes += _carry.length;
    _carry = Uint8List(0);

    final frames =
        math.min(missingPackets * _framesPerPacket, maxConcealedFrames);
    if (frames <= 0) return;
    out.add(_decoder.decode(null, frames, frameBytes));
    concealedFrames += frames;
  }

  void _decodeBytes(Uint8List data, BytesBuilder out) {
    final Uint8List bytes;
    if (_carry.isEmpty) {
      bytes = data;
    } else {
      bytes = Uint8List(_carry.length + data.length)
        ..setRange(0, _carry.length, _carry)
        ..setRange(_carry.length, _carry.length + data.length, data);
    }
    final frames = bytes.length ~/ frameBytes;
    final whole = frames * frameBytes;
    if (frames > 0) {
      out.add(_decoder.decode(
        Uint8List.sublistView(bytes, 0, whole),
        frames,
        frameBytes,
      ));
    }
    _carry = Uint8List.fromList(Uint8List.sublistView(bytes, whole));
  }

  void _checkOpen() {
    if (_closed) throw StateError('LC3 stream already closed');
  }
}
