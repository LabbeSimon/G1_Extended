# Display: text, layout, screens — as analysed in the glasses firmware 1.6.6

Unlike the other files here, which describe the official app 1.6.5, this one
describes what the glasses' firmware 1.6.6 does with what it receives, as
analysed in that firmware. Protocol facts only; the font is not reproduced
(`lib/utils/lens_font.dart` keeps the width of each glyph and nothing else).
None of it has been checked on a pair of glasses yet unless a line says so.

## 1. Limits every sender must respect

| Limit | Value | What happens past it |
|---|---|---|
| One BLE write | 256 bytes | dropped, no answer |
| Text of one `0x4E` message (all its packets) | 479 bytes of UTF-8 (analysed); verified in emulation: 481 pass, 482 crash; the firmware of 2024-11-14 crashes from 402 | memory overwritten, then the firmware aborts on the next redraw |
| Text of one translation area (`0x0D` / `0x0F`, all packets) | 479 bytes | same, the area has no bound |
| One `0x15` image packet | 201 bytes (opcode excluded: seq + address + data ≤ 200) | abort |
| Image | 1-bit BMP, ≤ 256 KiB, ≤ 640 × 200 | larger dimensions overflow |

This app sends at most 400 bytes per `0x4E` message or translation area
(under the 402 that crash the firmware of 2024-11-14, verified in emulation),
191 bytes of text per packet (200-byte writes), and never cuts a packet inside
a UTF-8 character: the firmware's decoder has no validation, and a cut
sequence becomes another, drawable character (`…C3` reads as `À`, `…E2 82` as
`₀`).

## 2. `0x4E` text

`4E seq total index status p5 p6 scroll hide text…` — nine header bytes, no
length field, text = write length − 9.

- **Reassembly.** Index 0 starts a message and resets the text; every packet
  appends; index `total − 1` ends it. No check of order or count. `seq` is
  kept to let the second temple tell pages apart: this app gives each
  message its own.
- **Status.** Only the high nibble is read:

  | Status | Screen | Closes by itself |
  |---|---|---|
  | `0x30` | AI text, 472-pixel box, scroll bar | never |
  | `0x40` | same | about 8 s after the message (counted on one temple) |
  | `0x50` | same, but shows nothing if it is the first message | never |
  | `0x60` | the firmware's own "network error" screen, the text is not shown | about 8 s |
  | `0x70` | plain text, 576-pixel box, no scroll bar, taps no longer reported | never |
  | below `0x30` | nothing (the screen opens and closes at once) | — |

  The low nibble has no effect: `0x31` is `0x30`, `0x71` is `0x70`.
  This app sends `0x30` for every page but the last, and `0x40` for the last
  one, unless the text must stay (a question waiting for its answer, a
  teleprompter page, a direction): then `0x30`, and the app clears it with
  `0x18` when done.
- **Byte 7** is the scroll bar's position as a percentage (0 top, 100
  bottom); **byte 8** at 1 hides the bar. They are not a page number and a
  page count. Bytes 5 and 6 are not read by anything that draws.
- **Answers.** `4E CB seq total index` for each packet but the last;
  `4E C9 seq total index` for the last, from one temple after its next
  redraw (about 70 ms).
- **Silent mode** closes the text screen as soon as it opens.
- **The message that opens the screen is not drawn.** Verified in emulation
  of the firmware 1.6.6 and of the one of 2024-11-14, with the frames this
  app builds: when both temples receive it (left, then right 0.12 to 0.7 s
  later, or right first), both lenses show the firmware's own "Even AI
  listening… / Release to Finish Recording" page and keep it until the next
  `0x4E` message, which is drawn on both. Waiting for the left temple's
  answer changes nothing. With a second or more between the two writes,
  the left temple has closed its screen by the time the right one opens:
  the text shows on the right lens alone. On the 2024-11-14 firmware a
  first message with `0x40` opens nothing at all (`F5 00`, screen `00`).
  So when the screen may be closed, this app first sends a blank `0x30`
  message of one packet, waits for the right temple's answer, then the
  text; a text that follows another still up goes straight
  (`TextScreenTracker`). Not yet checked on a pair of glasses.

## 3. How text is laid out

The same routine draws the text of `0x4E`, the Even AI screen, the
teleprompter, translation and QuickNote:

- one built-in font, 26 pixels high; a line every **27 pixels**;
- each character advances by its width plus a gap of
  `min(2, n(c) + n(next))`, `n` being how many times the character appears in
  the font's index: 1 for most, 2 for the 32 ASCII punctuation signs, 0 for a
  glyph from the second font in flash memory. Two Latin or Cyrillic letters:
  +2; a letter at the end of a line: +1; two CJK glyphs: 0. Forty "a" take
  479 pixels;
- the line breaks **at the character**, in the middle of a word and without a
  hyphen, as soon as the next character would cross the box;
- `\n` and `\r` **each** start a line (`\r\n` is two lines);
- after the last line of the box, the rest of the text is **dropped without a
  sign**.

| Screen | Box width | Lines |
|---|---|---|
| `0x4E` statuses `0x30`–`0x60`, Even AI (`0x54`), teleprompter (`0x09`) | **472 px** | 5 |
| `0x4E` status `0x70` | **576 px** | 5 |
| Translation (`0x0D` / `0x0F`), transcription (`0x52`) | **488 px** | 5 |
| QuickNote live (`0x1E` sub 8) | 376 px | 5 |
| Dashboard note text (`0x1E` sub 3), dual layout | about 382 px | 4 |
| Dashboard note text (`0x1E` sub 3), full layout | about 302 px | 4 |
| Notification body (`0x4B`) | 576 px, breaks after a space or `, . ? !` | 3 |

A dashboard note is drawn only in the full and dual layouts; the minimal
layout shows the clock alone. Its title takes one line above the four of
text. The two note widths were measured in emulation of the firmware 1.6.6
(`Note.buildAddCommand`, then the head raised): a line one character wider
was broken by the firmware, in the middle of a number.

Ordinary prose fits 49 to 54 characters in 472 pixels; forty "W" or "m",
29; ideographs, 26 (18-pixel glyphs counted at their widest); Hangul, 19.

So this app breaks every line itself, **at the word**, measured in pixels
with the firmware's widths (`LensFont`, `LensLayout`), and never sends a line
the firmware would break again. Five lines to a page, fewer if five would
carry more than 400 bytes.

## 4. Characters

- Built-in font: ASCII, almost all of Latin-1, part of Latin Extended-A, the
  Cyrillic alphabets of Russian, Ukrainian, Belarusian, Bulgarian, Serbian
  and Macedonian, typographic quotes and dashes, `…`, `€`, `™`, arrows, a few
  mathematical signs, `☐`, `✓`, `฿`.
- A character with no glyph is **skipped**: not drawn, no advance, no box.
  Always skipped: control characters (the tab included), U+007F to U+00A1 —
  **the no-break space** and `¡` among them — U+FFE6 and up, and everything
  past U+FFFF (emoji). Not in the built-in font, so drawn only if the flash
  font has them (not established): `œ Œ`, `¹ ² ³`, `µ`, `ª º`, U+202F.
  U+2071 to U+2073 are drawn as a box; `—` is drawn as `–`.
- This app replaces, before measuring: no-break and narrow spaces and tabs by
  a space; `œ` by `oe`; `¹²³` by digits; `µ` by `u`; known emoji by an ASCII
  face, others by nothing; a run of a script no font carries (Arabic, Hebrew,
  Indic, Thai…) by `?`, or the whole text by a sentence saying so when it is
  mostly in one.
- A second, small label font (dates, counters) holds little more than ASCII;
  asked for a character it lacks past U+02A4 (`€`, a narrow no-break space),
  the firmware stops. Which of the app's fields it draws is not established:
  the short navigation fields (times, distances, speed) are kept to what it
  holds.

## 5. Which screen wins

A request for a screen is granted when the glasses are idle. Otherwise only
the notification, the dashboard, the `0x4E` text and the Even AI screens take
over the current one. **A request for the teleprompter, navigation,
translation, QuickNote or transcription made over another screen is dropped
silently**: the command is acknowledged as usual and nothing changes. And a
`0x4E` text **closes** navigation or the teleprompter; whether they come back
after the text is not established.

The phone can ask which screen is shown: `39 05 00 seq 01` → the first five
bytes echoed, then the screen id (0 idle, 1 waiting for the head to drop,
4 notification, 6 dashboard, 9 teleprompter, 0x0A navigation, 0x0B
translation, 0x0C QuickNote, 0x10 text, 0x13 transcription, 0x14 Even AI).

This app asks `0x39` before opening the teleprompter and after opening
navigation, and takes a dropped start as a refusal; a `0x4E` text sent over
navigation closes it on this side too, until the next manoeuvre.

`0x18` answers `18 C9` and closes the current screen; with no screen up it
does nothing. When the glasses are busy it answers `00 C9` instead (byte 0 is
0): match on byte 1.

## 6. Navigation (`0x0A`)

- **Heartbeat** (sub 4): the answer is a copy of the frame's first six bytes,
  byte 5 set to 0 only when navigation is not running. An app whose counter
  starts at 0 reads its very first answer as "screen gone": this app counts
  from 1 to 255 and skips 0.
- **Maps.** After the start, the screen shows a waiting animation until both
  maps have arrived whole: sub 2, the small map, 136 × 136, two 1-bit planes,
  4624 bytes (any other length is read as run-length encoded); sub 3, the
  wide map, 488 × 136, two 1-bit planes, 16592 bytes, one more header byte.
  Packets: `0A len16 seq sub total16 index16 [00 for sub 3] data`, index from
  1, 185 bytes of data. The arrow, the road and the distances are only drawn
  by the map screens. This app sends both maps blank after each start
  (115 packets to each temple), keeping the heartbeat up meanwhile: without
  one for 10 s after the start, 19 s later on, the glasses leave navigation.

## 7. Images (`0x15`, `0x20`, `0x16`)

- `15 seq [00 1C 00 00 on the first packet] data`, seq from 0, no answer on
  success, `15 expected CA` on a wrong seq.
- `20 0D 0E` ends the transfer, `16 c3 c2 c1 c0` carries the CRC, most
  significant byte first.
- The CRC is zlib's CRC-32 over the four address bytes `00 1C 00 00` and the
  image, nothing else (no opcode, no seq). The answer is `16 crc C9` or
  `CA`, but `0x16` draws the image either way.
- The BMP must be 1 bit per pixel; the palette is ignored, index 0 is lit.
  The image is drawn at (0, 0) of the 640 × 200 buffer, where text starts at
  (32 + depth offset, 32).

## 8. Notifications (`0x4B`)

- `msg_id` is read as a JSON integer and saturates at 2^31 − 1. A new
  notification whose id is already held by one of the twenty the glasses
  keep is dropped. This app numbers them below 2^31, never twice in a run.
- Title and app name are cut to 31 bytes, the message to 255, possibly in
  the middle of a character. The JSON must stay under 2048 bytes.

## 9. Not established

Which temple is the master that drives the other; what the flash font holds;
which part of the 640 × 200 buffer the optics show; whether navigation or the
teleprompter come back after a text; which app fields the label font draws.
