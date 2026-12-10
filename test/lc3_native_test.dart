import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/utils/lc3.dart';
import 'package:g1_extended/utils/lc3_native.dart';
import 'package:g1_extended/utils/lc3_stream.dart';

const _cppDir = 'android/app/src/main/cpp';

/// Builds liblc3 and lc3_ffi.c for the machine running the tests, from the
/// very sources the APK compiles, so the FFI binding and the stream logic
/// meet the real codec here. Null when there is no C compiler.
String? _buildHostLibrary() {
  final out = Directory.systemTemp.createTempSync('g1x-lc3-');
  final library = '${out.path}/liblc3host.so';
  final sources = [
    'lc3_ffi.c',
    ...Directory('$_cppDir/liblc3')
        .listSync()
        .map((f) => f.path)
        .where((p) => p.endsWith('.c'))
        .map((p) => p.substring(_cppDir.length + 1)),
  ];
  try {
    final result = Process.runSync(
      'cc',
      ['-std=c11', '-O2', '-fPIC', '-shared', '-Iinclude', '-o', library,
        ...sources, '-lm'],
      workingDirectory: _cppDir,
    );
    if (result.exitCode != 0) {
      stderr.writeln('liblc3 did not build for the host:\n${result.stderr}');
      return null;
    }
    return library;
  } on ProcessException {
    return null;
  }
}

/// liblc3's encoder, bound only here: the app never encodes.
class _Encoder {
  _Encoder(String path) {
    final lib = DynamicLibrary.open(path);
    final size = lib.lookupFunction<Uint32 Function(Int32, Int32),
        int Function(int, int)>('lc3_encoder_size');
    final setup = lib.lookupFunction<
        Pointer<Void> Function(Int32, Int32, Int32, Pointer<Void>),
        Pointer<Void> Function(int, int, int, Pointer<Void>)>(
      'lc3_setup_encoder',
    );
    _encode = lib.lookupFunction<
        Int32 Function(Pointer<Void>, Int32, Pointer<Int16>, Int32, Int32,
            Pointer<Uint8>),
        int Function(Pointer<Void>, int, Pointer<Int16>, int, int,
            Pointer<Uint8>)>('lc3_encode');
    _mem = calloc<Uint8>(size(10000, 16000)).cast();
    _handle = setup(10000, 16000, 0, _mem);
  }

  late final int Function(
      Pointer<Void>, int, Pointer<Int16>, int, int, Pointer<Uint8>) _encode;
  late final Pointer<Void> _mem;
  late final Pointer<Void> _handle;

  /// [pcm] in 160-sample frames to 20-byte LC3 frames.
  Uint8List encode(Int16List pcm) {
    final frames = pcm.length ~/ GlassesAudio.frameSamples;
    final out = BytesBuilder();
    final input = calloc<Int16>(GlassesAudio.frameSamples);
    final frame = calloc<Uint8>(GlassesAudio.frameBytes);
    try {
      for (var i = 0; i < frames; i++) {
        input.asTypedList(GlassesAudio.frameSamples).setRange(
            0,
            GlassesAudio.frameSamples,
            pcm,
            i * GlassesAudio.frameSamples);
        // 0 is LC3_PCM_FORMAT_S16.
        final r = _encode(
            _handle, 0, input, 1, GlassesAudio.frameBytes, frame);
        expect(r, 0);
        out.add(frame.asTypedList(GlassesAudio.frameBytes));
      }
    } finally {
      calloc.free(input);
      calloc.free(frame);
    }
    return out.takeBytes();
  }

  void close() => calloc.free(_mem);
}

Int16List _samples(Uint8List pcm) =>
    pcm.buffer.asInt16List(pcm.offsetInBytes, pcm.length ~/ 2);

double _rms(Int16List samples) {
  if (samples.isEmpty) return 0;
  var sum = 0.0;
  for (final s in samples) {
    sum += s * s;
  }
  return math.sqrt(sum / samples.length);
}

void main() {
  group('the FFI names', () {
    // Bound by name at run time: a typo on either side is a decoder that is
    // silently unavailable on the phone, and nothing else would notice.
    test('every function Dart looks up is exported by lc3_ffi.c', () {
      final dart = File('lib/utils/lc3_native.dart').readAsStringSync();
      final c = File('$_cppDir/lc3_ffi.c').readAsStringSync();
      final looked = RegExp(r"'(g1x_\w+)'")
          .allMatches(dart)
          .map((m) => m.group(1)!)
          .toSet();
      expect(looked, hasLength(4));
      for (final name in looked) {
        expect(c, matches(RegExp('G1X_EXPORT [^(]*\\b$name\\(')),
            reason: name);
      }
    });

    test('lc3_ffi.c is built into liblc3.so', () {
      final cmake = File('$_cppDir/CMakeLists.txt').readAsStringSync();
      expect(cmake, contains('project("lc3")'));
      expect(cmake, contains('lc3_ffi.c'));
      expect(Lc3Native.androidLibrary, 'liblc3.so');
    });
  });

  final library = _buildHostLibrary();
  final skip = library == null ? 'no C compiler to build liblc3 here' : null;

  group('the real codec, built for the host', () {
    late _Encoder encoder;
    late Uint8List encoded;
    late Int16List source;

    setUpAll(() {
      Lc3Native.libraryPath = library;
      encoder = _Encoder(library!);
      // One second of a 440 Hz tone, the codec's minimum bitrate the
      // glasses use.
      source = Int16List.fromList([
        for (var i = 0; i < GlassesAudio.sampleRate; i++)
          (8000 * math.sin(2 * math.pi * 440 * i / GlassesAudio.sampleRate))
              .round(),
      ]);
      encoded = encoder.encode(source);
    });

    tearDownAll(() {
      encoder.close();
      Lc3Native.libraryPath = null;
      File(library!).parent.deleteSync(recursive: true);
    });

    test('decodes a block to the tone it was', () {
      expect(encoded.length, 100 * GlassesAudio.frameBytes);
      final pcm = LC3.decodeBlock(encoded);
      expect(pcm.length, 100 * GlassesAudio.pcmFrameBytes);

      final decoded = _samples(pcm);
      // Past the codec's start-up delay, the level is that of the tone...
      final steady = Int16List.sublistView(decoded, 1600);
      expect(_rms(steady), closeTo(_rms(source), _rms(source) * 0.3));
      // ...and so is the pitch: 880 zero crossings a second.
      var crossings = 0;
      for (var i = 1; i < steady.length; i++) {
        if ((steady[i - 1] < 0) != (steady[i] < 0)) crossings++;
      }
      final perSecond = crossings * GlassesAudio.sampleRate / steady.length;
      expect(perSecond, closeTo(880, 40));
    }, skip: skip);

    test('decoding drain after drain gives exactly the one-block result', () {
      final whole = LC3.decodeBlock(encoded);

      final stream = Lc3StreamDecoder(Lc3Native.instance!.newDecoder());
      final out = BytesBuilder();
      // Ten packets, drained three, then four, then three at a time.
      final packets = [
        for (var p = 0; p < 10; p++)
          VoicePacket(p, Uint8List.sublistView(encoded, p * 200, p * 200 + 200)),
      ];
      out.add(stream.addPackets(packets.sublist(0, 3)));
      out.add(stream.addPackets(packets.sublist(3, 7)));
      out.add(stream.addPackets(packets.sublist(7)));
      stream.close();

      expect(out.takeBytes(), whole);
    }, skip: skip);

    test('a fresh decoder per drain, as before, does not', () {
      final whole = LC3.decodeBlock(encoded);
      final out = BytesBuilder()
        ..add(LC3.decodeBlock(Uint8List.sublistView(encoded, 0, 600)))
        ..add(LC3.decodeBlock(Uint8List.sublistView(encoded, 600)));
      expect(out.takeBytes(), isNot(whole));
    }, skip: skip);

    test('a lost packet is concealed and the stream keeps its length', () {
      final stream = Lc3StreamDecoder(Lc3Native.instance!.newDecoder());
      final pcm = stream.addPackets([
        for (var p = 0; p < 10; p++)
          if (p != 5)
            VoicePacket(
                p, Uint8List.sublistView(encoded, p * 200, p * 200 + 200)),
      ]);
      stream.close();

      expect(pcm.length, 100 * GlassesAudio.pcmFrameBytes);
      expect(stream.concealedFrames, 10);
      // The concealment carries the tone into the gap rather than cutting
      // to silence at once.
      final gap = Int16List.sublistView(_samples(pcm), 50 * 160, 52 * 160);
      expect(_rms(gap), greaterThan(_rms(source) * 0.1));
      // And decoding resumes: the last packet is the tone again.
      final after = Int16List.sublistView(_samples(pcm), 90 * 160);
      expect(_rms(after), closeTo(_rms(source), _rms(source) * 0.4));
    }, skip: skip);

    test('a long block is decoded on another isolate, with the same result',
        () async {
      final long = Uint8List.fromList([for (var i = 0; i < 5; i++) ...encoded]);
      final elsewhere = await LC3.decodeLC3(long);
      expect(elsewhere, LC3.decodeBlock(long));
      expect(elsewhere.length, 500 * GlassesAudio.pcmFrameBytes);
    }, skip: skip);

    test('a frame size the codec cannot take is refused, not decoded', () {
      final decoder = Lc3Native.instance!.newDecoder();
      addTearDown(decoder.close);
      expect(() => decoder.decode(Uint8List(10), 1, 10), throwsStateError);
    }, skip: skip);

    test('the live decoder streams through FFI when the library loads', () {
      final live = Lc3LiveDecoder();
      addTearDown(live.close);
      expect(live.isStreaming, isTrue);
    }, skip: skip);
  });
}
