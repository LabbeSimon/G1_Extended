# The G1 protocol as the official Even app 1.6.5 speaks it

These files describe the Bluetooth protocol between the Even G1 glasses and
the official Even app, version 1.6.5, as analysed in that app. They exist so
that this app can interoperate with the glasses as the official one does.

Protocol facts only. No code from the official app is reproduced here, and
nothing from it is redistributed: byte layouts, values, sides, timings and the
order of exchanges, with the names of the functions involved so that anyone
can check them against the same version.

**What this is worth.** A `[certain]` fact is something the official app
certainly does. It is not yet something the glasses were seen to accept:
none of this has been compared with a capture, unless a line says so. The
tiers of [PROTOCOL_NOTES.md](../PROTOCOL_NOTES.md) still apply — a byte read
in an app is evidence, a byte that works on a face is proof.

## Safety

A limit of the glasses' firmware 1.6.6 (analysed in that firmware): before
handling a frame received from the phone, the firmware reads it as text, up
to its first zero byte, and looks for its ASCII debug commands in it. The
sequences `#1@` to `#5@` and `#cmd@` are matched **anywhere** in that text,
whatever the frame's command byte, and a frame holding one is run as that
debug command instead of being handled. `#cmd@…` can run any command,
including those that unpair every device (`0x47`) or erase the external
flash (`0x17`). Each frame is read on its own: a sequence split between two
frames is not matched.

So text written by someone else — a notification's title or body, a message
read by the assistant, a note, a calendar entry, a road name — travels inside
ordinary frames and must never carry one of those sequences. Whether a frame
is exposed depends on its header: a zero byte before the text ends what the
firmware reads (the first packet of a `0x4B` notification has one); the later
`0x4B` packets have none.

What this app does about it:

- All text for the glasses is turned into bytes by one function,
  `HashCommands.encode`. A `#` that starts one of the sequences is followed
  by a space: the `#` stays visible, the space is one ASCII byte drawn by the
  built-in font, and the text is processed whole, before it is cut into
  packets, so no packet boundary can rebuild a sequence. Other `#` (hashtags)
  are left alone.
- Every frame is checked once more just before it is written
  (`CommandGuard`, the only write path). A frame in which the firmware would
  still find a sequence — a header byte that happens to be `0x23` followed by
  text, or binary data such as a bitmap — is not sent.
- The same check refuses the commands with lasting effects, whatever builds
  them: `17`, `26 … 01` (user reset and unpair), `26 … 04` (factory sector
  rewrite), `47`, `#c`, `#h1`/`#h2`, `#b`, `#o`, `#s`, `#d`, `#r`, `#j` and the
  sequences above. `47` is sent only by the confirmed "Unpair" of the Device
  information screen. Any other `#` command passes only if it merely reads:
  `#p`, `#t`, `#v`, `#y`, `#g`, `#k`.
- The app never asks for an MTU of 498, the request that switches the
  firmware's work mode ([transport.md](transport.md), section 4).

## Files

| File | Covers |
|---|---|
| [transport.md](transport.md) | GATT service, scan, connection, the two request layers, inbound `0xF5` events, microphone audio (`0xF1`), device info (`0x2C`), keep-alive, font upload, firmware update, `#` commands; from the firmware 1.6.6: which temple each command goes to, connection parameters, changes since 2024-11-14 |
| [settings.md](settings.md) | Brightness, silent mode, head-up angle and type, wear detection, display height, double tap, press-and-hold, language, serial numbers, statistics, reset; head pitch (`#p`, from the glasses firmware) |
| [teleprompter.md](teleprompter.md) | `0x09` start, screens, run dot, stop; `0x24` pause; `0x25` heartbeat; screen layout and progress |
| [even-ai-transcribe-translate.md](even-ai-transcribe-translate.md) | Even AI (`0x54`, `0x55`, `0x56`) and its full flow, transcription (`0x52`, `0x53`), translation (`0x1C`, `0x0F`, `0x0D`), microphone (`0x0E`), feature start and exit (`0x18`, `0x50`, `0x51`) |
| [display.md](display.md) | From the glasses firmware 1.6.6: limits that crash or drop a frame, `0x4E` header and statuses, pixel layout and widths, characters drawn or skipped, which screen wins, navigation maps and heartbeat, image CRC, notification ids |
| [notes-notifications-dashboard-navigation.md](notes-notifications-dashboard-navigation.md) | Recordings and text notes (`0x1E`, `0x21`), notifications (`0x4B`, `0x4C`), allowlist (`0x04`), dashboard (`0x06`, `0x22`), navigation (`0x0A`) |

## Reading the numbers

- Every timeout, delay and retry count in these files is the value the
  official app actually applies.
- "L" and "R" are the left and right temples, each its own BLE connection.
  "L then R" means the right temple only gets the frame once the left one
  answered as expected.
- Most replies echo the command in byte 0 and carry `0xC9` for success,
  `0xCA` for failure, `0xCB` for "continue" in multi-packet lists. The
  teleprompter is the exception: it answers `0x00` for success.

## Every feature re-checked

[audit.md](audit.md) lists each feature this app has, compared with the
official app 1.6.5: what was fixed, what differs but works and is left alone,
what is debug-only, and what is not implemented.

## What this changes for this app

| Topic | Official app 1.6.5 | This app |
|---|---|---|
| Recordings (`0x1E` sub `0x02`) | total at bytes 5–6, packet index at 7–8, done when the count reaches total, first 400 bytes dropped; list requested on connection and after each download | **Fixed** to match: `VoiceNoteDownload`, list requested on connection and after each saved recording |
| Microphone (`0x0E`) | R by default; `micOn` sends once; a close is resent at once, up to 5 or 6 times, until C9 | **Aligned and hardened** with the firmware 1.6.6 analysis (section 5.1 of [even-ai-transcribe-translate.md](even-ai-transcribe-translate.md)): R only, open and close; a refusal gets one second try 1 s later, then the app gives up; an open waits 150 ms after a close; "open" means the first `F1` arrived, not the C9; a close that could not be written is sent on reconnection |
| Teleprompter | Its own `0x09` mode: five lines, a progress bar, one-row scroll animation, a heartbeat every 2 s | **Added** as "Glasses teleprompter" (beta, waits for real glasses); voice mode starts in the AI mode (`0x82`), the only one in which the official app opens the microphone, without the highlight dot; text pages remain as the fallback |
| Translation (`0x1C`, `0x0F`, `0x0D`) | Start request `0x50` to the right temple, `1C 00`, both areas cleared with a lone `\r`, full redraws of up to 193 bytes per packet with lines joined by `\r`; `1C 01` then `18` to close | **Aligned** with it, with 25 languages; it used to send a stray position byte and never closed the glasses' translation screen |
| Assistant | Even AI, through Even's servers | **Added** Claude with the user's own API key, off until a key is pasted; or the user's own Home Assistant and its agents |
| End of an answer | `exitAI`: `54 06 00 seq 01 00` (status 0) to L, then R if L took it, up to 3 tries 100 ms apart; `18` only when a session hangs | **Aligned**: the AI screen the long press opened is closed the same way once the answer has been read, with `18` if the glasses refuse it |
| `0x4B` notification | Left temple only, byte 1 is `0x00`, each packet acknowledged, six attempts | Both temples, byte 1 is `0x01`. Confirmed working on glasses (see PROTOCOL_NOTES.md), left unchanged |
| `0x4C` dismiss | Five bytes: `4C` + message id (u32 big-endian), left temple | Five bytes with the last notification's id, to both temples, debug button only. A bare `4C` would reuse an id left over in the glasses' buffer (firmware 1.6.6, analysed) |
| `0x06` sub `0x01` time and weather | 22 bytes: a date-format byte at the end | 21 bytes, the older layout. Works; not changed |
| `0x37` uptime | Reads the u32 at bytes 2–5 | Not used |
| Characters per line | No fixed count: wrapped by pixel width (450 px, font size 20) | Text command keeps its setting; the glasses teleprompter wraps at 90 % of it |
| `0x25` | The teleprompter's heartbeat only; the general keep-alive is `0x2C`/`0x2B` polling while the link is idle | `0x25` every 5 s to both temples as a keep-alive. Works; not changed |
| `0x4E` text | Not built anywhere in 1.6.5 (`0x54` sub `0x03` replaced it) | Still used for all text. Works; format and layout as analysed in firmware 1.6.6 in [display.md](display.md) |
| `0x15` bitmap | Used for font upload only; no full-screen bitmap | Used for bitmaps, inherited. Works |
| Firmware update | Nordic SMP (McuMgr) on its own GATT service, not the UART channel; each temple through its own link | Not implemented |
| `4D` init | `4D FB` only when the temple has not announced itself 1.5 s after the MTU request | `4D FB` after every connection: per the firmware 1.6.6 (analysed), a temple sends nothing until it gets `4D` or an MTU request above 99 |
| Zero-angle calibration (`0x10`) | `10 07 00 seq 02 A B`, byte 3 a sequence number | Open (`01 00`), single tap (`F5 01`), record (`01 01`, the only frame that sets the base), close (`00 00`), each reply matched on its sequence |
| `0x2C` versions | Bytes 7–9 when R answered, 10–12 when L did | Both read from one reply as master (7–9) and slave (10–12): per the firmware 1.6.6 (analysed) every reply carries both, and the master is the right temple |
| Navigation (`0x0A`) | Its own route (Mapbox): open, route info with one of 35 built-in arrows, overview and detail images, heartbeat every second to the right temple, exit | **Added**: the glasses' navigation screen fed from the navigation app's notification — arrow read from the wording, distance, road, speed; no map images; plain text if the glasses refuse the screen |
