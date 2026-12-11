import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';

/// Where a spoken question ends, when nothing is released to say so.
///
/// A left hold ends with its release. After the wake word there is no
/// release: the question is over once the wearer has spoken and then been
/// quiet for [trailingSilence]. Loudness is measured over 100 ms frames
/// against the quietest frame of the last three seconds: speech always has
/// gaps between its words, so that frame is the room, and a noisy street
/// raises the bar rather than counting as speech.
class SpeechEndpoint {
  SpeechEndpoint({
    this.noSpeechWithin = const Duration(seconds: 6),
    this.trailingSilence = const Duration(milliseconds: 1200),
    this.maxLength = const Duration(seconds: 15),
    this.minSpeech = const Duration(milliseconds: 300),
  });

  /// Nothing said by then: the wake word was a false alarm, or the wearer
  /// changed their mind.
  final Duration noSpeechWithin;

  /// The pause that ends a question.
  final Duration trailingSilence;

  /// The longest question, whatever happens.
  final Duration maxLength;

  /// Speech shorter than this is a click or a cough, not a question.
  final Duration minSpeech;

  static const int _sampleRate = 16000;
  static const int _frameSamples = _sampleRate ~/ 10;

  /// A frame counts as speech this many times above the noise floor…
  static const double _speechRatio = 3.0;

  /// …and above this absolute level (of 32768), so that a silent
  /// microphone's tiny floor does not make every breath speech.
  static const double _minSpeechLevel = 300;

  /// Frames over which the quietest one is taken for the room.
  static const int _floorFrames = 30;

  final List<int> _carry = [];
  final ListQueue<double> _recent = ListQueue();
  int _frames = 0;
  int _speechFrames = 0;
  int _silentAfterSpeech = 0;

  int get _frameMs => 100;
  int get elapsedMs => _frames * _frameMs;

  /// True once enough speech was heard for a question.
  bool get heardSpeech => _speechFrames * _frameMs >= minSpeech.inMilliseconds;

  /// Feeds 16 kHz mono PCM16 and says whether the question is over.
  EndpointState add(Uint8List pcm) {
    final data = ByteData.sublistView(pcm);
    for (var i = 0; i + 1 < pcm.length; i += 2) {
      _carry.add(data.getInt16(i, Endian.little));
      if (_carry.length == _frameSamples) {
        _frame(_carry);
        _carry.clear();
      }
    }
    return state;
  }

  EndpointState get state {
    if (elapsedMs >= maxLength.inMilliseconds) {
      return heardSpeech ? EndpointState.ended : EndpointState.nothingSaid;
    }
    if (!heardSpeech) {
      return elapsedMs >= noSpeechWithin.inMilliseconds
          ? EndpointState.nothingSaid
          : EndpointState.listening;
    }
    return _silentAfterSpeech * _frameMs >= trailingSilence.inMilliseconds
        ? EndpointState.ended
        : EndpointState.listening;
  }

  void _frame(List<int> samples) {
    var sum = 0.0;
    for (final s in samples) {
      sum += s * s;
    }
    final level = math.sqrt(sum / samples.length);
    _frames++;

    _recent.addLast(level);
    if (_recent.length > _floorFrames) _recent.removeFirst();
    final floor = _recent.reduce(math.min);
    final threshold = math.max(_minSpeechLevel, floor * _speechRatio);
    if (level >= threshold) {
      _speechFrames++;
      _silentAfterSpeech = 0;
    } else if (_speechFrames > 0) {
      _silentAfterSpeech++;
    }
  }
}

enum EndpointState {
  /// Still listening.
  listening,

  /// Speech, then the pause that ends it.
  ended,

  /// No speech at all in time.
  nothingSaid,
}
