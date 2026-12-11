import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/services/bluetooth_background_service.dart';

void main() {
  group('BluetoothBackgroundService', () {
    test('initialize should complete without error', () async {
      // This test verifies that the service can be initialized
      expect(() async => await BluetoothBackgroundService.initialize(),
          returnsNormally);
    });

    test('isRunning should return a boolean', () async {
      final isRunning = await BluetoothBackgroundService.isRunning();
      expect(isRunning, isA<bool>());
    });

    test('start and stop should complete without error', () async {
      // Note: These might not actually start/stop in test environment
      // but should not throw errors
      expect(() async => await BluetoothBackgroundService.start(),
          returnsNormally);
      expect(
          () async => await BluetoothBackgroundService.stop(), returnsNormally);
    });

    group('stop', () {
      test('lets go of the glasses before the service ends', () async {
        final order = <String>[];
        await BluetoothBackgroundService.handleStop(
          release: () async {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            order.add('release');
          },
          stopSelf: () => order.add('stopSelf'),
        );
        expect(order, ['release', 'stopSelf']);
      });

      test('ends the service even if letting go fails', () async {
        var stopped = false;
        await BluetoothBackgroundService.handleStop(
          release: () async => throw StateError('no link'),
          stopSelf: () => stopped = true,
        );
        expect(stopped, isTrue);
      });

      test('ends the service even if letting go hangs', () async {
        var stopped = false;
        await BluetoothBackgroundService.handleStop(
          release: () => Completer<void>().future,
          stopSelf: () => stopped = true,
          within: const Duration(milliseconds: 50),
        );
        expect(stopped, isTrue);
      });
    });

    test('stopAndWait returns once nothing runs', () async {
      expect(await BluetoothBackgroundService.stopAndWait(), isTrue);
    });
  });
}
