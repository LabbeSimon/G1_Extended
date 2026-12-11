import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/models/g1/double_tap_shortcut.dart';
import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/services/double_tap_shortcut_service.dart';
import 'package:g1_extended/services/glasses_teleprompter.dart';

/// Answers as the right temple does, holding the shortcut in "flash".
class _Glasses implements TeleprompterLink {
  _Glasses(this.shortcut);

  int shortcut;
  bool unreadable = false;
  final List<(GlassSide, List<int>)> sent = [];

  @override
  bool isConnected = true;

  @override
  Future<bool> write(GlassSide side, Uint8List frame) async {
    sent.add((side, frame.toList()));
    return isConnected;
  }

  @override
  Future<List<int>?> exchange(
    GlassSide side,
    Uint8List frame, {
    required bool Function(List<int> reply) accept,
    required Duration timeout,
  }) async {
    sent.add((side, frame.toList()));
    if (frame[0] == 0x3F) {
      return unreadable ? [0x3F, 0x05, 0xCA] : [0x3F, 0x05, 0xC9, shortcut];
    }
    final ok = frame[5] <= 5;
    if (ok) shortcut = frame[5];
    return [0x26, 0x06, 0x00, frame[3], 0x05, ok ? 0xC9 : 0xCA];
  }

  int get writes => sent.where((s) => s.$2[0] == 0x26).length;
}

void main() {
  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
  });

  test('the frames are the ones the firmware reads', () {
    expect(DoubleTapShortcutProtocol.set(seq: 7, value: 1),
        [0x26, 0x06, 0x00, 7, 0x05, 0x01]);
    expect(DoubleTapShortcutProtocol.get(), [0x3F, 0x05]);
    expect(DoubleTapShortcutProtocol.valueOf([0x3F, 0x05, 0xC9, 4]), 4);
    expect(DoubleTapShortcutProtocol.valueOf([0x3F, 0x05, 0xCA, 4]), isNull);
    expect(DoubleTapShortcutProtocol.reachingPhone,
        contains(DoubleTapShortcutProtocol.toPhone));
  });

  test('off until chosen', () async {
    expect(await DoubleTapShortcutService(link: _Glasses(4)).isEnabled(),
        isFalse);
  });

  test('switched on: a value that sends F5 20, written to the right only',
      () async {
    final glasses = _Glasses(4); // the dashboard, from the official app
    final service = DoubleTapShortcutService(link: glasses);
    expect(await service.enable(), isNull);
    expect(glasses.shortcut, DoubleTapShortcutProtocol.toPhone);
    expect(await service.isEnabled(), isTrue);
    expect(glasses.sent.every((s) => s.$1 == GlassSide.right), isTrue);
  });

  test('switched off: the replaced shortcut is put back', () async {
    final glasses = _Glasses(4);
    final service = DoubleTapShortcutService(link: glasses);
    await service.enable();
    await service.enable(); // twice: the first value read is the one kept
    expect(await service.disable(), isNull);
    expect(glasses.shortcut, 4);
    expect(await service.isEnabled(), isFalse);
  });

  test('a value that could not be read is not invented', () async {
    final glasses = _Glasses(0)..unreadable = true;
    final service = DoubleTapShortcutService(link: glasses);
    await service.enable();
    final writes = glasses.writes;
    expect(await service.disable(), isNotNull, reason: 'the wearer is told');
    expect(glasses.writes, writes);
    expect(glasses.shortcut, DoubleTapShortcutProtocol.toPhone);
  });

  test('glasses away: nothing changes', () async {
    final glasses = _Glasses(4)..isConnected = false;
    final service = DoubleTapShortcutService(link: glasses);
    expect(await service.enable(), isNotNull);
    expect(await service.isEnabled(), isFalse);
    expect(glasses.sent, isEmpty);
  });
}
