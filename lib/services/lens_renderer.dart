import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'package:g1_extended/models/g1/lens_framebuffer.dart';
import 'package:g1_extended/models/g1/navigation.dart';
import 'package:g1_extended/services/lens_emulator.dart';
import 'package:g1_extended/utils/lens_font.dart';
import 'package:g1_extended/utils/lens_layout.dart';

/// Draws a decoded lens state as the pixels the wearer would see, where the
/// glasses draw them.
///
/// Kept out of the widget so the same rendering serves three callers that
/// have nothing else in common: the mirror on screen, the PNG handed to the
/// share sheet, and a test that wants to assert on pixels without a phone.
///
/// Placement follows the firmware 1.6.6, analysed and compared in emulation
/// (the test bench's comparison page): the text box, the line pitch, where
/// each character starts (the firmware's own widths, [LensFont]), where it
/// breaks a line, the icon and scroll bar beside the text, the notification
/// icon, the navigation screen, the image and its polarity. The glyphs are
/// not the firmware's, which is not published: the phone's font draws each
/// character in the room the firmware gives it, and the result is
/// thresholded to one bit.
abstract final class LensRenderer {
  /// The phone's font, for the glyphs.
  static const String fontFamily = 'sans-serif';

  /// The size that gives capitals the firmware's 16 pixels.
  static const double fontSize = 22;

  /// From the top of a line to its baseline: capitals from 5 to 20,
  /// descenders to 25, as the firmware draws them.
  static const int baseline = 21;

  /// The glasses' scroll bar: a line 572 pixels past the origin, a cursor
  /// 8 by 9 that travels 123 pixels from the top of the box.
  static const int scrollBarX = LensFramebuffer.originX + 572;
  static const int _cursorWidth = 8;
  static const int _cursorHeight = 9;
  static const int _cursorTravel = LensFramebuffer.textHeight - 13;

  /// Draws the state, rasterises it, and thresholds it to one bit.
  ///
  /// [now] is the time on the navigation screen's clock.
  static Future<LensFramebuffer> rasterise(
    LensState state, {
    DateTime? now,
  }) async {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.drawRect(
      Rect.fromLTWH(0, 0, LensFramebuffer.width.toDouble(),
          LensFramebuffer.height.toDouble()),
      Paint()..color = const Color(0xFF000000),
    );

    var lost = 0;
    switch (state.surface) {
      case LensSurface.blank || LensSurface.image || LensSurface.notification:
        break;
      case LensSurface.text:
        lost = _paintText(canvas, state);
      case LensSurface.navigation:
        _paintNavigation(canvas, state.navigation, now ?? DateTime.now());
    }

    final picture = recorder.endRecording();
    final raster = await picture.toImage(
      LensFramebuffer.width,
      LensFramebuffer.height,
    );
    picture.dispose();
    final rgba = await raster.toByteData(format: ui.ImageByteFormat.rawRgba);
    raster.dispose();
    final frame = rgba == null
        ? LensFramebuffer()
        : LensFramebuffer.fromRgba(rgba.buffer.asUint8List());
    frame.lostLines = lost;

    // Drawn pixel by pixel, after the threshold: they are pixel art on the
    // glasses too.
    switch (state.surface) {
      case LensSurface.image:
        final bytes = state.image;
        if (bytes != null && state.imageComplete) frame.blitBmp(bytes);
      case LensSurface.notification:
        _notificationIcon(frame);
      case LensSurface.text:
        _textDecorations(frame, state);
      case LensSurface.navigation:
        final nav = state.navigation;
        if (nav != null && nav.drawn && nav.routed) {
          _arrow(frame, nav.icon, LensFramebuffer.originX,
              LensFramebuffer.originY + 57);
        }
      case LensSurface.blank:
        break;
    }
    return frame;
  }

  /// The framebuffer as an image, in the lens's green on black.
  static Future<ui.Image> toImage(LensFramebuffer frame) {
    final completer = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      frame.toRgba(),
      LensFramebuffer.width,
      LensFramebuffer.height,
      ui.PixelFormat.rgba8888,
      completer.complete,
    );
    return completer.future;
  }

  /// The framebuffer as a PNG, enlarged so its pixels survive a screen that
  /// is not a waveguide.
  ///
  /// Nearest-neighbour on purpose: a smoothed enlargement would invent grey
  /// where the lens only has on and off.
  static Future<Uint8List?> toPng(
    LensFramebuffer frame, {
    int scale = 2,
  }) async {
    final image = await toImage(frame);
    final width = LensFramebuffer.width * scale;
    final height = LensFramebuffer.height * scale;

    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawImageRect(
      image,
      Rect.fromLTWH(0, 0, LensFramebuffer.width.toDouble(),
          LensFramebuffer.height.toDouble()),
      Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
      Paint()..filterQuality = FilterQuality.none,
    );

    final scaled = await recorder.endRecording().toImage(width, height);
    image.dispose();
    final png = await scaled.toByteData(format: ui.ImageByteFormat.png);
    scaled.dispose();
    return png?.buffer.asUint8List();
  }

  /// The text box for [status]: the Even AI box (0x30 to 0x60) or the wider
  /// one of 0x70. Null when the glasses show no text for it: below 0x30 the
  /// screen closes as it opens, 0x60 shows the firmware's own page.
  static ({int left, int width})? textBox(int status) {
    final kind = status & 0xF0;
    if (kind == 0x70) {
      return (
        left: LensFramebuffer.plainTextLeft,
        width: LensFramebuffer.plainTextWidth,
      );
    }
    if (kind < 0x30 || kind == 0x60 || kind > 0x70) return null;
    return (left: LensFramebuffer.textLeft, width: LensFramebuffer.textWidth);
  }

  /// The firmware's own page for status 0x60, in English.
  static const String networkError =
      'Even AI is unable to connect to the network';

  /// Returns the lines the glasses would drop.
  static int _paintText(Canvas canvas, LensState state) {
    if ((state.screenStatus & 0xF0) == 0x60) {
      return _paintLines(canvas, networkError, LensFramebuffer.textLeft,
          LensFramebuffer.textWidth);
    }
    final box = textBox(state.screenStatus);
    if (box == null) return 0;
    return _paintLines(canvas, state.text, box.left, box.width);
  }

  /// Draws [text] the way the firmware's text routine does (analysed in
  /// firmware 1.6.6): `\n` and `\r` each start a line, a character whose
  /// advance would cross [width] starts one too, at the character; lines
  /// are [LensLayout.lineHeight] apart from the top of the box, five at
  /// most, and the rest is dropped. Returns how many lines were dropped.
  static int _paintLines(Canvas canvas, String text, int left, int width) {
    final codes = text.runes.toList();
    var line = 0;
    var x = 0;
    var lineHasInk = false;
    var lost = 0;
    const lines = LensLayout.linesPerScreen;
    for (var i = 0; i < codes.length; i++) {
      final c = codes[i];
      if (c == 0x0A || c == 0x0D) {
        line++;
        x = 0;
        lineHasInk = false;
        continue;
      }
      if (LensFont.isSkipped(c)) continue;
      final advance =
          LensFont.advance(c, i + 1 < codes.length ? codes[i + 1] : 0);
      if (x + advance > width) {
        line++;
        x = 0;
        lineHasInk = false;
      }
      if (line >= lines) {
        if (!lineHasInk && c != 0x20) {
          lost++;
          lineHasInk = true;
        }
        x += advance;
        continue;
      }
      _glyph(canvas, c, left + x,
          LensFramebuffer.originY + line * LensLayout.lineHeight, advance);
      x += advance;
    }
    return lost;
  }

  /// One character in the [advance] pixels the firmware gives it, its
  /// baseline where the firmware's is.
  static void _glyph(
    Canvas canvas,
    int c,
    int x,
    int top,
    int advance, {
    bool bold = false,
  }) {
    if (c == 0x20 || advance <= 0) return;
    final painter = TextPainter(
      text: TextSpan(
        text: String.fromCharCode(c),
        style: TextStyle(
          color: const Color(0xFFFFFFFF),
          fontSize: fontSize,
          fontFamily: fontFamily,
          fontWeight: bold ? FontWeight.bold : FontWeight.normal,
          height: 1,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final drawn = painter.width;
    if (drawn <= 0) {
      painter.dispose();
      return;
    }
    final ascent =
        painter.computeDistanceToActualBaseline(TextBaseline.alphabetic);
    canvas
      ..save()
      ..translate(x.toDouble(), (top + baseline) - ascent)
      ..scale(advance / drawn, 1);
    painter.paint(canvas, Offset.zero);
    canvas.restore();
    painter.dispose();
  }

  /// [text] on one line from ([x], [top]), cut where it would cross
  /// [width], as the navigation screen's one-line fields are.
  static void _paintField(
    Canvas canvas,
    String text,
    int x,
    int top,
    int width, {
    bool bold = false,
  }) {
    final codes = text.runes.toList();
    var at = 0;
    for (var i = 0; i < codes.length; i++) {
      final c = codes[i];
      if (LensFont.isSkipped(c)) continue;
      final advance =
          LensFont.advance(c, i + 1 < codes.length ? codes[i + 1] : 0);
      if (at + advance > width) break;
      _glyph(canvas, c, x + at, top, advance, bold: bold);
      at += advance;
    }
  }

  /// The icon the glasses animate left of a text kept up (status 0x30),
  /// and the scroll bar right of a text of several pages. Measured in
  /// emulation of the firmware 1.6.6.
  static void _textDecorations(LensFramebuffer frame, LensState state) {
    final kind = state.screenStatus & 0xF0;
    if (kind < 0x30 || kind > 0x60) return;
    if (kind == 0x30) _evenAiIcon(frame);
    if (state.scrollBarHidden) return;
    const top = LensFramebuffer.originY;
    const bottom = top + LensFramebuffer.textHeight - 1;
    final percent = state.scrollPercent.clamp(0, 100);
    final cursorTop = top + 2 + percent * _cursorTravel ~/ 100;
    final cursorBottom = cursorTop + _cursorHeight - 1;
    for (var y = top; y <= bottom; y++) {
      if (y >= cursorTop - 2 && y <= cursorBottom + 2) continue;
      frame.set(scrollBarX, y);
    }
    const left = scrollBarX - 3;
    const right = left + _cursorWidth - 1;
    for (var x = left; x <= right; x++) {
      frame.set(x, cursorTop);
      frame.set(x, cursorBottom);
    }
    for (var y = cursorTop; y <= cursorBottom; y++) {
      frame.set(left, y);
      frame.set(right, y);
    }
  }

  /// Where the glasses animate their icon, a 10-pixel ring at its fullest,
  /// left of a text kept up; drawn here as a still ring.
  static void _evenAiIcon(LensFramebuffer frame) {
    const x0 = LensFramebuffer.originX + 5;
    const y0 = LensFramebuffer.originY + 59;
    for (var dy = 0; dy < 10; dy++) {
      for (var dx = 0; dx < 10; dx++) {
        final r2 = (dx - 4.5) * (dx - 4.5) + (dy - 4.5) * (dy - 4.5);
        if (r2 >= 9 && r2 <= 25) frame.set(x0 + dx, y0 + dy);
      }
    }
  }

  /// A speech bubble in the 20-pixel square where the glasses put the icon
  /// of a new notification, 58 pixels under the origin: an outline, two
  /// lines inside, a tail under its left corner.
  static void _notificationIcon(LensFramebuffer frame) {
    const x = LensFramebuffer.originX;
    const y = LensFramebuffer.originY + 58;
    frame
      ..fillRect(x + 2, y, 16, 2)
      ..fillRect(x, y + 2, 2, 16)
      ..fillRect(x + 18, y + 2, 2, 12)
      ..fillRect(x + 6, y + 14, 12, 2)
      ..fillRect(x + 5, y + 5, 10, 2)
      ..fillRect(x + 5, y + 9, 10, 2)
      ..fillRect(x + 4, y + 16, 2, 2)
      ..fillRect(x + 2, y + 18, 2, 2);
  }

  /// The navigation screen once both maps and a route have arrived; before
  /// that the glasses show a waiting animation, left dark here. Positions
  /// measured in emulation of the firmware 1.6.6: the clock and the trip's
  /// time and distance on the first line, the road under them, the arrow,
  /// then the distance to the turn. The maps sent by this app are blank.
  static void _paintNavigation(
    Canvas canvas,
    LensNavigation? nav,
    DateTime now,
  ) {
    if (nav == null || !nav.drawn || !nav.routed) return;
    const x0 = LensFramebuffer.originX;
    const y0 = LensFramebuffer.originY;
    final clock = '${now.hour.toString().padLeft(2, '0')}:'
        '${now.minute.toString().padLeft(2, '0')}';
    _paintField(canvas, clock, x0, y0 + 1, 200, bold: true);
    final trip = [nav.remainingTime, nav.remainingDistance]
        .where((s) => s.isNotEmpty)
        .join(' ');
    _paintField(canvas, trip, x0 + 232, y0, 430 - 232);
    final road = nav.arrival ?? nav.road;
    _paintField(canvas, road, x0, y0 + 29, 430);
    _paintField(canvas, nav.distance, x0, y0 + 108, 200);
  }

  /// A turn arrow, 50 pixels square from ([x], [y]). The glasses draw their
  /// own set; this one only says which way.
  static void _arrow(LensFramebuffer frame, int icon, int x, int y) {
    const stroke = 5;
    final right = {
      NavigationIcon.right,
      NavigationIcon.slightRight,
      NavigationIcon.sharpRight,
      NavigationIcon.mergeRight,
      NavigationIcon.forkRight,
    }.contains(icon);
    final left = {
      NavigationIcon.left,
      NavigationIcon.slightLeft,
      NavigationIcon.sharpLeft,
      NavigationIcon.mergeLeft,
      NavigationIcon.forkLeft,
    }.contains(icon);
    if (!right && !left) {
      // Straight on: a shaft and a head pointing up.
      frame.fillRect(x + 22, y + 10, stroke, 40);
      for (var i = 0; i < 4; i++) {
        frame.fillRect(x + 22 - (i + 1) * stroke, y + 10 + i * stroke,
            stroke, stroke);
        frame.fillRect(x + 22 + (i + 1) * stroke, y + 10 + i * stroke,
            stroke, stroke);
      }
      return;
    }
    // A shaft up from the bottom, a bar across, a head at its end: the
    // shape the glasses draw for a right turn, mirrored for a left one.
    int mx(int dx, int w) => right ? x + dx : x + 50 - dx - w;
    frame.fillRect(mx(0, stroke), y + 15, stroke, 35);
    frame.fillRect(mx(5, 35), y + 10, 35, stroke);
    for (var i = 0; i < 3; i++) {
      final dx = 35 + i * stroke;
      final spread = (2 - i) * stroke;
      frame.fillRect(mx(dx, stroke), y + 10 - spread, stroke, stroke);
      frame.fillRect(mx(dx, stroke), y + 10 + spread, stroke, stroke);
    }
  }
}
