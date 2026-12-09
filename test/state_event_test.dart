import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/models/g1/state_event.dart';
import 'package:g1_extended/services/glasses_event_log.dart';

void main() {
  group('Naming what the glasses report', () {
    test('the four sub-codes the app acts on keep their meaning', () {
      // These are the ones with behaviour attached in the receiver. If a
      // number here moves, a gesture stops working.
      expect(StateEvent.fromId(0x00), StateEvent.touchbarDoubleTap);
      expect(StateEvent.fromId(0x01), StateEvent.touchbarSingleTap);
      expect(StateEvent.fromId(23), StateEvent.touchbarHoldStart);
      expect(StateEvent.fromId(24), StateEvent.touchbarHoldEnd);
    });

    test('the case battery sub-code agrees with the parser that reads it', () {
      expect(StateEvent.fromId(0x0F), StateEvent.caseBattery);
    });

    test('an unnamed sub-code says so rather than being invented', () {
      expect(StateEvent.fromId(0x7B), isNull);
      expect(StateEvent.describe(0x7B), 'Unnamed 0x7B');
    });

    test('a named one reads with its number beside it', () {
      expect(StateEvent.describe(0x06), 'Worn, estimated (0x06)');
    });

    test('sub-codes 1.6.6 never sends are tolerated, and said to be', () {
      for (final id in [0x0C, 0x0D, 0x10, 0x1A, 0x1B, 0x1C, 0x1D]) {
        expect(StateEvent.notSentBy166, contains(id));
        expect(StateEvent.describe(id), endsWith('not sent by 1.6.6'));
      }
      expect(StateEvent.describe(0x10),
          'Head-up display ended (0x10), not sent by 1.6.6');
      expect(StateEvent.describe(0x1A), 'Unnamed 0x1A, not sent by 1.6.6');
      // Every code the firmware does send stays unmarked.
      for (final id in [0x00, 0x01, 0x04, 0x11, 0x12, 0x17, 0x18, 0x20]) {
        expect(StateEvent.notSentBy166, isNot(contains(id)));
      }
    });

    test('no two events claim the same sub-code', () {
      final ids = StateEvent.values.map((e) => e.id).toList();
      expect(ids.toSet().length, ids.length);
    });
  });

  group('Reading a frame', () {
    // As the firmware 1.6.6 sends them: 21 bytes, zeros after byte 2.
    List<int> frame(int code, [int value = 0]) =>
        [0xF5, code, value, ...List.filled(18, 0)];

    test('every event frame is 21 bytes', () {
      expect(frame(0x01).length, StateEventFrame.length);
    });

    test('reads the code of a full-length frame', () {
      final event = StateEventFrame.parse(frame(0x17));
      expect(event?.code, 0x17);
      expect(event?.event, StateEvent.touchbarHoldStart);
      expect(event?.value, isNull);
    });

    test('reads byte 2 only for the codes that carry a value', () {
      expect(StateEventFrame.parse(frame(0x0A, 87))?.value, 87);
      expect(StateEventFrame.parse(frame(0x0F, 40))?.value, 40);
      expect(StateEventFrame.parse(frame(0x12, 42))?.value, 42);
      expect(StateEventFrame.parse(frame(0x09, 1))?.value, 1);
      expect(StateEventFrame.parse(frame(0x0E, 1))?.value, 1);
      // Zero for everything else: not a value.
      expect(StateEventFrame.parse(frame(0x00))?.value, isNull);
      expect(StateEventFrame.parse(frame(0x20))?.value, isNull);
    });

    test('a queued charging state says nothing about charging', () {
      expect(StateEventFrame.parse(frame(0x09, 0xCB))?.value, isNull);
      expect(StateEventFrame.parse(frame(0x09, 0xCB))?.code, 0x09);
    });

    test('short frames are still read', () {
      expect(StateEventFrame.parse([0xF5, 0x01])?.code, 0x01);
      expect(StateEventFrame.parse([0xF5, 0x0A])?.value, isNull);
      expect(StateEventFrame.parse([0xF5, 0x0F, 0x4B])?.value, 75);
    });

    test('a code 1.6.6 never sends is read, not refused', () {
      expect(StateEventFrame.parse(frame(0x1C))?.code, 0x1C);
    });

    test('what is not an event is refused', () {
      expect(StateEventFrame.parse([0xF5]), isNull);
      expect(StateEventFrame.parse(const []), isNull);
      expect(StateEventFrame.parse([0x2C, 0x01, 0x40]), isNull);
    });
  });

  group('The log', () {
    setUp(GlassesEventLog.instance.clear);

    test('keeps the most recent first', () {
      GlassesEventLog.instance.record('left', 0x06);
      GlassesEventLog.instance.record('right', 0x07);

      expect(GlassesEventLog.instance.events.first.subcommand, 0x07);
      expect(GlassesEventLog.instance.events.first.label,
          'Not worn, estimated (0x07)');
    });

    test('never grows past its depth', () {
      for (var i = 0; i < GlassesEventLog.depth + 20; i++) {
        GlassesEventLog.instance.record('left', i & 0xFF);
      }

      expect(GlassesEventLog.instance.events.length, GlassesEventLog.depth);
    });

    test('keeps the value of the events that carry one', () {
      GlassesEventLog.instance.record('right', 0x0A, value: 64);

      expect(GlassesEventLog.instance.events.first.value, 64);
      expect(GlassesEventLog.instance.events.first.label,
          'Glasses battery (0x0A): 64');
    });

    test('marks what nobody has named', () {
      GlassesEventLog.instance.record('left', 0x7B);

      expect(GlassesEventLog.instance.events.first.isUnnamed, isTrue);
    });
  });
}
