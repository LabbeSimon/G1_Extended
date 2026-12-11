import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/models/g1/lens_framebuffer.dart';
import 'package:g1_extended/models/g1/navigation.dart';
import 'package:g1_extended/models/g1/text.dart';
import 'package:g1_extended/services/lens_emulator.dart';
import 'package:g1_extended/services/lens_renderer.dart';
import 'package:g1_extended/utils/lens_font.dart';
import 'package:g1_extended/widgets/lens_panel.dart';

void main() {
  testWidgets('the panel draws what the emulator decoded', (tester) async {
    final emulator = LensEmulator();
    for (final packet in TextMessage('bonjour la lentille').constructSendText()) {
      emulator.consume(packet);
    }

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: LensPanel(state: emulator.state)),
      ),
    );
    // Rasterising goes through the real engine, which needs a real event
    // loop: pumpWidget alone would leave the panel empty for ever.
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();

    expect(find.byType(LensPanel), findsOneWidget);
    expect(find.textContaining('status 0x'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an empty state says so rather than looking asleep',
      (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: LensPanel(state: LensState())),
      ),
    );
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();

    expect(find.text('blank'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the lens can be exported as a PNG', (tester) async {
    final emulator = LensEmulator()
      ..consume(TextMessage('export').constructSendText().first);

    Uint8List? png;
    await tester.runAsync(() async {
      final frame = await LensRenderer.rasterise(emulator.state);
      png = await LensRenderer.toPng(frame);
    });

    expect(png, isNotNull);
    // Eight bytes of PNG signature, which is what makes it openable rather
    // than a buffer we called an image.
    expect(png!.sublist(0, 8), [137, 80, 78, 71, 13, 10, 26, 10]);
  });

  // Placement measured in emulation of the firmware 1.6.6 (the test bench's
  // comparison page): what the preview draws must sit where the glasses
  // draw it, even though the glyphs differ.
  group('Where the glasses draw', () {
    Future<LensFramebuffer> render(WidgetTester tester, LensState state) async {
      late LensFramebuffer frame;
      await tester.runAsync(() async {
        frame = await LensRenderer.rasterise(state, now: DateTime(2026));
      });
      return frame;
    }

    LensState text(String text, {int status = TextStatus.complete}) =>
        LensState(surface: LensSurface.text, text: text, screenStatus: status);

    ({int left, int top, int right, int bottom})? ink(
        LensFramebuffer f, int x0, int y0, int x1, int y1) {
      int? l, t, r, b;
      for (var y = y0; y < y1; y++) {
        for (var x = x0; x < x1; x++) {
          if (!f.get(x, y)) continue;
          l = l == null || x < l ? x : l;
          r = r == null || x > r ? x : r;
          t ??= y;
          b = y;
        }
      }
      return l == null ? null : (left: l, top: t!, right: r!, bottom: b!);
    }

    testWidgets('Even AI text from x 120, lines 27 pixels apart from y 32',
        (tester) async {
      final f = await render(tester, text('A\nA\nA\nA\nA'));
      for (var line = 0; line < 5; line++) {
        final top = 32 + 27 * line;
        final box = ink(f, 0, top, 640, top + 27);
        expect(box, isNotNull, reason: 'line $line');
        expect(box!.left, inInclusiveRange(120, 122), reason: 'line $line');
        expect(box.top, greaterThanOrEqualTo(top + 3), reason: 'line $line');
        expect(box.bottom, lessThanOrEqualTo(top + 26), reason: 'line $line');
      }
    });

    testWidgets('each character where the firmware puts it', (tester) async {
      // 14-pixel glyphs and a 2-pixel gap, as the firmware adds them up.
      final f = await render(tester, text('mmmm'));
      final box = ink(f, 0, 32, 640, 59)!;
      final width = LensFont.measure('mmmm');
      expect(box.right - 120 + 1, inInclusiveRange(width - 4, width));
    });

    testWidgets('a line too wide is broken at the character, the sixth is lost',
        (tester) async {
      final f = await render(tester, text('${'m' * 40}\nb\nc\nd\ne'));
      // Forty "m" do not fit 472 pixels: the glasses carry the rest over.
      expect(ink(f, 0, 59, 640, 86), isNotNull);
      expect(f.lostLines, 1);
    });

    testWidgets('0x70 is drawn from the origin, 576 pixels wide',
        (tester) async {
      final f = await render(tester, text('A', status: TextStatus.plain));
      expect(ink(f, 0, 32, 640, 59)!.left, inInclusiveRange(32, 34));
    });

    testWidgets('a text kept up has the ring at its left', (tester) async {
      final held = await render(tester, text('A', status: TextStatus.showing));
      expect(ink(held, 30, 80, 60, 115), isNotNull);
      final done = await render(tester, text('A'));
      expect(ink(done, 30, 80, 60, 115), isNull);
    });

    testWidgets('several pages have a scroll bar at x 604', (tester) async {
      final first = await render(
          tester,
          const LensState(
              surface: LensSurface.text,
              text: 'A',
              screenStatus: TextStatus.showing,
              scrollBarHidden: false));
      expect(first.get(LensRenderer.scrollBarX, 100), isTrue);
      expect(ink(first, 598, 30, 612, 45)!.top, 34, reason: 'cursor at 0 %');
      final last = await render(
          tester,
          const LensState(
              surface: LensSurface.text,
              text: 'A',
              screenStatus: TextStatus.showing,
              scrollPercent: 100,
              scrollBarHidden: false));
      expect(ink(last, 598, 150, 612, 175)!.bottom, 165,
          reason: 'cursor at 100 %, from 157 to 165');
      final single = await render(tester, text('A'));
      expect(single.get(LensRenderer.scrollBarX, 100), isFalse);
    });

    testWidgets('a notification is an icon at (32, 90)', (tester) async {
      final f = await render(
          tester, const LensState(surface: LensSurface.notification));
      final box = ink(f, 0, 0, 640, 200)!;
      expect(box.left, greaterThanOrEqualTo(32));
      expect(box.right, lessThanOrEqualTo(51));
      expect(box.top, greaterThanOrEqualTo(90));
      expect(box.bottom, lessThanOrEqualTo(109));
    });

    testWidgets('an image lights its index 0, from the top left corner',
        (tester) async {
      // 8 by 2, one bit per pixel, rows bottom up and padded to 4 bytes:
      // the top row 0x0F (its left half index 0), the bottom one all 1.
      final bmp = <int>[
        0x42, 0x4D, 70, 0, 0, 0, 0, 0, 0, 0, 62, 0, 0, 0, //
        40, 0, 0, 0, 8, 0, 0, 0, 2, 0, 0, 0, 1, 0, 1, 0, //
        0, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, //
        0, 0, 0, 0, 0, 0, 0, 0, //
        0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0, //
        0xFF, 0, 0, 0, 0x0F, 0, 0, 0,
      ];
      final f = await render(
          tester,
          LensState(
              surface: LensSurface.image,
              image: Uint8List.fromList(bmp),
              imageComplete: true));
      expect([for (var x = 0; x < 8; x++) f.get(x, 0)],
          [true, true, true, true, false, false, false, false]);
      expect([for (var x = 0; x < 8; x++) f.get(x, 1)], everyElement(isFalse));
    });

    testWidgets('navigation: clock, trip, road, arrow, distance',
        (tester) async {
      final emulator = LensEmulator();
      var seq = 0;
      emulator.consume(NavigationProtocol.start(seq: ++seq));
      final waiting = await render(tester, emulator.state);
      expect(waiting.lit, 0, reason: 'waiting for the maps');
      for (final frame in NavigationProtocol.blankMaps(() => ++seq)) {
        emulator.consume(frame);
      }
      emulator.consume(NavigationProtocol.route(
        seq: ++seq,
        icon: NavigationIcon.right,
        remainingTime: '12 min',
        remainingDistance: '3,4 km',
        roadName: 'Rue de la République',
        nextDirectionDistance: '200 m',
      ));
      expect(emulator.state.navigation!.road, 'Rue de la République');
      final f = await render(tester, emulator.state);
      expect(ink(f, 32, 32, 120, 59), isNotNull, reason: 'clock');
      expect(ink(f, 264, 32, 470, 59)!.left, inInclusiveRange(264, 266));
      expect(ink(f, 32, 61, 470, 88), isNotNull, reason: 'road');
      final arrow = ink(f, 32, 89, 90, 139)!;
      expect(arrow.left, 32);
      expect(arrow.bottom, 138);
      expect(ink(f, 32, 140, 240, 167), isNotNull, reason: 'distance');

      emulator.consume(NavigationProtocol.exit(seq: ++seq));
      expect(emulator.state.surface, LensSurface.blank);
    });
  });
}
