import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:g1_extended/utils/lc3_native.dart';
import 'package:g1_extended/utils/lc3_stream.dart';

/// LC3 decoding of the glasses microphone, in whichever engine asks.
///
/// Through FFI first ([Lc3Native]): it works in the interface, in the
/// background service that holds the glasses when the interface is closed,
/// and in a spawned isolate. The MethodChannel to MainActivity is only the
/// fallback for a build whose native code lacks the FFI entry points — and
/// it exists in the interface's engine alone, so in the background service
/// there is no fallback.
class LC3 {
  static const MethodChannel _channel =
      MethodChannel('fr.simonlabbe.g1extended/channel');

  /// Above this, a block is decoded on a spawned isolate: two seconds of
  /// audio take a few milliseconds, a two-minute note long enough to stall
  /// whatever the isolate is drawing or receiving meanwhile.
  static const int _inlineBytes = 200 * GlassesAudio.frameBytes;

  /// Decodes a block of LC3 frames that follow on without a gap — a capture
  /// that has ended, a recording on disk — to 16 kHz PCM16.
  static Future<Uint8List> decodeLC3(Uint8List data) async {
    if (data.isEmpty) return Uint8List(0);

    if (Lc3Native.instance != null) {
      final path = Lc3Native.libraryPath;
      if (data.length <= _inlineBytes) return decodeBlock(data, path);
      return _decodeElsewhere(data, path);
    }

    debugPrint('LC3: FFI decoder unavailable (${Lc3Native.failure}), '
        'trying the interface channel');
    return _decodeThroughChannel(data);
  }

  /// A synchronous function of its own, so that the closure sent to the
  /// new isolate captures the two arguments and nothing of an async frame.
  static Future<Uint8List> _decodeElsewhere(Uint8List data, String? path) =>
      Isolate.run(() => decodeBlock(data, path));

  /// Decodes [data] on this isolate with a decoder of its own. [libraryPath]
  /// carries a non-default library location into a spawned isolate, whose
  /// statics start empty.
  static Uint8List decodeBlock(Uint8List data, [String? libraryPath]) {
    if (libraryPath != null) Lc3Native.libraryPath = libraryPath;
    final native = Lc3Native.instance;
    if (native == null) {
      throw StateError('LC3 decoder unavailable: ${Lc3Native.failure}');
    }
    final stream = Lc3StreamDecoder(native.newDecoder());
    try {
      return stream.addBytes(data);
    } finally {
      stream.close();
    }
  }

  static Future<Uint8List> _decodeThroughChannel(Uint8List data) async {
    try {
      final Uint8List decodedData =
          await _channel.invokeMethod('decodeLC3', {'data': data});
      return decodedData;
    } on PlatformException catch (e) {
      throw 'Failed to decode LC3: ${e.message}';
    } on MissingPluginException {
      // The background service's engine: MainActivity never registered
      // the channel there.
      throw 'Failed to decode LC3: no decoder in this engine';
    }
  }
}

/// Decodes the glasses microphone while it streams, drain after drain, with
/// one decoder for the whole session.
///
/// Live captions, the teleprompter's voice mode and the yes/no question all
/// drain the microphone buffer a few times a second. With FFI the codec
/// state carries across drains and a lost packet is concealed; without it
/// each drain falls back to a one-off decode through the interface channel,
/// as before.
class Lc3LiveDecoder {
  Lc3LiveDecoder() : _stream = _open();

  final Lc3StreamDecoder? _stream;

  static Lc3StreamDecoder? _open() {
    final native = Lc3Native.instance;
    if (native == null) return null;
    try {
      return Lc3StreamDecoder(native.newDecoder());
    } catch (e) {
      debugPrint('LC3: could not open a stream decoder: $e');
      return null;
    }
  }

  /// True when decoding goes through FFI, with state kept across drains.
  bool get isStreaming => _stream != null;

  /// Decodes one drain's worth of packets, in stream order.
  Future<Uint8List> decode(List<VoicePacket> packets) async {
    if (packets.isEmpty) return Uint8List(0);
    final stream = _stream;
    if (stream != null) {
      if (stream.isClosed) return Uint8List(0);
      return stream.addPackets(packets);
    }
    final joined = BytesBuilder(copy: false);
    for (final packet in packets) {
      joined.add(packet.data);
    }
    return LC3._decodeThroughChannel(joined.takeBytes());
  }

  /// Frees the decoder. Safe to call more than once.
  void close() => _stream?.close();
}
