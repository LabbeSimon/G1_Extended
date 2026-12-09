import 'package:flutter_test/flutter_test.dart';

import 'package:g1_extended/models/g1/command_routing.dart';
import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/models/g1/glasses_settings.dart';
import 'package:g1_extended/models/g1/note.dart';
import 'package:g1_extended/models/g1/notification.dart';
import 'package:g1_extended/models/g1/text.dart';
import 'package:g1_extended/models/g1/voice_note.dart';

/// The routing table, analysed in the firmware 1.6.6: the right temple is
/// the master, and nothing the phone writes is replayed to the other temple.
void main() {
  TempleRoute route(List<int> frame) => CommandRouting.routeFor(frame);

  group('content drawn on the lens goes to both, left first', () {
    test('text, dashboard, teleprompter, navigation, translation, Even AI',
        () {
      for (final command in [
        0x06, 0x09, 0x0A, 0x0D, 0x0F, 0x1C, 0x1F, 0x22, 0x24, //
        0x4E, 0x52, 0x53, 0x54, 0x55, 0x56,
      ]) {
        expect(route([command, 0x00]), TempleRoute.display,
            reason: '0x${command.toRadixString(16)}');
      }
      expect(TempleRoute.display.sides, [GlassSide.left, GlassSide.right]);
      expect(TempleRoute.display.waitsForRightReply, isTrue);
    });

    test('a text page is content', () {
      expect(route(TextMessage('hello').constructSendText().first),
          TempleRoute.display);
    });

    test('a quick note written or deleted is content', () {
      final note = Note(noteNumber: 1, name: 'n', text: 't');
      expect(route(note.buildAddCommand()), TempleRoute.display);
      expect(route(note.buildDeleteCommand()), TempleRoute.display);
    });

    test('the dashboard layout is content', () {
      expect(
        route(DashboardLayoutCommand.build(
          mode: DashboardMode.dual,
          pane: DashboardPane.notes,
          sequence: 1,
        )),
        TempleRoute.display,
      );
    });
  });

  group('notifications: the left at least', () {
    test('0x4B and its dismissal', () async {
      final chunks = await G1Notification(
        ncsNotification: NCSNotification(
          msgId: 1,
          action: 0,
          type: 0,
          appIdentifier: 'org.example',
          title: 'Title',
          subtitle: '',
          message: 'hello',
          displayName: 'Example',
        ),
      ).constructNotification();
      for (final chunk in chunks) {
        expect(route(chunk), TempleRoute.notification);
      }
      expect(route([0x4C, 0, 0, 0, 1]), TempleRoute.notification);
    });

    test('left first, and only the left decides', () {
      expect(TempleRoute.notification.sides.first, GlassSide.left);
      expect(TempleRoute.notification.required, {GlassSide.left});
    });
  });

  group('settings the right applies and relays: right only', () {
    test('dashboard start mode, double tap, long press, language', () {
      expect(route([0x08, 0x06, 0x00, 0x01, 0x03, 0x01]),
          TempleRoute.rightRelayed);
      expect(route([0x26, 0x06, 0x00, 0x01, 0x05, 0x02]),
          TempleRoute.rightRelayed);
      expect(route([0x26, 0x06, 0x00, 0x01, 0x07, 0x01]),
          TempleRoute.rightRelayed);
      expect(route([0x3D, 0x06, 0x00, 0x01, 0x01, 0x02]),
          TempleRoute.rightRelayed);
    });

    test('the left echo is never asked for', () {
      expect(TempleRoute.rightRelayed.sides, [GlassSide.right]);
      expect(TempleRoute.rightRelayed.required, {GlassSide.right});
    });

    test('other 0x26 sub-commands are handled by each temple', () {
      final position = const DisplayPosition(height: 4, depth: 5)
          .buildSetCommand(sequence: 1, preview: true);
      expect(route(position), TempleRoute.each);
    });
  });

  group('what only the right runs: right only', () {
    test('#p, head-up angle, its read, horizontal pitch, dashboard lock', () {
      expect(route(HeadPitch.buildCommand()), TempleRoute.rightOnly);
      expect(route(const HeadUpAngle(30).buildSetCommand()),
          TempleRoute.rightOnly);
      expect(route(HeadUpAngle.buildGetCommand()), TempleRoute.rightOnly);
      expect(route(ZeroCalibration.buildBegin()), TempleRoute.rightOnly);
      expect(route(ZeroCalibration.buildDashboardLock()),
          TempleRoute.rightOnly);
    });

    test('voice recordings', () {
      expect(route(VoiceNote.buildListCommand(1)), TempleRoute.rightOnly);
      expect(route(VoiceNote(index: 1).buildFetchCommand(1)),
          TempleRoute.rightOnly);
      expect(route(VoiceNote(index: 1).buildDeleteCommand(1)),
          TempleRoute.rightOnly);
    });

    test('other # commands go to each temple', () {
      expect(route(DeviceInfo.buildFirmwareCommand()), TempleRoute.each);
    });
  });

  group('each temple on its own link', () {
    test('reads, battery, silent mode, brightness, unpair, upgrade, exit', () {
      for (final command in [
        0x01, 0x03, 0x04, 0x15, 0x16, 0x17, 0x18, 0x20, 0x27, //
        0x29, 0x2B, 0x2C, 0x34, 0x37, 0x3A, 0x3B, 0x47, 0x4A, 0x4D,
      ]) {
        expect(route([command, 0x01]), TempleRoute.each,
            reason: '0x${command.toRadixString(16)}');
      }
      expect(TempleRoute.each.required, {GlassSide.left, GlassSide.right});
      expect(TempleRoute.each.waitsForRightReply, isFalse);
    });

    test('an empty frame goes nowhere in particular', () {
      expect(route(const []), TempleRoute.each);
    });
  });

  group('matching the right temple\'s answer', () {
    test('any answer with the same command, by default', () {
      expect(CommandRouting.replyMatcher([0x4E, 0x00]), isNull);
    });

    test('a quick-note write does not take a recording list for its answer',
        () {
      final note = Note(noteNumber: 1, name: 'n', text: 't').buildAddCommand();
      final matches = CommandRouting.replyMatcher(note)!;
      expect(matches([0x1E, 0x06, 0x00, 0x01, 0x03, 0xC9]), isTrue);
      expect(matches([0x1E, 0x10, 0x00, 0x01, 0x01, 0xC9]), isFalse);
    });
  });
}
