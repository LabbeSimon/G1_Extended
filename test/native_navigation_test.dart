import 'dart:async';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/models/g1/navigation.dart';
import 'package:g1_extended/models/g1/lens_screen.dart';
import 'package:g1_extended/services/glasses_teleprompter.dart';
import 'package:g1_extended/services/native_navigation.dart';
import 'package:g1_extended/services/navigation_log.dart';

/// Echoes each frame back as the glasses do, unless told to refuse.
class _Link implements TeleprompterLink {
  bool refuseLeft = false;
  int heartbeatStatus = 1;

  /// Answers a heartbeat with a copy of its counter, as the firmware does.
  bool echoBeat = false;

  /// What a screen query answers; null for glasses that do not.
  int? shownScreen;
  final List<(GlassSide, Uint8List)> sent = [];

  @override
  bool isConnected = true;

  /// Frames written without waiting for an answer.
  final List<(GlassSide, Uint8List)> written = [];

  @override
  Future<bool> write(GlassSide side, Uint8List frame) async {
    sent.add((side, frame));
    written.add((side, frame));
    return isConnected;
  }

  @override
  Future<List<int>?> exchange(
    GlassSide side,
    Uint8List frame, {
    required bool Function(List<int> reply) accept,
    required Duration timeout,
  }) async {
    sent.add((side, frame));
    if (frame[0] == LensScreen.command) {
      return shownScreen == null ? null : [...frame.take(5), shownScreen!];
    }
    final refused = refuseLeft && side == GlassSide.left;
    // As the official app reads them: 0 for success, but 1 for exit, and a
    // heartbeat answers non-zero while the screen is up.
    final ok = switch (frame[4]) {
      NavigationProtocol.exitSub => 1,
      NavigationProtocol.heartbeatSub => echoBeat ? frame[5] : heartbeatStatus,
      _ => 0,
    };
    return [0x0A, 0x06, 0x00, frame[3], frame[4], refused ? 0xCA : ok];
  }

  /// What was sent, the map frames and screen queries left out.
  List<(GlassSide, int)> get steps => [
        for (final s in sent)
          if (s.$2[0] == NavigationProtocol.command &&
              s.$2[4] != NavigationProtocol.smallMapSub &&
              s.$2[4] != NavigationProtocol.wideMapSub)
            (s.$1, s.$2[4])
      ];
}

NativeNavigation _nav(TeleprompterLink link,
        {Stream<int> events = const Stream.empty(), NavigationLog? log}) =>
    NativeNavigation(
        link: link, wearerEvents: events, log: log ?? NavigationLog.inMemory());

const _route = NavigationRoute(icon: NavigationIcon.left, distance: '50 m', road: 'Rue X');

void main() {
  test('the heartbeat counter never says 0, which means "screen gone"',
      () async {
    final link = _Link()..echoBeat = true;
    final nav = _nav(link);

    expect(await nav.show(_route), isTrue);
    await Future.delayed(const Duration(milliseconds: 2150));
    final beats = [
      for (final s in link.sent)
        if (s.$2[4] == NavigationProtocol.heartbeatSub) s.$2[5]
    ];
    expect(beats, isNotEmpty);
    expect(beats, everyElement(isNot(0)));
    expect(nav.isOpen, isTrue);
    await nav.close();

    expect(NativeNavigation.nextBeat(1), 2);
    expect(NativeNavigation.nextBeat(254), 255);
    expect(NativeNavigation.nextBeat(255), 1);
  });

  test('both maps follow the start, whole, or the screen keeps waiting',
      () async {
    final link = _Link();
    final nav = _nav(link);
    expect(await nav.show(_route), isTrue);

    int bytesOf(int sub, GlassSide side) => link.sent
        .where((s) => s.$1 == side && s.$2[4] == sub)
        .fold(0, (sum, s) => sum + s.$2.length - (sub == 3 ? 10 : 9));
    for (final side in GlassSide.values) {
      expect(bytesOf(NavigationProtocol.smallMapSub, side), 4624);
      expect(bytesOf(NavigationProtocol.wideMapSub, side), 16592);
    }
    final kinds = [
      for (final s in link.sent)
        if (s.$2[0] == NavigationProtocol.command) s.$2[4]
    ];
    expect(kinds.indexOf(NavigationProtocol.smallMapSub),
        greaterThan(kinds.indexOf(NavigationProtocol.startSub)));
    expect(kinds.lastIndexOf(NavigationProtocol.wideMapSub),
        lessThan(kinds.indexOf(NavigationProtocol.routeSub)));
    await nav.close();
  });

  // Verified in emulation of the firmware 1.6.6 and of the one of
  // 2024-11-14: each temple answers the first and the last frame of each
  // map, nothing in between. Waiting 600 ms on the others cost up to two
  // minutes before the first direction.
  test('only the map frames the glasses answer are waited for', () async {
    final link = _Link();
    final nav = _nav(link);
    expect(await nav.show(_route), isTrue);

    final maps = NavigationProtocol.blankMaps(() => 0);
    final answered = maps.where(NavigationProtocol.mapFrameAnswered).length;
    expect(answered, 4, reason: 'first and last of two maps');
    bool isMap(Uint8List f) =>
        f[0] == NavigationProtocol.command &&
        (f[4] == NavigationProtocol.smallMapSub ||
            f[4] == NavigationProtocol.wideMapSub);
    final waited = link.sent.where((s) => isMap(s.$2)).length -
        link.written.where((s) => isMap(s.$2)).length;
    expect(waited, 2 * answered, reason: 'both temples');
    expect(link.written.where((s) => isMap(s.$2)),
        hasLength(2 * (maps.length - answered)));
    for (final s in link.written) {
      expect(NavigationProtocol.mapFrameAnswered(s.$2), isFalse);
    }
    await nav.close();
  });

  test('a start dropped because another screen is up is not taken as open',
      () async {
    final link = _Link()..shownScreen = LensScreen.text;
    final nav = _nav(link);
    expect(await nav.show(_route), isFalse);
    expect(nav.isOpen, isFalse);

    link.shownScreen = LensScreen.navigation;
    expect(await nav.show(_route), isTrue);
    expect(nav.isOpen, isTrue);
    await nav.close();
  });

  test('map frames: length, total and index from 1', () {
    var seq = 0;
    final frames = NavigationProtocol.mapFrames(
        NavigationProtocol.wideMapSub, List.filled(400, 0), () => ++seq);
    expect(frames, hasLength(3));
    for (var i = 0; i < frames.length; i++) {
      final f = frames[i];
      expect(f.length, lessThanOrEqualTo(256));
      expect(f[1] | (f[2] << 8), f.length);
      expect(f[5] | (f[6] << 8), 3);
      expect(f[7] | (f[8] << 8), i + 1);
      expect(f[9], 0, reason: 'the wide map has one more header byte');
    }
    expect(frames.last.length, 10 + 400 - 2 * 185);
  });

  test('opens, shows, beats on the right, and closes', () async {
    final link = _Link();
    final nav = _nav(link);

    expect(await nav.show(_route), isTrue);
    expect(nav.isOpen, isTrue);
    expect(link.steps, [
      (GlassSide.left, NavigationProtocol.startSub),
      (GlassSide.right, NavigationProtocol.startSub),
      (GlassSide.left, NavigationProtocol.routeSub),
      (GlassSide.right, NavigationProtocol.routeSub),
    ]);

    await Future.delayed(const Duration(milliseconds: 1150));
    expect(link.steps.last, (GlassSide.right, NavigationProtocol.heartbeatSub));

    await nav.close();
    expect(nav.isOpen, isFalse);
    expect(link.steps.sublist(link.steps.length - 2), [
      (GlassSide.left, NavigationProtocol.exitSub),
      (GlassSide.right, NavigationProtocol.exitSub),
    ]);
  });

  test('refused on the left: never opened, so the caller falls back', () async {
    final link = _Link()..refuseLeft = true;
    final nav = _nav(link);

    expect(await nav.show(_route), isFalse);
    expect(nav.isOpen, isFalse);
    expect(link.steps, List.filled(4, (GlassSide.left, NavigationProtocol.startSub)));
    await nav.close();
    expect(link.steps, hasLength(4), reason: 'nothing to close');
  });

  test('no glasses, no frames', () async {
    final link = _Link()..isConnected = false;
    expect(await _nav(link).show(_route), isFalse);
    expect(link.sent, isEmpty);
  });

  test('a heartbeat answered with zero means the wearer left the screen',
      () async {
    final link = _Link()..heartbeatStatus = 0;
    final nav = _nav(link);
    final ended = nav.ended.first;

    expect(await nav.show(_route), isTrue);
    expect(await ended.timeout(const Duration(seconds: 3)), NavigationEnd.wearer);
    expect(nav.isOpen, isFalse);
    final sent = link.sent.length;
    await nav.close();
    expect(link.sent, hasLength(sent), reason: 'already gone, nothing to close');
  });

  test('a double tap ends the screen, a single tap or silent mode does not',
      () async {
    final events = StreamController<int>();
    final link = _Link();
    final nav = _nav(link, events: events.stream);
    final ended = nav.ended.first;
    expect(await nav.show(_route), isTrue);
    events.add(0x01); // a page turn
    events.add(0x04); // silent mode: left to the heartbeat
    await Future<void>.delayed(Duration.zero);
    expect(nav.isOpen, isTrue);
    events.add(0x00);
    expect(await ended, NavigationEnd.wearer);
    expect(nav.isOpen, isFalse);
    await events.close();
  });

  _mapTests();
}

/// Two temples that answer as the firmware 1.6.6 does (analysed, and seen
/// in its emulation): a map is put together packet by packet, in order;
/// its last packet is answered 0 when the map is whole, and a packet out of
/// order is answered 1, after which every packet is, until the map starts
/// again from its first one. Each write takes [perWrite].
class _Temples implements TeleprompterLink {
  _Temples({this.perWrite = Duration.zero});

  final Duration perWrite;

  /// Map packets that never reach the right temple, as `sub:index`.
  final Set<String> lostRight = {};

  /// When true, every one of them is lost each time it is sent again too.
  bool alwaysLost = false;

  final Map<GlassSide, Map<int, int>> _got = {
    GlassSide.left: {2: 0, 3: 0},
    GlassSide.right: {2: 0, 3: 0},
  };
  final Map<GlassSide, Set<int>> whole = {
    GlassSide.left: {},
    GlassSide.right: {},
  };
  bool active = false;

  /// Every frame written, with the time it went.
  final List<(Duration, GlassSide, Uint8List)> sent = [];
  final Stopwatch _clock = Stopwatch()..start();
  Duration Function()? now;

  @override
  bool isConnected = true;

  int mapsSent(GlassSide side, int sub) => sent
      .where((s) => s.$2 == side && s.$3[0] == 0x0A && s.$3[4] == sub)
      .where((s) => (s.$3[7] | s.$3[8] << 8) == 1)
      .length;

  int count(int sub) =>
      sent.where((s) => s.$3[0] == 0x0A && s.$3[4] == sub).length;

  List<int>? _answer(GlassSide side, Uint8List f) {
    if (f[0] == LensScreen.command) {
      return [...f.take(5), active ? LensScreen.navigation : 0];
    }
    final head = f.take(5).toList();
    switch (f[4]) {
      case NavigationProtocol.startSub:
        active = true;
        whole[side]!.clear();
        return [...head, 0];
      case NavigationProtocol.exitSub:
        active = false;
        return [...head, 1];
      case NavigationProtocol.heartbeatSub:
        return [...head, active ? f[5] : 0];
      case NavigationProtocol.smallMapSub:
      case NavigationProtocol.wideMapSub:
        final sub = f[4];
        final total = f[5] | f[6] << 8;
        final index = f[7] | f[8] << 8;
        final echo = f.take(sub == 3 ? 10 : 9).toList();
        final got = _got[side]!;
        if (side == GlassSide.right &&
            (alwaysLost
                ? lostRight.contains('$sub:$index')
                : lostRight.remove('$sub:$index'))) {
          return null; // never arrived
        }
        if (index == 1) {
          got[sub] = 1;
          whole[side]!.remove(sub);
          return [...echo, 0];
        }
        if (index == got[sub]! + 1) {
          got[sub] = index;
          if (index < total) return null;
          whole[side]!.add(sub);
          return [...echo, 0];
        }
        got[sub] = 0;
        whole[side]!.remove(sub);
        return [...echo, 1];
      default:
        return [...head, 0];
    }
  }

  Future<List<int>?> _deliver(GlassSide side, Uint8List frame) async {
    if (perWrite > Duration.zero) await Future.delayed(perWrite);
    sent.add((now?.call() ?? _clock.elapsed, side, frame));
    return _answer(side, frame);
  }

  @override
  Future<bool> write(GlassSide side, Uint8List frame) async {
    await _deliver(side, frame);
    return isConnected;
  }

  @override
  Future<List<int>?> exchange(
    GlassSide side,
    Uint8List frame, {
    required bool Function(List<int> reply) accept,
    required Duration timeout,
  }) async {
    final reply = await _deliver(side, frame);
    if (reply == null || !accept(reply)) {
      await Future.delayed(timeout);
      return null;
    }
    return reply;
  }
}

void _mapTests() {
  // A packet lost on its way leaves the map incomplete for good: the
  // temple answers every packet after it with 1, the last one included,
  // and the screen stayed on "your route is being generated" while this
  // side went on as if the maps had arrived.
  test('a map the right temple did not take whole is sent to it again',
      () async {
    final link = _Temples()..lostRight.add('3:40');
    final log = NavigationLog.inMemory();
    final nav = _nav(link, log: log);
    expect(await nav.show(_route), isTrue);

    expect(link.whole[GlassSide.right], {2, 3});
    expect(link.whole[GlassSide.left], {2, 3});
    expect(link.mapsSent(GlassSide.right, NavigationProtocol.wideMapSub), 2);
    expect(link.mapsSent(GlassSide.left, NavigationProtocol.wideMapSub), 1,
        reason: 'the left had it');
    expect(link.mapsSent(GlassSide.right, NavigationProtocol.smallMapSub), 1);
    expect(link.count(NavigationProtocol.routeSub), 2);
    expect(
        log.entries.where((e) => e['what'] == 'maps taken').single['detail'],
        'attempt 2');
    expect(
        log.entries.any((e) =>
            e['kind'] == 'wide map' &&
            e['side'] == 'R' &&
            '${e['answer']}'.startsWith('status 1')),
        isTrue);
    await nav.close();
  });

  test('maps that never get across close the screen and say why', () async {
    final link = _Temples()
      ..lostRight.add('2:10')
      ..alwaysLost = true;
    final nav = _nav(link);
    expect(await nav.show(_route), isFalse);
    expect(nav.lastFailure, NavigationFailure.maps);
    expect(nav.isOpen, isFalse);
    expect(link.active, isFalse, reason: 'exit sent: no waiting animation left');
    expect(link.mapsSent(GlassSide.right, NavigationProtocol.smallMapSub),
        NativeNavigation.mapAttempts);
    expect(link.count(NavigationProtocol.routeSub), 0);

    // A refusal is not a failure of the maps.
    link.isConnected = false;
    expect(await nav.show(_route), isFalse);
    expect(nav.lastFailure, NavigationFailure.refused);
  });

  // Seen on the emulated firmware: with writes that take 90 ms, the maps
  // took over twenty seconds, the heartbeats sent between their packets
  // were not counted as answers, and the screen was taken for lost and
  // abandoned halfway, on the waiting animation, then started again.
  test('on a slow link the maps are not cut short by this side', () {
    fakeAsync((async) {
      final link = _Temples(perWrite: const Duration(milliseconds: 90))
        ..now = (() => async.elapsed);
      final nav = _nav(link);
      final ended = <NavigationEnd>[];
      nav.ended.listen(ended.add);
      bool? shown;
      nav.show(_route).then((value) => shown = value);
      async.elapse(const Duration(seconds: 40));

      expect(shown, isTrue);
      expect(ended, isEmpty);
      expect(nav.isOpen, isTrue);
      expect(link.whole[GlassSide.right], {2, 3});
      final maps = link.sent.where((s) =>
          s.$3[0] == 0x0A &&
          (s.$3[4] == NavigationProtocol.smallMapSub ||
              s.$3[4] == NavigationProtocol.wideMapSub));
      final took = maps.last.$1 - maps.first.$1;
      expect(took, greaterThan(const Duration(seconds: 20)));
      // A heartbeat at least every two seconds while they went.
      final beats = [
        for (final s in link.sent)
          if (s.$3[0] == 0x0A && s.$3[4] == NavigationProtocol.heartbeatSub)
            s.$1
      ].where((t) => t <= maps.last.$1).toList();
      expect(beats.length, greaterThanOrEqualTo(took.inSeconds - 1));
      nav.close();
      async.elapse(const Duration(seconds: 5));
    });
  });

  test('maps slower than the deadline give up and close the screen', () {
    fakeAsync((async) {
      final link = _Temples(perWrite: const Duration(milliseconds: 250))
        ..now = (() => async.elapsed);
      final nav = _nav(link);
      bool? shown;
      nav.show(_route).then((value) => shown = value);
      async.elapse(const Duration(seconds: 90));
      expect(shown, isFalse);
      expect(nav.lastFailure, NavigationFailure.maps);
      expect(link.active, isFalse);
    });
  });
}
