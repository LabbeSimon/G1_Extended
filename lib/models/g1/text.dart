import 'package:g1_extended/models/g1/commands.dart';
import 'package:g1_extended/models/g1/even_ai.dart';
import 'package:flutter/foundation.dart';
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

  /// Plain text: a 576-pixel box with no scroll bar, never closed by the
  /// glasses either. Taps are no longer reported: nothing that waits for a
  /// tap may use it.
  static const int plain = 0x70;
}

class TextMessage {
  final String text;

  /// How wide a line is allowed to be, in characters.
  ///
  /// Defaults to [charsPerLine]. Overridable because the number is disputed
  /// and the only arbiter is a pair of glasses: see the note on
  /// [charsPerLine], and the three buttons in Settings → Debug.
  final int charactersPerLine;

  /// Leaves the text up when the last page is sent, instead of letting the
  /// glasses close it eight seconds later. Whoever holds it clears it.
  final bool hold;

  TextMessage(
    this.text, {
    this.charactersPerLine = charsPerLine,
    this.hold = false,
  });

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
  /// crash.
  ///
  /// Analysed in firmware 1.6.6: every packet of a message is appended to a
  /// 480-byte buffer with no bound on the total, so byte 480 overwrites the
  /// stored length and the heap after it, and the next redraw aborts. The
  /// limit holds for the whole message, however many packets carry it.
  static const int firmwareMaxBytes = 479;

  /// What this app sends at most: [firmwareMaxBytes] with a margin, so no
  /// rounding anywhere can bring a message to the edge.
  static const int maxMessageBytes = 448;

  /// [text] as UTF-8, `#` commands neutralized (see [HashCommands]), cut
  /// to [limit] bytes between two characters.
  @visibleForTesting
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
  @visibleForTesting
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

  /// How many characters the lens fits on one line.
  ///
  /// Disputed, and worth reading before trusting: the teleprompter's own
  /// paginator says "measured on the hardware: about 25 characters across,
  /// 7 lines visible" (`lib/services/teleprompter_tracker.dart`), and its
  /// pages go out through this very command. Forty comes from two other
  /// implementations measuring the 488 pixel column at font size 21. Both
  /// cannot be right for the same command, so Settings → Debug sends the
  /// same paragraph at twenty, twenty-five and forty, and whichever fills
  /// the lens without spilling wins.
  ///
  /// Twenty, inherited from the fork this app comes from, is half the panel:
  /// the firmware composes its text in a 488 pixel column at font size 21,
  /// which is about forty characters. Two independent implementations
  /// measure the same forty (openg1-sdk's panel calibration and g1bridge,
  /// the latter tested on hardware), and the lens mirror in Settings →
  /// Debug shows the difference without wearing anything: at twenty, lines
  /// break mid-sentence and a message needs twice the pages it should.
  static const int charsPerLine = 40;

  /// One page, with the screen-status byte named rather than assumed.
  ///
  /// The Debug screen sends the same sentence with each of
  /// [debugStatuses], to see on a face how long each one stays.
  List<List<int>> constructPageWithStatus({required int screenStatus}) {
    final lines = _formatTextLines(text);
    return message(
      _page(lines.take(LensLayout.linesPerScreen).toList()),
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

  /// The text as lens lines. See [LensLayout.wrap] for why a line break in
  /// the text is honoured rather than counted as part of a word.
  List<String> _formatTextLines(String textMessage) =>
      LensLayout.wrap(textMessage, charactersPerLine);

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

  /// Lines of page [index], from 0.
  static List<String> _linesOf(List<String> lines, int index) {
    final start = index * LensLayout.linesPerScreen;
    if (start >= lines.length) return const [];
    final end = start + LensLayout.linesPerScreen;
    return lines.sublist(start, end > lines.length ? lines.length : end);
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
  /// by themselves about eight seconds later, unless [hold] asks for it to
  /// stay. A page used to be sent once more at the end for that, and a lone
  /// first line ahead of the first page; neither changed what was shown.
  List<List<List<int>>> constructPages() {
    final lines = _formatTextLines(text);
    final pages = pagesFor(lines.length);
    return [
      for (var index = 0; index < pages; index++)
        message(
          _page(_linesOf(lines, index)),
          status: index == pages - 1 && !hold
              ? TextStatus.complete
              : TextStatus.showing,
          page: index + 1,
          pages: pages,
        ),
    ];
  }

  /// The last page alone, left up: used while an answer is still being
  /// written, to avoid re-sending every page on each update.
  List<List<int>> constructStreamingText() {
    final lines = _formatTextLines(text);
    final pages = pagesFor(lines.length);
    return message(
      _page(_linesOf(lines, pages - 1)),
      status: TextStatus.showing,
      page: pages,
      pages: pages,
    );
  }
}
