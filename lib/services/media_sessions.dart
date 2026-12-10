import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:g1_extended/models/media_session.dart';

/// The phone's media sessions, through the media_sessions plugin
/// (packages/media_sessions).
///
/// Never throws: a player that cannot be read or driven is a feature that
/// quietly does less, not a gesture that breaks something else on its way.
class MediaSessions {
  MediaSessions._internal();
  static final MediaSessions singleton = MediaSessions._internal();
  factory MediaSessions() => singleton;

  static const MethodChannel _channel =
      MethodChannel('fr.simonlabbe.g1extended/media_sessions');

  /// Every active session, most relevant first; null when notification
  /// access is missing or the plugin is unavailable.
  Future<List<MediaSessionInfo>?> sessions() async {
    try {
      final raw = await _channel.invokeMethod<List<Object?>>('sessions');
      if (raw == null) return null;
      return [
        for (final entry in raw)
          if (entry is Map)
            if (MediaSessionInfo.fromMap(entry) case final session?) session,
      ];
    } on MissingPluginException {
      return null;
    } catch (e) {
      debugPrint('MediaSessions: could not read the sessions: $e');
      return null;
    }
  }

  /// The session to show and drive. See [MediaSessionInfo.pick].
  Future<MediaSessionInfo?> current({String? prefer}) async {
    final all = await sessions();
    if (all == null) return null;
    return MediaSessionInfo.pick(all, prefer: prefer);
  }

  /// Sends [command] to [session]'s player, or as a media key when there is
  /// no session to aim at. True when something was sent.
  Future<bool> send(MediaCommand command, MediaSessionInfo? session) async {
    final action = MediaSessionInfo.wireFor(command, session);
    if (action.isEmpty) return false;
    try {
      return await _channel.invokeMethod<bool>('command', {
            'action': action,
            'package': session?.package,
          }) ??
          false;
    } on MissingPluginException {
      return false;
    } catch (e) {
      debugPrint('MediaSessions: could not send $action: $e');
      return false;
    }
  }
}
