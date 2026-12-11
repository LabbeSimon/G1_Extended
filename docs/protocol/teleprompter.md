# Teleprompter (official Even app 1.6.5)

Analysed in the official app (its `Proto`, `Telepromt` and `LayoutConfigs`
classes). Every fact below is **[certain]** unless marked. The last section
covers the glasses side, analysed in the firmware 1.6.6.

## Shared sequence counter

One app-wide counter `P` (a static in Proto) feeds byte 3 of every teleprompter
frame: 0x09 (all subs), 0x24 and 0x25. The value written is `P % 255`; `P` is
incremented after each frame is built, and the same frame (same `P`) goes to
both temples. `P` is reset to 0 once the last start packet has been accepted
by the right temple, so the frames that follow a successful start count again
from 0. Responses are matched by BleManager on side + first byte (0x09, 0x24,
0x25), not on `P`.

## 0x09 sub 0x01 - start (first screen) - `startTeleprompt`

```
09 LL LL P 01 T0 T1 N0 N1 CD MM PR  <UTF-8 text>  [00 x8 on the last packet]
```

| byte | value |
|---|---|
| 1-2 | total frame length, LE16 = 12 + text bytes (+8 when N == T) |
| 3 | P % 255 |
| 4 | 0x01 |
| 5-6 | T = number of packets of this screen, LE16 |
| 7-8 | N = index of this packet, 1-based, LE16 |
| 9 | `countdownSeconds + 1` (setting, default 0, so 0x01 without countdown) |
| 10 | `0x80 | mode`, mode = 0 AUTO (timed scroll), 1 MANUAL, 2 AI (voice follow); any other value is sent as 0 |
| 11 | progress 0..100 at start (same formula as below) |

- Last packet (N == T) gets 8 zero bytes appended; they are counted in the length.
- Sent to L (timeout 3000 ms) and, only if L acknowledged, to R (3000 ms).
- Ack: first byte 0x09, byte 4 == 0x01, byte 9 == 0x00. Any other byte 9 is a failure.
- On success of the last packet (R accepted it): the app empties its update
  queue, sets its "teleprompter started" flag and resets `P` to 0.
- The app retries the whole start up to 3 times; mode 2 (AI) also clears the pending update queue first.

## 0x09 sub 0x03 / 0x07 - screen update - `sendTeleprompterScreen`, `enqueueAction`, `doSendTelepromptScreen`

```
09 LL LL P SS T0 T1 N0 N1 PR 00 00  <UTF-8 text>  [00 x8 on the last packet]
```

- SS = 0x07 when the update is a one-row animated scroll (`updateOneRow`) AND
  the firmware supports it (device firmware version > 1.2.10), else 0x03.
- Byte 9 = progress 0..100; bytes 10-11 = 0 in manual/auto mode.
- L (timeout 500 ms) then R (1000 ms). Ack: byte 4 in {0x03, 0x07}, byte 9 == 0x00.
- Updates go through a single-flight queue; when a new first packet (N < T)
  is enqueued, a pending stale update is dropped.

## 0x09 sub 0x03 / 0x07 - AI (voice-follow) screen - `sendAITeleprompterScreen`

Same as the update, except bytes 10-11 = `position`, LE16: the character offset
of the matched spoken word in the screen text (indent spaces included).
L timeout 300 ms, R 1000 ms.

## Screen content

- The script is pre-wrapped into a list of display lines by the phone.
- A screen is the 5 lines starting at the current top line. Each line is sent
  followed by `\n`.
- Fewer than 4 lines left: one packet (T = 1, N = 1) with all of them.
  Otherwise two packets: N = 1 carries lines 0-2, N = 2 carries lines 3-4.
- Before sending, every non-empty line is prefixed with an indent of spaces
  computed from the "vision width" setting (0 at the default 472 px width).
- Progress: AUTO/MANUAL: `lines <= 5 ? 100 : 100 * top / (lines - 5)`;
  AI: `lines <= 2 ? 100 : 100 * top / (lines - 2)` (integer division).

## 0x09 sub 0x02 - run dot (AI mode) - `sendTeleprompterRunDot`

`09 10 00 P 02 X Ylo Yhi` + 8 zero bytes (16 bytes). X = progress byte,
Y = LE16 position. Only sent once a start has succeeded (the flag set at the
end of the start sequence); before that the app skips it.

## 0x09 sub 0x05 - stop - `stopTelepromt`

`09 06 00 P 05 01`, L then R (1000 ms each).

## 0x24 - pause / resume - `pauseTelepromt`

`24 12 00 P 06 F` + 8 zero bytes + `S` as LE32 (18 bytes). F = pause flag
(1 paused, 0 running), S = seconds elapsed. L (500 ms) then R (1000 ms).

## 0x25 sub 0x04 - heartbeat - `sendTelepromtHeartBeat`

`25 06 00 P 04 P` (P twice), right temple only, timeout 2000 ms.
Sent every 2 s while the teleprompter runs (1 s timer, every other tick).
After 10 consecutive failed heartbeats the app gives up: it stops its timers
and leaves the teleprompter screen.

## Settings object (LayoutConfigs, JSON keys)

isAzure, language, isUndisturbedMode, telepromtMode (AI 0 / MANUAL 1 / AUTO 2
in the app enum - NOT the wire value), speed (double), isBluetoothControl,
countdownSeconds (int), visionWidth (int, presets 192..472 step 28, default
472), isLoop. Status enum: AUTO_WORKING 0, MANUAL_WORKING 1, AI_WORKING 2,
NOT_WORKING 3.

## On the glasses (analysed in the firmware 1.6.6)

What follows comes from the glasses firmware 1.6.6, not from the app. The
right temple is the one that runs the screens; the left one follows it.

### Who answers, and when

- The left temple answers `09 01` / `03` / `07` / `02` and `24` at once,
  before anything is drawn. The right temple keeps its answer and sends it
  when the teleprompter screen is redrawn: **the answer that counts is the
  right one's**. It holds one answer at a time; a newer one replaces it.
- Packets 1..T-1 of a multi-packet screen are answered at once by both
  temples; only the last one waits for the screen.
- Byte 9 of the answer: 00 = taken, 01 = packets out of order. A frame whose
  bytes 1-2 do not hold its length, or an unknown sub-command (0, 4, 6, 8
  and up), gets no answer at all.
- `09 05` is acted on by the right temple only (both echo it at once). Sent
  to the left alone it does nothing.
- `24` that changes nothing on the screen gets no answer from the right
  temple (nothing is redrawn).
- `25` is answered by both temples, at once, **whatever the lens shows**,
  teleprompter or not. It only feeds the stop counter below; it proves
  nothing about the screen.
- The 8 bytes closing the last packet are a 64-bit timestamp, only logged;
  zeros are fine.

### When `09 01` opens the screen

- Only on a lens at rest (`39` answers 0 or 1), or over the dashboard once
  `56 06 00 seq 08 00` has been sent (the official app's
  exitDashboardWhileBeAwake).
- Over anything else (notification, text `4E`, Even AI, navigation,
  translation…) the request is **dropped in silence**: the left temple still
  answers 00, the right one never answers, and the start state stays behind
  on both temples. `18` does not clear it once the lens is at rest; `09 05`
  to the right temple does.
- `09 01` while the teleprompter already runs is taken as a new screen
  (mode and countdown ignored).

### Timers

| What | Duration |
|---|---|
| Countdown | byte 9 seconds less 350 ms; byte 9 = 1 goes straight to the text |
| Stop counter, armed at the opening | about 10 s after the countdown with no `25` and no screen |
| Stop counter, re-armed by every `25` and every screen | about 19-20 s |
| Then | "Teleprompt stopped due to app disconnection" for 8 s, then the screen closes |

The counter runs on the right temple only, while the teleprompter runs,
**paused or not**. The 2 s heartbeat leaves a wide margin. Nothing is sent
to the phone when it runs out.

### What closes it, and what takes its place

| Event | Effect | Sent to the phone |
|---|---|---|
| `09 05` to the right temple | closed | - |
| `18` (to the temple that gets it) | closed | - |
| Double tap | closed | `F5 00` |
| Taken off more than 60 s, silent mode (within 1 s) | closed | `F5 00` |
| Stop counter runs out | message, closed 8 s later | nothing |
| Notification (when `4F` enabled them), text `4E`, Even AI (`54 01 01/03`) | take the lens; the teleprompter disappears, the right temple stops answering screens, `25` is still answered; no way back to it was found | nothing |
| Head up | no dashboard while the teleprompter runs (`F5 02` is still sent) | `F5 02` |
| Single tap | nothing on the glasses | `F5 01` |
| Long press | ignored | - |

Other function screens (navigation, translation, QuickNote…) are refused
while it runs.

### Is it still there?

Only two answers tell: the right temple answering a screen (it does so only
while the teleprompter runs), and `39` sent to the right temple answering 9
(see [settings.md](settings.md)). `25` does not.

### What this app does

- Asks the right temple what the lens shows (`39`) before `09 01`; leaves
  the dashboard with `56 … 08 00`; stops a teleprompter left by an earlier
  run with `09 05`; otherwise says which screen holds the lens and offers to
  close it with `18` on both temples.
- A start the left temple took and the right one never answered is checked
  with `39`: still not the teleprompter, it is undone with `09 05` to the
  right temple.
- Sends `25` to the right temple every 2 s, then `39`; the session ends when
  the lens shows something else, and after 10 beats in a row without an
  answer.
