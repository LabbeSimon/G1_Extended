import 'dart:typed_data';

/// The lens as pixels, not as bytes.
///
/// Every other model here describes what the glasses are *told*. This one
/// describes what the wearer would *see*, which is a different thing and the
/// one that actually goes wrong: a line that runs off the panel, a page that
/// needed two screens and got one, a bitmap that dithered into a smear. None
/// of that shows up in a byte log, and none of it can be caught without the
/// glasses on your face — unless the app draws the panel itself.
///
/// The firmware's own frame buffer, in its coordinates: 640 by 200 pixels
/// (analysed in firmware 1.6.6), each screen drawn where the glasses draw
/// it. Verified in emulation of the firmware 1.6.6: Even AI text from x 120,
/// its lines 27 pixels apart from y 32, an image from the top left corner.
///
/// One byte per pixel rather than one bit: at this size the packing costs
/// more arithmetic than the memory is worth, and every drawing routine
/// stays a single line.
class LensFramebuffer {
  static const int width = 640;
  static const int height = 200;

  /// Where the text screens start: the default position of the glasses'
  /// frame, which the wearer can move (analysed in firmware 1.6.6). An image
  /// ignores it and starts at (0, 0).
  static const int originX = 32;
  static const int originY = 32;

  /// The box the text command's Even AI pages are composed in (statuses
  /// 0x30 to 0x60): 472 pixels, 88 past the origin.
  static const int textLeft = originX + 88;
  static const int textWidth = 472;

  /// The box of the plain text status 0x70: 576 pixels from the origin.
  static const int plainTextLeft = originX;
  static const int plainTextWidth = 576;

  /// Height of a text box: five lines of 27 pixels, and one to spare.
  static const int textHeight = 136;

  /// The bitmap canvas the protocol drives, from the top left corner, and
  /// the size every BMP sent to the glasses is expected to have (see
  /// `lib/utils/bitmap.dart`).
  static const int imageWidth = 576;
  static const int imageHeight = 136;

  LensFramebuffer() : pixels = Uint8List(width * height);

  LensFramebuffer.fromPixels(this.pixels)
      : assert(pixels.length == width * height);

  /// 0 for a dark pixel, 1 for a lit one. Row-major, top row first.
  final Uint8List pixels;

  /// Lines of text the glasses would drop: past the fifth, or past the
  /// bottom of the box. Set by whoever draws the text.
  int lostLines = 0;

  void clear() => pixels.fillRange(0, pixels.length, 0);

  void set(int x, int y, {bool on = true}) {
    if (x < 0 || x >= width || y < 0 || y >= height) return;
    pixels[y * width + x] = on ? 1 : 0;
  }

  bool get(int x, int y) {
    if (x < 0 || x >= width || y < 0 || y >= height) return false;
    return pixels[y * width + x] == 1;
  }

  void fillRect(int x, int y, int w, int h, {bool on = true}) {
    final x0 = x < 0 ? 0 : x;
    final x1 = (x + w) > width ? width : (x + w);
    if (x0 >= x1) return;
    final value = on ? 1 : 0;
    final y0 = y < 0 ? 0 : y;
    final y1 = (y + h) > height ? height : (y + h);
    for (var row = y0; row < y1; row++) {
      pixels.fillRange(row * width + x0, row * width + x1, value);
    }
  }

  /// How many pixels are lit. The cheapest possible "something rendered".
  int get lit {
    var total = 0;
    for (final p in pixels) {
      total += p;
    }
    return total;
  }

  /// The share of the panel that is lit, from 0 to 1.
  ///
  /// On a see-through display this is not an aesthetic measure: every lit
  /// pixel is a piece of the world the wearer stops seeing. Designs built
  /// for the G2 by people who measure this land between three and four per
  /// cent per screen, and outline shapes rather than filled ones are how
  /// they get there. Worth watching whenever a banner or a bitmap looks
  /// heavy on the face without looking heavy in the preview.
  double get inkRatio => lit / (width * height);

  /// The last row holding anything, or -1 on an empty panel.
  ///
  /// A last lit row sitting on [height] minus one is the sign that content
  /// ran past the bottom of the lens instead of fitting on it.
  int get lastLitRow {
    for (var y = height - 1; y >= 0; y--) {
      final start = y * width;
      for (var x = 0; x < width; x++) {
        if (pixels[start + x] != 0) return y;
      }
    }
    return -1;
  }

  /// True when something is lit in the rows of the text box, between the
  /// icon the glasses draw at the origin and the box, or between the box
  /// and its scroll bar.
  ///
  /// The glasses break a line that would cross the box themselves, so the
  /// text drawn here never does; a bitmap or a 0x70 page legitimately may.
  bool get spillsOutsideTextColumn {
    const iconRight = originX + 24;
    const barLeft = textLeft + textWidth + 8;
    for (var y = originY; y < originY + textHeight; y++) {
      final start = y * width;
      for (var x = iconRight; x < textLeft; x++) {
        if (pixels[start + x] != 0) return true;
      }
      for (var x = textLeft + textWidth; x < barLeft; x++) {
        if (pixels[start + x] != 0) return true;
      }
    }
    return false;
  }

  /// Reads a rasterised RGBA buffer back as one bit per pixel.
  ///
  /// This is how text gets into the framebuffer: Flutter draws it with real
  /// glyphs and real metrics into an offscreen canvas, and the result is
  /// thresholded here. Drawing our own 5x7 font would be less code and a
  /// worse answer — it would lie about accents and every non-Latin script.
  factory LensFramebuffer.fromRgba(Uint8List rgba, {int threshold = 128}) {
    final frame = LensFramebuffer();
    final count = width * height;
    if (rgba.length < count * 4) {
      throw ArgumentError('expected ${count * 4} RGBA bytes, got ${rgba.length}');
    }
    for (var i = 0; i < count; i++) {
      final o = i * 4;
      // Luminance is overkill for what is already black-on-white; the green
      // channel alone is what the lens shows anyway.
      final value = rgba[o + 1];
      frame.pixels[i] = value >= threshold ? 1 : 0;
    }
    return frame;
  }

  /// Draws a 1-bit BMP as the glasses do, from the top left corner of the
  /// frame buffer.
  ///
  /// Analysed in firmware 1.6.6 and verified in emulation: the palette is
  /// ignored and the pixels of index 0 are the lit ones, so a BMP drawn
  /// light on dark shows dark on light. Rows are stored bottom up and padded
  /// to four bytes; a BMP that is not one bit per pixel, or stored top down
  /// (negative height), draws nothing. False when nothing could be drawn.
  bool blitBmp(List<int> bmp) {
    if (bmp.length < 30 || bmp[0] != 0x42 || bmp[1] != 0x4D) return false;
    int u32(int at) =>
        bmp[at] | bmp[at + 1] << 8 | bmp[at + 2] << 16 | bmp[at + 3] << 24;
    final offset = u32(10);
    final bmpWidth = u32(18).toSigned(32);
    final bmpHeight = u32(22).toSigned(32);
    final bitsPerPixel = bmp[28] | bmp[29] << 8;
    if (bitsPerPixel != 1 || bmpWidth <= 0 || bmpHeight <= 0) return false;

    final rowBytes = ((bmpWidth + 31) >> 5) * 4;
    final rows = bmpHeight < height ? bmpHeight : height;
    final columns = bmpWidth < width ? bmpWidth : width;
    for (var y = 0; y < rows; y++) {
      final start = offset + (bmpHeight - 1 - y) * rowBytes;
      if (start + rowBytes > bmp.length) continue;
      for (var x = 0; x < columns; x++) {
        final bit = bmp[start + (x >> 3)] & (0x80 >> (x & 7));
        pixels[y * width + x] = bit == 0 ? 1 : 0;
      }
    }
    return true;
  }

  /// Paints the framebuffer as RGBA, ready for `decodeImageFromPixels`.
  ///
  /// Colours are passed in rather than hard-coded: the mirror wants the
  /// lens's green on black, a screenshot or a test wants black on white.
  Uint8List toRgba({int onArgb = 0xFF7CFFB2, int offArgb = 0xFF000000}) {
    final out = Uint8List(width * height * 4);
    for (var i = 0; i < pixels.length; i++) {
      final argb = pixels[i] == 1 ? onArgb : offArgb;
      final o = i * 4;
      out[o] = (argb >> 16) & 0xFF;
      out[o + 1] = (argb >> 8) & 0xFF;
      out[o + 2] = argb & 0xFF;
      out[o + 3] = (argb >> 24) & 0xFF;
    }
    return out;
  }
}
