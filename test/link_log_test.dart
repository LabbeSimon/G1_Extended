import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/services/link_log.dart';

/// The link log tells the glasses hanging up from the radio giving out, and
/// catches the cut the firmware 1.6.6 has for a link marked Android that
/// goes thirty seconds without a frame from the phone.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final t0 = DateTime(2026, 12, 9, 10);
  late LinkLog log;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    log = LinkLog.singleton
      ..reset()
      ..persist = false;
  });

  test('a drop records how long the link lived and why', () {
    log.connected(GlassSide.right, at: t0);
    final drop = log.dropped(
      GlassSide.right,
      at: t0.add(const Duration(seconds: 45)),
      reasonCode: 8,
      reason: 'GATT_CONN_TIMEOUT',
    )!;
    expect(drop.lifetime, const Duration(seconds: 45));
    expect(drop.reasonCode, 8);
    expect(log.drops, [drop]);
    expect(log.upSince(GlassSide.right), isNull);
  });

  test('"disconnected" before any connection is not a drop', () {
    expect(log.dropped(GlassSide.left, at: t0), isNull);
    expect(log.drops, isEmpty);
  });

  test('a repeated "connected" keeps the first time', () {
    log.connected(GlassSide.left, at: t0);
    log.connected(GlassSide.left, at: t0.add(const Duration(seconds: 5)));
    final drop = log.dropped(GlassSide.left,
        at: t0.add(const Duration(seconds: 30)), reasonCode: 0x13)!;
    expect(drop.lifetime, const Duration(seconds: 30));
  });

  test('thirty seconds without a write, then the glasses hanging up, is told '
      'apart', () {
    LinkDrop drop(int seconds, {int? code, bool intentional = false}) =>
        LinkDrop(
          side: GlassSide.left,
          connectedAt: t0,
          droppedAt: t0.add(Duration(seconds: seconds)),
          lastWriteAt: t0,
          reasonCode: code,
          intentional: intentional,
        );

    expect(drop(30, code: 0x13).looksLikeThirtySecondCut, isTrue);
    expect(drop(31).looksLikeThirtySecondCut, isTrue);
    expect(drop(30, code: 8).looksLikeThirtySecondCut, isFalse,
        reason: 'a supervision timeout is the radio, not the glasses');
    expect(drop(30, intentional: true).looksLikeThirtySecondCut, isFalse);
    expect(drop(12, code: 0x13).looksLikeThirtySecondCut, isFalse);
    expect(drop(300, code: 0x13).looksLikeThirtySecondCut, isFalse);
  });

  test('silence counts from the last write, not from the connection', () {
    log.connected(GlassSide.right, at: t0);
    log.wrote(GlassSide.right, at: t0.add(const Duration(minutes: 5)));
    final drop = log.dropped(GlassSide.right,
        at: t0.add(const Duration(minutes: 5, seconds: 30)),
        reasonCode: 0x13)!;
    expect(drop.lifetime, const Duration(minutes: 5, seconds: 30));
    expect(drop.silence, const Duration(seconds: 30));
    expect(drop.looksLikeThirtySecondCut, isTrue);
  });

  test('a link kept busy by the heartbeat is not a cut', () {
    log.connected(GlassSide.left, at: t0);
    for (var s = 5; s <= 30; s += 5) {
      log.wrote(GlassSide.left, at: t0.add(Duration(seconds: s)));
    }
    final drop = log.dropped(GlassSide.left,
        at: t0.add(const Duration(seconds: 31)), reasonCode: 0x13)!;
    expect(drop.silence, const Duration(seconds: 1));
    expect(drop.looksLikeThirtySecondCut, isFalse);
  });

  test('a write while the link is down is not counted', () {
    log.wrote(GlassSide.left, at: t0);
    log.connected(GlassSide.left, at: t0.add(const Duration(seconds: 10)));
    final drop = log.dropped(GlassSide.left,
        at: t0.add(const Duration(seconds: 40)))!;
    expect(drop.lastWriteAt, isNull);
    expect(drop.silence, const Duration(seconds: 30));
  });

  test('the summary counts drops, cuts and the app\'s own', () {
    log.connected(GlassSide.left, at: t0);
    log.dropped(GlassSide.left,
        at: t0.add(const Duration(seconds: 30)), reasonCode: 0x13);
    log.connected(GlassSide.right, at: t0);
    log.dropped(GlassSide.right,
        at: t0.add(const Duration(minutes: 3)), intentional: true);
    final summary = log.summary();
    expect(summary['drops'], 1);
    expect(summary['thirtySecondCuts'], 1);
    expect(summary['byApp'], 1);
    expect(summary['log'], hasLength(2));
    expect((summary['log'] as List).first['lifetimeMs'], 30000);
  });

  test('drops are stored, and read back by the other isolate', () async {
    log.persist = true;
    log.connected(GlassSide.right, at: t0);
    log.dropped(GlassSide.right,
        at: t0.add(const Duration(seconds: 31)), reasonCode: 0x13);
    await pumpEventQueue();

    log.reset();
    expect(log.drops, isEmpty);
    await log.load();
    expect(log.drops, hasLength(1));
    expect(log.drops.single.lifetime, const Duration(seconds: 31));
    expect(log.drops.single.side, GlassSide.right);
  });

  test('the log keeps the last hundred', () {
    for (var i = 0; i < LinkLog.capacity + 5; i++) {
      log.connected(GlassSide.left, at: t0);
      log.dropped(GlassSide.left, at: t0.add(Duration(seconds: i + 1)));
    }
    expect(log.drops, hasLength(LinkLog.capacity));
    expect(log.drops.first.lifetime, const Duration(seconds: 6));
  });
}
