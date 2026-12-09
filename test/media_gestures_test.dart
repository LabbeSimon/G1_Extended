import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/models/g1/state_event.dart';
import 'package:g1_extended/models/media_gestures.dart';
import 'package:g1_extended/models/media_session.dart';
import 'package:g1_extended/models/temple_gestures.dart';

/// The temples drive the player only where the firmware has nothing to do.
/// A skip on a gesture the firmware also answers is the bug that was already
/// paid for once.
void main() {
  MediaCommand? command(
    StateEvent event, {
    GlassSide side = GlassSide.right,
    bool cardOnLens = false,
    bool cardTaps = true,
    GestureAction shortcut = GestureAction.mediaPlayPause,
  }) =>
      MediaGestureRules.commandFor(
        event: event.id,
        side: side,
        cardOnLens: cardOnLens,
        cardTaps: cardTaps,
        shortcut: shortcut,
      );

  group('The double-tap shortcut', () {
    test('does what it was set to', () {
      expect(command(StateEvent.doubleTapShortcut), MediaCommand.playPause);
      expect(
          command(StateEvent.doubleTapShortcut,
              shortcut: GestureAction.mediaShow),
          MediaCommand.show);
      expect(
          command(StateEvent.doubleTapShortcut,
              shortcut: GestureAction.mediaNext),
          MediaCommand.next);
      expect(
          command(StateEvent.doubleTapShortcut,
              shortcut: GestureAction.mediaPrevious),
          MediaCommand.previous);
    });

    test('left to the glasses, it does nothing here', () {
      expect(
          command(StateEvent.doubleTapShortcut,
              shortcut: GestureAction.firmware),
          isNull);
    });

    test('is not the plain double tap, which closes the screen', () {
      expect(command(StateEvent.touchbarDoubleTap, cardOnLens: true), isNull);
    });

    test('ships left to the glasses', () {
      expect(TempleGestureRules.defaults[TempleGesture.doubleTapShortcut],
          GestureAction.firmware);
    });
  });

  group('Taps on the card', () {
    test('left goes back, right goes forward, as pages do', () {
      expect(
          command(StateEvent.touchbarSingleTap,
              side: GlassSide.left, cardOnLens: true),
          MediaCommand.previous);
      expect(
          command(StateEvent.touchbarSingleTap,
              side: GlassSide.right, cardOnLens: true),
          MediaCommand.next);
    });

    test('off the card a tap stays the firmware\'s', () {
      for (final side in GlassSide.values) {
        expect(command(StateEvent.touchbarSingleTap, side: side), isNull);
      }
    });

    test('only when the wearer asked for it', () {
      expect(
          command(StateEvent.touchbarSingleTap,
              cardOnLens: true, cardTaps: false),
          isNull);
    });
  });

  group('Never doubling the firmware', () {
    test('no gesture the firmware spends is ever answered', () {
      const firmwareOwned = [
        StateEvent.touchbarDoubleTap, // closes the current screen
        StateEvent.silentModeOn, // triple tap
        StateEvent.silentModeOff,
        StateEvent.touchbarHoldStart, // Even AI, quick note
        StateEvent.touchbarHoldEnd,
        StateEvent.headUp,
        StateEvent.dashboardOpened,
        StateEvent.dashboardClosed,
      ];
      for (final event in firmwareOwned) {
        for (final side in GlassSide.values) {
          for (final action in GestureAction.values) {
            expect(
              command(event,
                  side: side,
                  cardOnLens: true,
                  cardTaps: true,
                  shortcut: action),
              isNull,
              reason: '${event.label} on the $side with $action',
            );
          }
        }
        expect(MediaGestureRules.mayConcern(event.id), isFalse);
      }
    });

    test('media actions cannot be put on a tap or a hold', () {
      const firmwareGestures = [
        TempleGesture.leftTap,
        TempleGesture.rightTap,
        TempleGesture.leftHold,
        TempleGesture.rightHold,
      ];
      for (final gesture in firmwareGestures) {
        final media = TempleGestureRules.allowed[gesture]!
            .where((action) => action.mediaCommand != null);
        expect(media, isEmpty, reason: '$gesture');
      }
    });

    test('every gesture has a default it is allowed to carry', () {
      for (final gesture in TempleGesture.values) {
        expect(
          TempleGestureRules.allowed[gesture],
          contains(TempleGestureRules.defaults[gesture]),
        );
        expect(TempleGestureRules.firmwareMeaning[gesture], isNotNull);
      }
    });

    test('stored values survive a rename', () {
      expect(
        GestureAction.fromWire('media_play_pause',
            fallback: GestureAction.firmware),
        GestureAction.mediaPlayPause,
      );
      expect(
        GestureAction.fromWire('something_newer',
            fallback: GestureAction.firmware),
        GestureAction.firmware,
      );
      final wires = GestureAction.values.map((a) => a.wire).toSet();
      expect(wires, hasLength(GestureAction.values.length));
    });
  });
}
