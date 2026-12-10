import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/models/g1/glasses_state.dart';
import 'package:g1_extended/models/g1/state_event.dart';

void main() {
  group('Why the lens was closed (F5 00)', () {
    late GlassesState state;
    setUp(() => state = GlassesState());

    test('with nothing known, the wearer cannot be ruled out', () {
      expect(state.closeCause(), ScreenCloseCause.wearerOrOther);
      expect(state.closeCause().byTheGlasses, isFalse);
    });

    test('worn and not silent: most likely a double tap', () {
      state.onEvent(StateEvent.glassesWorn.id);
      expect(state.closeCause(), ScreenCloseCause.wearerOrOther);
    });

    test('taken off: the glasses closed it themselves', () {
      state.onEvent(StateEvent.glassesWorn.id);
      state.onEvent(StateEvent.glassesRemoved.id);
      expect(state.closeCause(), ScreenCloseCause.notWorn);
      expect(state.closeCause().byTheGlasses, isTrue);
    });

    test('put in the case, lid open or closed: the same', () {
      state.onEvent(StateEvent.inCaseLidOpen.id);
      expect(state.closeCause(), ScreenCloseCause.notWorn);
      state.onEvent(StateEvent.inCaseLidClosed.id);
      expect(state.closeCause(), ScreenCloseCause.notWorn);
      expect(state.wear?.inCase, isTrue);
    });

    test('silent mode, by triple tap or temperature, closes every second', () {
      state.onEvent(StateEvent.glassesWorn.id);
      state.onEvent(StateEvent.silentModeOn.id);
      expect(state.closeCause(), ScreenCloseCause.silentMode);
      state.onEvent(StateEvent.silentModeOff.id);
      expect(state.closeCause(), ScreenCloseCause.wearerOrOther);
    });

    test('silent mode set by the app counts too: the glasses send no F5 04',
        () {
      state.onSilentSet(true);
      expect(state.closeCause(), ScreenCloseCause.silentMode);
      state.onSilentSet(false);
      expect(state.closeCause(), ScreenCloseCause.wearerOrOther);
    });

    test('put back on: the wearer again', () {
      state.onEvent(StateEvent.glassesRemoved.id);
      state.onEvent(StateEvent.glassesWorn.id);
      expect(state.closeCause(), ScreenCloseCause.wearerOrOther);
    });

    test('other events change nothing', () {
      state.onEvent(StateEvent.glassesRemoved.id);
      for (final code in [0x00, 0x01, 0x0A, 0x0F, 0x11, 0x17, 0x20]) {
        state.onEvent(code);
      }
      expect(state.wear, WearState.notWorn);
      expect(state.silent, isNull);
    });

    test('forgotten on disconnection', () {
      state.onEvent(StateEvent.glassesRemoved.id);
      state.onSilentSet(true);
      state.reset();
      expect(state.wear, isNull);
      expect(state.silent, isNull);
      expect(state.closeCause(), ScreenCloseCause.wearerOrOther);
    });
  });

  group('Read back after a reconnection (2B)', () {
    test('silent and worn', () {
      final mode = GlassMode.parse([0x2B, 0x69, 0x0C, 0x06]);
      expect(mode?.silent, isTrue);
      expect(mode?.wear, WearState.worn);
    });

    test('normal, in the case with the lid closed', () {
      final mode = GlassMode.parse([0x2B, 0x69, 0x0A, 0x0B]);
      expect(mode?.silent, isFalse);
      expect(mode?.wear, WearState.inCaseLidClosed);
    });

    test('a state never reported is not invented', () {
      expect(GlassMode.parse([0x2B, 0x69, 0x0A, 0xFF])?.wear, isNull);
      expect(GlassMode.parse([0x2B, 0x69, 0x0A, 0x00])?.wear, isNull);
      expect(GlassMode.parse([0x2B, 0x69, 0x0A])?.wear, isNull);
      expect(GlassMode.parse([0x2B, 0x69, 0x33, 0x07])?.silent, isNull);
    });

    test('not a 2B reply', () {
      expect(GlassMode.parse([0x2C, 0x66, 0x0C, 0x06]), isNull);
      expect(GlassMode.parse([0x2B, 0x69]), isNull);
    });

    test('seeds what the events would have said', () {
      final state = GlassesState();
      state.onModeRead(GlassMode.parse([0x2B, 0x69, 0x0A, 0x07])!);
      expect(state.closeCause(), ScreenCloseCause.notWorn);
      state.onModeRead(GlassMode.parse([0x2B, 0x69, 0x0C, 0x06])!);
      expect(state.closeCause(), ScreenCloseCause.silentMode);
    });

    test('an unreadable byte keeps what was known', () {
      final state = GlassesState()..onEvent(StateEvent.glassesRemoved.id);
      state.onModeRead(GlassMode.parse([0x2B, 0x69, 0x33, 0xFF])!);
      expect(state.wear, WearState.notWorn);
    });

    test('the command is the single byte', () {
      expect(GlassMode.buildCommand(), [0x2B]);
    });
  });
}
