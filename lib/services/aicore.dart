import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Whether Gemini Nano can answer on this phone, as AICore reports it.
enum AiCoreStatus {
  /// Downloaded and ready.
  available,

  /// Supported here, but the model is not on the phone yet.
  downloadable,

  /// Android is fetching the model.
  downloading,

  /// Not on this phone: unsupported device, unlocked bootloader, AICore
  /// missing or not configured yet — or this build has no plugin.
  unavailable;

  static AiCoreStatus parse(Object? raw) => switch (raw) {
        'available' => available,
        'downloadable' => downloadable,
        'downloading' => downloading,
        _ => unavailable,
      };
}

/// Why AICore gave no answer, in terms the wearer can act on.
enum AiCoreProblem {
  unavailable('On-device AI is not available on this phone'),
  notDownloaded('Download the on-device model in the app first'),
  downloading('The on-device model is still downloading'),
  background('On-device AI only answers while the app is open'),
  busy('On-device AI is busy, ask again'),
  quota('On-device AI has reached its limit, try later'),
  tooLong('Too long for on-device AI, start a new question'),
  refused('On-device AI declined to answer'),
  needsUpdate('Update Android and AICore for on-device AI'),
  noSpace('Not enough storage for the on-device model'),
  cancelled('Cancelled'),
  timeout('On-device AI did not answer in time'),
  empty('On-device AI gave an empty answer'),
  keptAsking('On-device AI kept asking'),
  failed('On-device AI could not answer');

  const AiCoreProblem(this.lensText);

  /// What the lens says when nothing else answers instead.
  final String lensText;
}

/// A failure of the AICore plugin, with what it means.
class AiCoreException implements Exception {
  final AiCoreProblem problem;

  /// ML Kit's GenAiException code, when the failure came from ML Kit.
  final int? errorCode;
  final String? message;

  const AiCoreException(this.problem, {this.errorCode, this.message});

  @override
  String toString() =>
      'AiCoreException(${problem.name}, code $errorCode: $message)';
}

/// One turn of a conversation with the on-device model.
typedef AiCoreMessage = ({bool fromModel, String text});

/// Gemini Nano on the phone, through the aicore plugin (packages/aicore),
/// which wraps the ML Kit GenAI Prompt API.
///
/// The model runs inside Android's AICore system service: no key, no
/// network once downloaded, and the text never leaves the phone. Android
/// only lets it answer an app that is in the foreground; from the
/// background service with the phone pocketed, a request may be refused
/// ([AiCoreProblem.background]).
class AiCore {
  AiCore._();
  static final AiCore instance = AiCore._();

  @visibleForTesting
  static const MethodChannel channel =
      MethodChannel('fr.simonlabbe.g1extended/aicore');

  /// ML Kit's GenAiException.ErrorCode values the app tells apart.
  @visibleForTesting
  static const int requestProcessingError = 4,
      cancelledCode = 7,
      notAvailable = 8,
      busyCode = 9,
      responseProcessingError = 11,
      requestTooLarge = 12,
      responseGenerationError = 15,
      perAppQuotaExceeded = 27,
      backgroundUseBlocked = 30,
      notEnoughDiskSpace = 501,
      needsSystemUpdate = 604,
      featureNotFound = 606,
      aiCoreIncompatible = -101;

  /// How long a status check may take: AICore is bound on first use.
  static const Duration statusTimeout = Duration(seconds: 10);

  bool _listening = false;
  int _nextId = 0;
  final Map<String, void Function(String chunk)> _chunks = {};
  void Function(int downloaded, int total)? _progress;

  void _listen() {
    if (_listening) return;
    _listening = true;
    channel.setMethodCallHandler(_fromPlatform);
  }

  Future<void> _fromPlatform(MethodCall call) async {
    final args = call.arguments;
    if (args is! Map) return;
    switch (call.method) {
      case 'chunk':
        final text = args['text'];
        if (text is String) _chunks[args['id']]?.call(text);
      case 'downloadProgress':
        final downloaded = args['downloaded'];
        final total = args['total'];
        _progress?.call(
          downloaded is int ? downloaded : 0,
          total is int ? total : 0,
        );
    }
  }

  /// Whether the model can answer here. Never throws: anything that goes
  /// wrong asking means it cannot.
  Future<AiCoreStatus> status() async {
    try {
      final raw =
          await channel.invokeMethod<String>('status').timeout(statusTimeout);
      return AiCoreStatus.parse(raw);
    } on MissingPluginException {
      return AiCoreStatus.unavailable;
    } catch (e) {
      debugPrint('AiCore: no status: $e');
      return AiCoreStatus.unavailable;
    }
  }

  /// Has Android fetch the model; [onProgress] gets bytes downloaded and
  /// the total (0 when not known yet). Throws [AiCoreException].
  Future<void> download({
    void Function(int downloaded, int total)? onProgress,
  }) async {
    _listen();
    _progress = onProgress;
    try {
      await channel.invokeMethod<bool>('download');
    } on MissingPluginException {
      throw const AiCoreException(AiCoreProblem.unavailable);
    } on PlatformException catch (e) {
      throw exceptionFor(e);
    } finally {
      if (identical(_progress, onProgress)) _progress = null;
    }
  }

  /// One reply from the model to [messages], under the [system]
  /// instruction. With [onChunk], the reply is also streamed to it as it
  /// is written. Throws [AiCoreException]; past [timeout], the generation
  /// is cancelled.
  Future<String> generate({
    required String system,
    required List<AiCoreMessage> messages,
    double? temperature,
    int? maxOutputTokens,
    void Function(String chunk)? onChunk,
    Duration timeout = const Duration(seconds: 60),
  }) async {
    _listen();
    final id = 'g${_nextId++}';
    if (onChunk != null) _chunks[id] = onChunk;
    try {
      final reply = await channel.invokeMethod<Map<Object?, Object?>>(
        'generate',
        {
          'id': id,
          'system': system,
          'messages': [
            for (final m in messages)
              {'role': m.fromModel ? 'model' : 'user', 'text': m.text},
          ],
          'temperature': temperature,
          'maxOutputTokens': maxOutputTokens,
          'stream': onChunk != null,
        },
      ).timeout(timeout);
      final text = reply?['text'];
      return text is String ? text : '';
    } on TimeoutException {
      unawaited(cancel(id));
      throw const AiCoreException(AiCoreProblem.timeout);
    } on MissingPluginException {
      throw const AiCoreException(AiCoreProblem.unavailable);
    } on PlatformException catch (e) {
      throw exceptionFor(e);
    } finally {
      _chunks.remove(id);
    }
  }

  /// Stops the generation [id], if it is still running.
  Future<void> cancel(String id) async {
    try {
      await channel.invokeMethod<void>('cancel', {'id': id});
    } catch (e) {
      debugPrint('AiCore: could not cancel $id: $e');
    }
  }

  /// What a failure of the plugin means.
  @visibleForTesting
  static AiCoreException exceptionFor(PlatformException e) {
    final details = e.details;
    final code = details is Map ? details['errorCode'] : null;
    final problem = switch (e.code) {
      'cancelled' => AiCoreProblem.cancelled,
      'genai' when code is int => problemFor(code),
      _ => AiCoreProblem.failed,
    };
    return AiCoreException(problem,
        errorCode: code is int ? code : null, message: e.message);
  }

  /// The problem behind one of ML Kit's GenAiException codes.
  @visibleForTesting
  static AiCoreProblem problemFor(int errorCode) => switch (errorCode) {
        backgroundUseBlocked => AiCoreProblem.background,
        // BUSY also covers "the request came from the background", by
        // ML Kit's own description; either way, asking again later is
        // what can work.
        busyCode => AiCoreProblem.busy,
        perAppQuotaExceeded => AiCoreProblem.quota,
        requestTooLarge => AiCoreProblem.tooLong,
        requestProcessingError ||
        responseProcessingError ||
        responseGenerationError =>
          AiCoreProblem.refused,
        needsSystemUpdate || aiCoreIncompatible => AiCoreProblem.needsUpdate,
        notEnoughDiskSpace => AiCoreProblem.noSpace,
        notAvailable || featureNotFound => AiCoreProblem.unavailable,
        cancelledCode => AiCoreProblem.cancelled,
        _ => AiCoreProblem.failed,
      };
}
