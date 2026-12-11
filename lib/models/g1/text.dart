import 'package:g1_extended/models/g1/commands.dart';
import 'package:g1_extended/models/g1/even_ai.dart';
import 'package:flutter/foundation.dart';
import 'package:g1_extended/utils/glasses_text.dart';
import 'package:g1_extended/utils/lens_layout.dart';
import 'package:g1_extended/models/g1/hash_commands.dart';

/// The status byte of a 0x4E message, as analysed in firmware 1.6.6.
///
/// Only the high nibble is read: 0x30 and 0x31 behave alike, and so do 0x70
/// and 0x71. What differs between them is how long the text stays.
abstract final class TextStatus {
  /// Shown until something else replaces or clears it: the glasses never
  /// close it by themselves. With 0x30 to 0x60 a single tap is reported to
  /// the phone (F5 01) and does nothing else on the glasses; everything that
  /// answers a tap on the app's pages relies on that.
  static const int showing = 0x30;

  /// Shown, then closed by the glasses about eight seconds later.
  static const int complete = 0x40;

  /// Kept up like [showing], but still: no animated Even AI ring beside it
  /// and no animation when it is redrawn. Analysed in firmware 1.6.6, it
  /// moves a text already up (state above 6) to the "manual" state 9, which
  /// nothing closes but the wearer, `18` or another screen; on a closed
  /// screen it opens nothing, so it always follows [TextMessage.opener] or
  /// another text. Taps are reported as with [showing]. Verified in
  /// emulation of the 1.6.6: drawn on both lenses, kept, redrawn in place,
  /// no ring.
  static const int still = 0x50;

  /// Plain text: a 576-pixel box with no scroll bar, never closed by the
  /// glasses either. Taps are no longer reported: nothing that waits for a
  /// tap may use it.
  static const int plain = 0x70;
}

class TextMessage {
  final String text;

  /// How wide a line is allowed to be, in pixels: the 472-pixel box of
  /// the Even AI statuses unless told otherwise. See [LensLayout].
  final int width;

  /// Leaves the text up when the last page is sent, instead of letting the
  /// glasses close it eight seconds later. Whoever holds it clears it.
  final bool hold;

  /// Leaves it up too, with [TextStatus.still] rather than
  /// [TextStatus.showing]: no ring, nothing animated, for a text that stays
  /// a long time and is refreshed in place. Whoever holds it clears it.
  final bool still;

  TextMessage(
    this.text, {
    this.width = LensLayout.textWidth,
    this.hold = false,
    this.still = false,
  });

  /// The status of the last page.
  int get _lastStatus => still
      ? TextStatus.still
      : hold
          ? TextStatus.showing
          : TextStatus.complete;

  /// Kept for the Debug screen's comparison: the three behaviours a status
  /// byte can have.
  static const List<int> debugStatuses = [
    TextStatus.showing,
    TextStatus.complete,
    TextStatus.plain,
  ];

  /// Numbers the messages, so the two temples and their answers can tell
  /// one page from the next: the right temple uses it to check that the
  /// left one shows the same page.
  static int _seq = 0;

  static int _nextSeq() => _seq = (_seq + 1) & 0xFF;

  /// The nine bytes before the text in every `4E` frame.
  static const int headerLength = 9;

  /// Whether [packet] ends a message: a page too long for one frame goes
  /// out in pieces, and only the last one completes it.
  static bool endsPage(List<int> packet) =>
      packet.length < headerLength || packet[3] >= packet[2] - 1;

  /// The most UTF-8 text one 0x4E message may carry before the glasses
  /// crash, on every firmware checked.
  ///
  /// Analysed in firmware 1.6.6: every packet of a message is appended to a
  /// buffer with no bound on the total, so past its end the stored length
  /// and the heap after it are overwritten, and the next redraw aborts. The
  /// limit holds for the whole message, however many packets carry it.
  ///
  /// Verified in emulation, the same frames on two firmwares: the one of
  /// 2024-11-14 crashes from 402 bytes, the 1.6.6 from 482. The lower one
  /// holds here: the version a pair runs is not always known before the
  /// first text, and the older firmware is still around.
  static const int firmwareMaxBytes = 401;

  /// What this app sends at most: [firmwareMaxBytes] with a margin, so no
  /// rounding anywhere can bring a message to the edge.
  static const int maxMessageBytes = 400;

  /// [text] as UTF-8, `#` commands neutralized (see [HashCommands]), cut
  /// to [limit] bytes between two characters.
  static List<int> utf8Capped(String text, {int limit = maxMessageBytes}) {
    final bytes = HashCommands.encode(text);
    if (bytes.length <= limit) return bytes;
    var end = limit;
    // Back off continuation bytes (10xxxxxx) to the start of a character.
    while (end > 0 && (bytes[end] & 0xC0) == 0x80) {
      end--;
    }
    debugPrint('TextMessage: ${bytes.length} bytes cut to $end, '
        'the glasses crash past $firmwareMaxBytes');
    return bytes.sublist(0, end);
  }

  /// The most text one frame carries before a page is split. A frame may
  /// not exceed the MTU of 251 this app asks for, less three (248), nor the
  /// 256 bytes the firmware 1.6.6 accepts (analysed): a longer write is
  /// dropped without an answer.
  static const int maxSingleFrameText = 248 - headerLength;

  /// Text bytes per packet of a split page: nine header bytes make a
  /// 200-byte write, as the Even demo app cuts them.
  static const int packetTextBytes = 191;

  /// [bytes] cut into pieces of at most [size], never inside a character.
  ///
  /// Analysed in firmware 1.6.6: its UTF-8 decoder reads a cut sequence as a
  /// different, drawable character ("À", "₀"), so a packet boundary inside
  /// a character could show one.
  static List<List<int>> utf8Chunks(List<int> bytes,
      {int size = packetTextBytes}) {
    final chunks = <List<int>>[];
    var start = 0;
    while (bytes.length - start > size) {
      var end = start + size;
      while (end > start && (bytes[end] & 0xC0) == 0x80) {
        end--;
      }
      chunks.add(bytes.sublist(start, end));
      start = end;
    }
    chunks.add(bytes.sublist(start));
    return chunks;
  }

  /// Where the scroll bar's cursor goes for [page] of [pages], both from 1:
  /// the top on the first page, the bottom on the last.
  @visibleForTesting
  static int scrollPercent(int page, int pages) =>
      pages <= 1 ? 0 : ((page - 1) * 100 / (pages - 1)).round();

  /// One message: the packets that carry [textMessage], in order.
  ///
  /// Every packet of a message shares its sequence number. [page] and
  /// [pages] only place the scroll bar; a single page hides it.
  static List<List<int>> message(
    String textMessage, {
    required int status,
    int page = 1,
    int pages = 1,
  }) {
    final textBytes = utf8Capped(textMessage);
    if (textBytes.length > firmwareMaxBytes) {
      // Unreachable by construction; a crash of the glasses is worse than
      // one of the app.
      throw StateError('0x4E message of ${textBytes.length} bytes');
    }

    final seq = _nextSeq();
    final chunks = textBytes.length <= maxSingleFrameText
        ? [textBytes]
        : utf8Chunks(textBytes);
    return [
      for (var i = 0; i < chunks.length; i++)
        SendResultPacket(
          command: Commands.SEND_RESULT,
          seq: seq,
          totalPackages: chunks.length,
          currentPackage: i,
          screenStatus: status,
          scrollPercent: scrollPercent(page, pages),
          hideScrollBar: pages <= 1,
          data: chunks[i],
        ).build(),
    ];
  }

  /// What goes ahead of a text that may find the text screen closed: one
  /// packet, a blank line kept up ([TextStatus.showing]), under its own
  /// number. See TextScreenTracker for when it is needed.
  ///
  /// Verified in emulation of the firmware 1.6.6 and of the one of
  /// 2024-11-14: the message that opens the screen is not drawn, the lenses
  /// show the firmware's "Even AI listening…" page instead; the next one,
  /// sent once the right temple has answered, is drawn on both lenses. A
  /// blank opener is the shortest message that does it, whatever the page
  /// after it carries.
  static List<int> opener() => SendResultPacket(
        command: Commands.SEND_RESULT,
        seq: _nextSeq(),
        screenStatus: TextStatus.showing,
        data: const [0x20],
      ).build();

  /// One page, with the screen-status byte named rather than assumed.
  ///
  /// The Debug screen sends the same sentence with each of
  /// [debugStatuses], to see on a face how long each one stays.
  List<List<int>> constructPageWithStatus({required int screenStatus}) {
    // Status 0x70 draws in a wider box than the others.
    final box = screenStatus & 0xF0 == TextStatus.plain
        ? LensLayout.plainTextWidth
        : width;
    final lines = LensLayout.wrap(GlassesText.prepare(text), box);
    return message(
      _page(_paginate(lines).first),
      status: screenStatus,
    );
  }

  /// Five lines to a page, and never fewer than one page.
  ///
  /// This read `((lines + 4) / 5).ceil()`, a rounding-up written twice: the
  /// division was not an integer one, so two to five lines came out as two
  /// pages, six to ten as three. The glasses were told of a page that never
  /// came, and the streaming path asked for lines past the end of the text.
  @visibleForTesting
  static int pagesFor(int lineCount) =>
      lineCount <= 0 ? 1 : (lineCount + 4) ~/ 5;

  /// The text as lens lines, broken at the word to [width] pixels so the
  /// glasses never break one themselves.
  /// Characters the glasses would skip are replaced first (see
  /// [GlassesText]), so what is measured is what is drawn.
  List<String> _formatTextLines(String textMessage) =>
      LensLayout.wrap(GlassesText.prepare(textMessage), width);

  /// [lines] in pages of up to five, and fewer when five would carry more
  /// than [maxMessageBytes] — only wide scripts get there.
  static List<List<String>> _paginate(List<String> lines) {
    final pages = <List<String>>[];
    var page = <String>[];
    for (final line in lines) {
      final candidate = [...page, line];
      final full = page.length == LensLayout.linesPerScreen;
      final tooBig = page.isNotEmpty &&
          HashCommands.encode(_page(candidate)).length > maxMessageBytes;
      if (full || tooBig) {
        pages.add(page);
        page = <String>[line];
      } else {
        page = candidate;
      }
    }
    pages.add(page);
    return pages;
  }

  /// [lines] centred on the five lines of the lens.
  static String _page(List<String> lines) {
    if (lines.length >= LensLayout.linesPerScreen) return lines.join('\n');
    final padding = (LensLayout.linesPerScreen - lines.length) ~/ 2;
    return [
      ...List.filled(padding, ''),
      ...lines,
      ...List.filled(LensLayout.linesPerScreen - lines.length - padding, ''),
    ].join('\n');
  }

  /// Every packet of [constructPages], in sending order.
  List<List<int>> constructSendText() =>
      [for (final message in constructPages()) ...message];

  /// The messages that show the whole text, page after page, each one the
  /// packets of a single 0x4E message. A sender waits between messages, not
  /// between the packets of one.
  ///
  /// Every page but the last is sent with [TextStatus.showing], which the
  /// glasses keep up; the last with [TextStatus.complete], which they close
  /// by themselves about eight seconds later, unless [hold] or [still] asks
  /// for it to stay. A page used to be sent once more at the end for that, and a lone
  /// first line ahead of the first page; neither changed what was shown.
  List<List<List<int>>> constructPages() {
    final pages = _paginate(_formatTextLines(text));
    return [
      for (var index = 0; index < pages.length; index++)
        message(
          _page(pages[index]),
          status: index == pages.length - 1
              ? _lastStatus
              : TextStatus.showing,
          page: index + 1,
          pages: pages.length,
        ),
    ];
  }

  /// The last page alone, left up: used while an answer is still being
  /// written, to avoid re-sending every page on each update.
  List<List<int>> constructStreamingText() {
    final pages = _paginate(_formatTextLines(text));
    return message(
      _page(pages.last),
      status: TextStatus.showing,
      page: pages.length,
      pages: pages.length,
    );
  }
}
