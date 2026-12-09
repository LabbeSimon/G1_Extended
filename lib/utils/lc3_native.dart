import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'package:g1_extended/utils/lc3_stream.dart';

typedef _FrameSamplesNative = Int32 Function();
typedef _FrameSamplesDart = int Function();
typedef _NewNative = Pointer<Void> Function();
typedef _FreeNative = Void Function(Pointer<Void>);
typedef _FreeDart = void Function(Pointer<Void>);
typedef _DecodeNative = Int32 Function(
    Pointer<Void>, Pointer<Uint8>, Int32, Int32, Pointer<Int16>);
typedef _DecodeDart = int Function(
    Pointer<Void>, Pointer<Uint8>, int, int, Pointer<Int16>);

/// The LC3 decoder in liblc3.so, reached through dart:ffi.
///
/// The library is the one the app already builds (android/app/src/main/cpp)
/// and the functions are those of lc3_ffi.c. Unlike the MethodChannel in
/// MainActivity, which exists only in the interface's engine, FFI needs
/// nothing registered: it works in the background service's engine, in an
/// isolate spawned to decode a long recording, anywhere the audio is.
class Lc3Native {
  Lc3Native._(DynamicLibrary library)
      : _frameSamples = library.lookupFunction<_FrameSamplesNative,
            _FrameSamplesDart>('g1x_lc3_frame_samples'),
        _new = library.lookupFunction<_NewNative, _NewNative>(
            'g1x_lc3_decoder_new'),
        _free = library
            .lookupFunction<_FreeNative, _FreeDart>('g1x_lc3_decoder_free'),
        _decode = library
            .lookupFunction<_DecodeNative, _DecodeDart>('g1x_lc3_decode');

  final _FrameSamplesDart _frameSamples;
  final _NewNative _new;
  final _FreeDart _free;
  final _DecodeDart _decode;

  /// The library's name inside the APK, as CMake builds it.
  static const String androidLibrary = 'liblc3.so';

  /// Where to load the library from; null means [androidLibrary] on Android
  /// and nothing elsewhere. Tests point it at a build for the host.
  static String? libraryPath;

  static Lc3Native? _loaded;
  static String? _loadedFrom;
  static Object? _failure;
  static String? _failedFor;

  /// The decoder for this isolate, or null when it cannot be loaded — on a
  /// desktop test run, or an APK whose native code predates lc3_ffi.c.
  ///
  /// Each isolate loads its own handle; the library itself is mapped once
  /// per process.
  static Lc3Native? get instance {
    final path = libraryPath ?? (Platform.isAndroid ? androidLibrary : null);
    if (path == null) return null;
    if (_loaded != null && _loadedFrom == path) return _loaded;
    if (_failedFor == path) return null;
    try {
      _loaded = Lc3Native._(DynamicLibrary.open(path));
      _loadedFrom = path;
      return _loaded;
    } catch (e) {
      _failure = e;
      _failedFor = path;
      return null;
    }
  }

  /// Why [instance] is null, for the log.
  static Object? get failure => _failure;

  /// A decoder for one stream. Close it when the stream ends.
  NativeLc3Decoder newDecoder() {
    final handle = _new();
    if (handle == nullptr) {
      throw StateError('The LC3 decoder could not be allocated');
    }
    return NativeLc3Decoder._(this, handle);
  }
}

/// One liblc3 decoder, alive for as long as its stream.
class NativeLc3Decoder implements Lc3FrameDecoder {
  NativeLc3Decoder._(this._native, this._handle)
      : _samples = _native._frameSamples();

  final Lc3Native _native;
  Pointer<Void> _handle;
  final int _samples;

  /// Frames concealed by the codec itself — lost, or not decodable.
  int concealed = 0;

  @override
  Uint8List decode(Uint8List? data, int frames, int frameBytes) {
    if (_handle == nullptr) throw StateError('LC3 decoder already closed');
    if (frames <= 0) return Uint8List(0);

    final sampleCount = frames * _samples;
    final pcm = calloc<Int16>(sampleCount);
    Pointer<Uint8> input = nullptr;
    try {
      if (data != null) {
        final length = frames * frameBytes;
        if (data.length < length) {
          throw ArgumentError('$frames frames need $length bytes, '
              'got ${data.length}');
        }
        input = calloc<Uint8>(length);
        input.asTypedList(length).setRange(0, length, data);
      }
      final result = _native._decode(_handle, input, frameBytes, frames, pcm);
      if (result < 0) {
        throw StateError('LC3 decoding refused $frames frames of '
            '$frameBytes bytes');
      }
      concealed += result;
      // Copied out: the native buffer is freed below.
      return Uint8List.fromList(pcm.cast<Uint8>().asTypedList(sampleCount * 2));
    } finally {
      calloc.free(pcm);
      if (input != nullptr) calloc.free(input);
    }
  }

  @override
  void close() {
    if (_handle == nullptr) return;
    _native._free(_handle);
    _handle = nullptr;
  }
}
