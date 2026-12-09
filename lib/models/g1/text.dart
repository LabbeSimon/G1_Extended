import 'package:g1_extended/models/g1/commands.dart';
import 'package:g1_extended/models/g1/even_ai.dart';
import 'package:flutter/foundation.dart';
import 'package:g1_extended/utils/lens_layout.dart';
import 'package:g1_extended/models/g1/hash_commands.dart';

// Define AIStatus and ScreenAction constants
class AIStatus {
  static const int DISPLAYING = 0x20;
  static const int DISPLAY_COMPLETE = 0x40;
}

class ScreenAction {
  static const int NEW_CONTENT = 0x10;
}

class TextMessage {
  final String text;

  /// How wide a line is allowed to be, in characters.
  ///
  /// Defaults to [charsPerLine]. Overridable because the number is disputed
  /// and the only arbiter is a pair of glasses: see the note on
  /// [charsPerLine], and the three buttons in Settings → Debug.
  final int charactersPerLine;

  TextMessage(
    this.text, {
    this.charactersPerLine = charsPerLine,
  });

  /// The status byte this app has always sent: 0x30, then 0x40 on the
  /// last packet.
  ///
  /// Analysed in the firmware 1.6.6, statuses 0x30 to 0x60 leave the page in
  /// a state where a single tap is reported to the phone (F5 01) and does
  /// nothing else on the glasses. Everything that answers a tap on the
  /// app's pages — a question, the music card — relies on that.
  static const int statusToday =
      AIStatus.DISPLAYING | ScreenAction.NEW_CONTENT;

  /// The same mode, with the action where the community spec puts it.
  ///
  /// openg1-sdk and g1bridge both read the high nibble as the mode and the
  /// low one as the action, which makes "Even AI, new content" 0x31 rather
  /// than 0x30. Neither of them has been run against these glasses by
  /// anyone here, and the current byte does display, so this is a candidate
  /// to try on hardware rather than a fix to apply blind.
  static const int statusAiNewContent = 0x31;

  /// Plain text rather than an Even AI answer: 0x70 with the action bit.
  ///
  /// The one the SDK's own conformance vector uses for `send_text`.
  /// Analysed in the firmware 1.6.6, a page sent with it no longer reports
  /// taps: nothing that waits for a tap may use it.
  static const int statusTextShow = 0x71;

  /// The nine bytes before the text in every `4E` frame.
  static const int headerLength = 9;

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

  /// One message: the packets that carry [textMessage], in order. A page
  /// of Latin text takes one; Chinese or Japanese, three bytes a
  /// character, takes several.
  List<List<int>> _sendTextPackets({
    required String textMessage,
    int pageNumber = 1,
    int maxPages = 1,
    int screenStatus = ScreenAction.NEW_CONTENT | AIStatus.DISPLAYING,
    int seq = 0,
  }) {
    final textBytes = utf8Capped(textMessage);
    if (textBytes.length > firmwareMaxBytes) {
      // Unreachable by construction; a crash of the glasses is worse than
      // one of the app.
      throw StateError('0x4E message of ${textBytes.length} bytes');
    }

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
          screenStatus: screenStatus,
          newCharPos0: 0,
          newCharPos1: 0,
          pageNumber: pageNumber,
          maxPages: maxPages,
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
  /// The Debug screen sends the same sentence three times with the three
  /// candidate bytes. Whichever behaves best on a face settles a question
  /// no amount of reading settles.
  List<List<int>> constructPageWithStatus({required int screenStatus}) {
    final lines = _formatTextLines(text);
    final page = lines.take(5).join('\n');
    return _sendTextPackets(
      textMessage: page,
      pageNumber: 1,
      maxPages: 1,
      screenStatus: screenStatus,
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

  /// Every packet of [constructPages], in sending order.
  List<List<int>> constructSendText() =>
      [for (final message in constructPages()) ...message];

  /// The messages that show the whole text, page after page, each one the
  /// packets of a single 0x4E message. A sender waits between messages, not
  /// between the packets of one.
  List<List<List<int>>> constructPages() {
    List<String> lines = _formatTextLines(text);
    int totalPages = pagesFor(lines.length);

    List<List<List<int>>> packets = [];

    if (totalPages > 1) {
      debugPrint("Composeing $totalPages pages");
      int screenStatus = AIStatus.DISPLAYING | ScreenAction.NEW_CONTENT;

      packets.add(_sendTextPackets(
        textMessage: lines[0],
        pageNumber: 1,
        maxPages: totalPages,
        screenStatus: screenStatus,
      ));
    }

    String lastPageText = '';

    for (int pn = 1, page = 0; page < lines.length; pn++, page += 5) {
      List<String> pageLines = lines.sublist(
        page,
        (page + 5) > lines.length ? lines.length : (page + 5),
      );

      // Add vertical centering for pages with fewer than 5 lines
      if (pageLines.length < 5) {
        int padding = ((5 - pageLines.length) / 2).floor();
        pageLines = List.filled(padding, '') +
            pageLines +
            List.filled(5 - pageLines.length - padding, '');
      }

      String text = pageLines.join('\n');
      lastPageText = text;
      int screenStatus = AIStatus.DISPLAYING | ScreenAction.NEW_CONTENT;

      packets.add(_sendTextPackets(
        textMessage: text,
        pageNumber: pn,
        maxPages: totalPages,
        screenStatus: screenStatus,
      ));
    }

    // After all pages, send the last page again with DISPLAY_COMPLETE status
    int screenStatus = AIStatus.DISPLAY_COMPLETE;

    packets.add(_sendTextPackets(
      textMessage: lastPageText,
      pageNumber: totalPages,
      maxPages: totalPages,
      screenStatus: screenStatus,
    ));

    return packets;
  }

  /// Whether [packet] ends a page: a page too long for one frame goes out
  /// in pieces, and only the last one completes it.
  static bool endsPage(List<int> packet) =>
      packet.length < headerLength || packet[3] >= packet[2] - 1;

  /// The last page of text with DISPLAYING status, usually one frame.
  /// Used during streaming to avoid re-sending all pages on every update.
  List<List<int>> constructStreamingText() {
    List<String> lines = _formatTextLines(text);
    int totalPages = pagesFor(lines.length);

    // Get the last page's lines
    int lastPageStart = (totalPages - 1) * 5;
    List<String> pageLines = lines.sublist(
      lastPageStart,
      lastPageStart + 5 > lines.length ? lines.length : lastPageStart + 5,
    );

    // Vertical centering
    if (pageLines.length < 5) {
      int padding = ((5 - pageLines.length) / 2).floor();
      pageLines = List.filled(padding, '') +
          pageLines +
          List.filled(5 - pageLines.length - padding, '');
    }

    String pageText = pageLines.join('\n');
    int screenStatus = AIStatus.DISPLAYING | ScreenAction.NEW_CONTENT;

    return _sendTextPackets(
      textMessage: pageText,
      pageNumber: totalPages,
      maxPages: totalPages,
      screenStatus: screenStatus,
    );
  }
}
