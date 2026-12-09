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
}
