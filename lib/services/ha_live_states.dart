import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'package:g1_extended/services/home_assistant_service.dart';

/// Follows a few entities over Home Assistant's WebSocket API.
///
/// One connection, one `subscribe_entities` limited to the chosen entities:
/// Home Assistant then sends their full state once and, after that, only
/// what changed in them, in its compressed form. Nothing is polled; the
/// socket is idle between changes, with a ping every few minutes to notice a
/// connection that died quietly.
class HaLiveStates {
  HaLiveStates({
    required this.uri,
    required this.token,
    required this.entityIds,
    required this.onStates,
    required this.onClosed,
  });

  final Uri uri;
  final String token;
  final List<String> entityIds;

  /// Called with every entity's latest state after each change.
  final void Function(Map<String, HaEntity> states) onStates;

  /// Called once when the connection ends, with why, for the log.
  final void Function(String reason) onClosed;

  WebSocket? _socket;
  StreamSubscription<dynamic>? _subscription;
  final Map<String, HaEntity> _states = {};
  bool _closed = false;

  bool get isOpen => _socket != null && !_closed;

  /// The WebSocket address of a Home Assistant whose REST base is [base].
  static Uri? endpoint(String base) {
    final http = HomeAssistantService.endpointFor(base, '/api/websocket');
    if (http == null) return null;
    return http.replace(scheme: http.scheme == 'https' ? 'wss' : 'ws');
  }

  /// Connects, signs in and subscribes. Throws on failure, the socket
  /// closed.
  Future<void> open() async {
    final socket = await WebSocket.connect(uri.toString())
        .timeout(const Duration(seconds: 15));
    socket.pingInterval = const Duration(minutes: 4);
    _socket = socket;

    final ready = Completer<void>();
    _subscription = socket.listen(
      (raw) {
        Map<String, dynamic> message;
        try {
          final decoded = jsonDecode(raw as String);
          if (decoded is! Map<String, dynamic>) return;
          message = decoded;
        } catch (_) {
          return;
        }

        switch (message['type']) {
          case 'auth_required':
            socket.add(jsonEncode({'type': 'auth', 'access_token': token}));
          case 'auth_ok':
            socket.add(jsonEncode({
              'id': 1,
              'type': 'subscribe_entities',
              'entity_ids': entityIds,
            }));
          case 'auth_invalid':
            if (!ready.isCompleted) ready.completeError('token refused');
            close();
          case 'result':
            if (message['success'] == true) {
              if (!ready.isCompleted) ready.complete();
            } else {
              if (!ready.isCompleted) ready.completeError('subscription refused');
              close();
            }
          case 'event':
            final event = message['event'];
            if (event is Map && apply(_states, event)) {
              onStates(Map.unmodifiable(_states));
            }
        }
      },
      onDone: () => _ended('closed by the server'),
      onError: (Object e) => _ended('connection error'),
      cancelOnError: true,
    );

    try {
      await ready.future.timeout(const Duration(seconds: 15));
    } catch (e) {
      _ended(e is TimeoutException ? 'no answer to sign-in' : '$e');
      rethrow;
    }
  }

  void _ended(String reason) {
    if (_closed) return;
    _closed = true;
    unawaited(_subscription?.cancel());
    unawaited(_socket?.close());
    onClosed(reason);
  }

  /// Closes the connection; [onClosed] is told once.
  void close() => _ended('closed');

  /// Applies one `subscribe_entities` event to [states]. Returns whether
  /// anything changed.
  ///
  /// `a` adds entities whole (`s` state, `a` attributes); `c` changes them,
  /// `+` carrying what was set and `-` the attributes removed; `r` removes
  /// them.
  @visibleForTesting
  static bool apply(Map<String, HaEntity> states, Map<dynamic, dynamic> event) {
    var changed = false;

    final added = event['a'];
    if (added is Map) {
      for (final entry in added.entries) {
        final id = entry.key;
        final body = entry.value;
        if (id is! String || body is! Map) continue;
        final attributes = body['a'];
        final entity = HaEntity.fromMap({
          'entity_id': id,
          'state': body['s'] is String ? body['s'] : 'unknown',
          'attributes': attributes is Map ? attributes : const {},
        });
        if (entity == null) continue;
        if (states[id] != entity) changed = true;
        states[id] = entity;
      }
    }

    final changes = event['c'];
    if (changes is Map) {
      for (final entry in changes.entries) {
        final id = entry.key;
        final body = entry.value;
        final current = states[id];
        if (id is! String || body is! Map || current == null) continue;

        final plus = body['+'];
        var next = current;
        if (plus is Map) {
          final state = plus['s'];
          final attributes = plus['a'];
          String? text(String key) {
            final value = attributes is Map ? attributes[key] : null;
            return value is String ? value : null;
          }

          next = current.copyWith(
            state: state is String ? state : null,
            friendlyName: text('friendly_name'),
            unit: text('unit_of_measurement'),
            deviceClass: text('device_class'),
          );
        }
        final minus = body['-'];
        final removed = minus is Map ? minus['a'] : null;
        if (removed is List) {
          next = HaEntity(
            entityId: next.entityId,
            state: next.state,
            friendlyName: removed.contains('friendly_name')
                ? next.entityId
                : next.friendlyName,
            unit: removed.contains('unit_of_measurement') ? null : next.unit,
            deviceClass:
                removed.contains('device_class') ? null : next.deviceClass,
          );
        }
        if (next != current) {
          states[id] = next;
          changed = true;
        }
      }
    }

    final removed = event['r'];
    if (removed is List) {
      for (final id in removed) {
        if (states.remove(id) != null) changed = true;
      }
    }

    return changed;
  }
}
