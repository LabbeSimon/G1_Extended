import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/models/g1/lens_screen.dart';
import 'package:g1_extended/services/captions_lease.dart';

class _Glasses implements CaptionsCleanup {
  int? showing = LensScreen.translation;
  bool clearWorks = true;
  final List<String> done = [];

  @override
  Future<int?> screen() async {
    done.add('39');
    return showing;
  }

  @override
  Future<bool> clearScreen() async {
    done.add('18');
    return clearWorks;
  }

  @override
  Future<void> closeMicrophone() async => done.add('0E 00');
}

Future<bool?> _pending() async =>
    (await SharedPreferences.getInstance()).getBool(CaptionsLease.pendingKey);

void main() {
  late _Glasses glasses;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    glasses = _Glasses();
  });

  test('a session that closed itself leaves nothing to do', () async {
    await CaptionsLease.take();
    await CaptionsLease.release(closed: true);

    await CaptionsLease.recover(cleanup: glasses);

    expect(glasses.done, isEmpty);
    expect(await _pending(), isNull);
  });

  test('a session cut short is closed at the next connection', () async {
    await CaptionsLease.take();
    // The app died: nothing released it. A new run starts with the note.
    await CaptionsLease.release(closed: false);

    await CaptionsLease.recover(cleanup: glasses);

    expect(glasses.done, ['0E 00', '39', '18']);
    expect(await _pending(), isNull);
  });

  test('a session still running in this run is left alone', () async {
    await CaptionsLease.take();

    await CaptionsLease.recover(cleanup: glasses);

    expect(glasses.done, isEmpty);
    expect(await _pending(), isTrue);
    await CaptionsLease.release(closed: true);
  });

  test('a session running in the other isolate is left alone', () async {
    // The interface holds the session; the background service reconnects.
    SharedPreferences.setMockInitialValues({
      CaptionsLease.pendingKey: true,
      CaptionsLease.aliveKey:
          DateTime.now().subtract(const Duration(seconds: 5)).millisecondsSinceEpoch,
    });

    await CaptionsLease.recover(cleanup: glasses);

    expect(glasses.done, isEmpty);
    expect(await _pending(), isTrue);
  });

  test('a session whose app died long ago is closed', () async {
    SharedPreferences.setMockInitialValues({
      CaptionsLease.pendingKey: true,
      CaptionsLease.aliveKey:
          DateTime.now().subtract(const Duration(minutes: 1)).millisecondsSinceEpoch,
    });

    await CaptionsLease.recover(cleanup: glasses);

    expect(glasses.done, ['0E 00', '39', '18']);
  });

  test('a screen opened since is not closed', () async {
    SharedPreferences.setMockInitialValues({CaptionsLease.pendingKey: true});
    glasses.showing = LensScreen.navigation;

    await CaptionsLease.recover(cleanup: glasses);

    expect(glasses.done, ['0E 00', '39']);
    expect(await _pending(), isNull);
  });

  test('a lens that does not answer is cleared anyway', () async {
    SharedPreferences.setMockInitialValues({CaptionsLease.pendingKey: true});
    glasses.showing = null;

    await CaptionsLease.recover(cleanup: glasses);

    expect(glasses.done, ['0E 00', '39', '18']);
    expect(await _pending(), isNull);
  });

  test('a clear that could not be written is tried again next time',
      () async {
    SharedPreferences.setMockInitialValues({CaptionsLease.pendingKey: true});
    glasses.clearWorks = false;

    await CaptionsLease.recover(cleanup: glasses);

    expect(glasses.done, ['0E 00', '39', '18']);
    expect(await _pending(), isTrue);
  });
}
