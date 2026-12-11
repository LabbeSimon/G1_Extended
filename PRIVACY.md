# Privacy Policy

**G1 Extended** — last updated 11 December 2026.

## The short version

This app has no account and no analytics. It does not collect, store or
transmit personal data on its own. Nothing you say, read or display on your
glasses leaves your phone, except to services you set up yourself: your
assistant, and your own Home Assistant, which can also transcribe what you
say if you choose it (see [Audio](#audio)). The one thing that reaches a
server run by the maintainer is a feedback message you write and send
yourself (see [Feedback](#feedback)).

## What the app can access, and why

The app asks for these permissions. Each one is used only for the feature
named, on your device, and none of it is uploaded anywhere.

| Access | Used for | Leaves the device |
|---|---|---|
| Bluetooth | Pairing and talking to the glasses | No |
| Location | Android requires it to scan for Bluetooth devices, the weather widget needs a rough position, and the optional speed readout reads GPS | Only a coordinate rounded to ~1 km, for the weather. Never for speed |
| Microphone | Dictation, live captions and the optional wake word | Only to your own Home Assistant, if you choose it for speech recognition. Never the wake word's listening |
| Notification access | Mirroring your phone notifications onto the glasses, and replying to a message by voice | Only when you ask for a reply: the messages that can be answered, to the assistant you chose (see below) |
| Calendar | Showing the day's agenda on the glasses | No |

## Every network request, and what triggers it

The app contacts nothing on its own schedule except the update check below,
which has a switch, and the retry of a feedback message you already pressed
Send on. Everything else happens only when you press the thing that needs
it. None of these hosts is operated by us, except `simonlabbe.fr` for
feedback.

**`api.open-meteo.com`** — the weather forecast, only if you enable the
weather widget. The request contains your latitude and longitude **rounded to
two decimal places**, roughly a 1 km square — precise enough for a forecast,
too coarse to identify a building. No device identifier, no account, no
timestamped history. Open-Meteo's policy: <https://open-meteo.com/en/terms>.

**`alphacephei.com`** — a one-off download of the offline speech recognition
model, when dictation or the assistant first needs it through the glasses
microphone (the default), or for the wake word. A
plain file download; no audio and nothing about you is sent, then or ever.
After it, speech recognition runs entirely on your phone.

**Google's servers** — the language models for live translation, only if you
turn on translation in Live captions and press the download button
(roughly 30 MB per language, fetched by Google's ML Kit library). Translation
itself then runs on the phone and the text never leaves it. Google sees the
connecting IP, as with any download; what its library sends along is governed
by Google's ML Kit terms, which this project does not control. This applies to
the beta channel only.

**`api.github.com`** — the update check, at most once every 12 hours, only
while "Check for updates" is on in Settings > About. An unauthenticated GET
for the latest release number; GitHub sees the connecting IP, as with any web
request. Nothing downloads by itself. Tapping the update banner downloads
the APK from the release **and opens Android's own install sheet — the
system confirms every install itself**; a long-press opens the release page
instead. Switch off, and the request is never made.

**`raw.githubusercontent.com`** — the extension catalogue, fetched only when
you press "Fetch the catalogue" on the Extensions screen. Never polled in
the background.

**`api.anthropic.com`** — Claude, the assistant, only if you turn the
assistant on, leave it on Claude, and paste an Anthropic API key. Off and
blank by default; nothing is contacted until you add a key. There is no
account or sign-in — only the key you obtained from Anthropic and pasted,
kept in the Android keystore. When you ask the assistant something, the
question and the prompt (your text, the size of the lens and your dictation
language) are sent to Anthropic with your key, along with the exchanges of
the last five minutes so a follow-up question makes sense (at most four, and
none older than five minutes), and the answer comes back to the lens. When Claude needs a confirmation it asks you a yes/no
question on the lens; only "yes", "no" or "no answer" is sent back, never how
you answered. The audio never travels: speech is turned into
text on the phone first. **Messages are sent only when you ask for a
reply** — a request that starts "réponds…", "dis-lui…" or "reply…", or a
long press on the left temple (or the wake word) within 20 seconds of a
message arriving, which is taken as a reply to that message: then, and
only then, the
request goes with the messages that can be answered (at most five, none
older than an hour, none from an app you excluded from the glasses; just
the one with the long press): for each, the conversation's name, the
sender in a group, the app's name, how long ago it arrived and the text
of the latest message, cut at 160 characters. No phone number, no
contact, no notification identifier. A reply request is not kept in the
follow-up thread, so these messages never travel with a later question.
Claude drafts the reply and picks the conversation; the app shows the
recipient and the exact text on the lens and sends it, through the
messaging app's own reply action on the phone, only on your "yes".
Anthropic sees the request under your own key and
handles it under their terms, which this project does not control:
<https://www.anthropic.com/legal/privacy>. Choose "On device" as the
assistant to keep everything on the phone, or Home Assistant to keep it on a
machine you own.

**No host at all: the on-device assistant** — if you choose "On device" as
the assistant, Gemini Nano answers on the phone itself, inside Android's
AICore system service, through Google's ML Kit GenAI library. **Your
question, the prompt and the answer never leave the phone**: there is no
key, no account, and it works offline. The model is downloaded once by
Android (AICore), from Google, when you press "Download model"; Google sees
that download as any other, and what ML Kit's library sends along is
governed by Google's ML Kit terms, which this project does not control, as
for translation above. One exception, off by default: with "Use Claude when
AICore can't answer" turned on and a Claude key pasted, a question AICore
cannot answer — the app in the background, the model missing, AICore busy —
goes to `api.anthropic.com` as described above. A reply to a message
drafted by the on-device model stays on the phone too; if AICore cannot
draft it, the app reads your words itself rather than asking Claude.

**The Home Assistant address you type** — only if you switch on Home
Assistant in Settings and enter your own instance's address and access
token. Off by default and blank by default; nothing is contacted until you
fill both in. It is your server, on your network, chosen by you. What
reaches it: a sentence you spoke, when it begins with something addressed to
the house; if you switched on "Home Assistant on the dashboard", a read of
the entities you picked for that note (at most eight), at the interval you
chose and only while the glasses are connected, or, with live updates on, one
WebSocket connection subscribed to those entities alone; and, if you
chose Home Assistant as the assistant, every question you ask the assistant,
followed, when it asks you to confirm something, by your "oui" or "non" (or
"yes" or "no") in the same conversation. A request to reply to a message
does not go to Home Assistant: the app reads it on the phone ("réponds à
Marc que j'arrive" sends "J'arrive"), and no message reaches your server.
And, only if you choose "Home
Assistant (Whisper)" under Settings > Voice > Speech recognition, **the
audio** of what you say through the glasses (questions, dictated notes, and
each finished sentence of live captions), sent to the speech-to-text engine
of that Home Assistant (`/api/stt/…`) to be turned into text there; see
[Audio](#audio). Plain `http`
works on a local network; `https` additionally keeps your access token off
the wire, which is worth doing.

**Addresses inside cards you install or write** — a custom card, yours or an
extension's, may read a value from an https URL. The exact URLs are visible
on each card in "My cards" before and after installing, and each card can be
disabled. These are fetched at the card's stated interval while the card is
enabled — with the Home Assistant note above, this is the only category that
polls, it polls the address you approved, and extensions may not poll more
often than every five minutes.

**`simonlabbe.fr`** — feedback, only when you press Send on the Feedback
screen (Settings > About > Feedback), and the retries of a message that
could not go out. Detailed in [Feedback](#feedback) below.

## Feedback

The Feedback screen lets you send a feature request, an opinion or a bug
report to the maintainer. Nothing is sent until you press Send, and the
screen shows the exact body under "Exactly what is sent".

**What is sent.** The type you picked, your message (2,000 characters at
most), the rating if you gave one, the e-mail address if you typed one
(only so you can be answered), the time it was written, and a random
identifier so a retried message is not stored twice. Technical details are
off by default; if you tick the box, three lines are added and shown to you
first: the app version, the Android version, and the glasses firmware
version if the app has read it. Never the phone model, never a serial
number, never a Bluetooth address.

**The puzzle.** Before each send, the phone fetches a challenge from the
server and spends about a second finding a number that solves it, so that a
robot cannot flood the inbox for free. The challenge is random bytes signed
by the server; the answer is a counter. Neither contains or is derived from
anything about you or your phone, and neither is stored with the message.

**Where it goes.** An HTTPS request to `simonlabbe.fr/g1/feedback`, a server
run by the maintainer. The message is written to a file outside the web
root and e-mailed to the maintainer's inbox (`contact@simonlabbe.fr`). Your
address, if given, is only the reply address of that e-mail.

**How long it is kept.** Messages are stored in one file per month, and a
month's file is deleted once it is more than 12 months old. The e-mail stays
in the maintainer's inbox like any mail. To have a message deleted sooner,
ask (see [Contact](#contact)) and give the date you sent it.

**Your IP address.** Like any web server, this one sees it. It is not
stored with the message. To limit abuse (a few messages per hour), a salted
hash of it is kept for one hour, then deleted; the server's access log keeps
the usual request line, without the body, as for any page of the site.

**When it cannot go out.** The message is saved on the phone first and only
deleted once the server confirms it. Offline or refused for now, it waits
and is retried when you open the app, at most once an hour; you can also
retry or delete it on the Feedback screen. If the server refuses a message
outright, it stays on the phone, marked, for you to copy or delete. Nothing
is dropped silently. Leaving the form keeps a draft on the phone only.

**The invitation.** After a few days of use, the home screen asks once
whether you have a minute for feedback. It is shown once, and never again,
whatever you answer.

## Speed

The optional speed readout turns GPS into a number of km/h on your phone and
draws that number on the lens. No position, no track, no history: nothing is
stored and nothing is sent. It is off by default, and while it is on the app
holds a foreground service so Android keeps delivering fixes with the screen
locked — otherwise the readout would freeze the moment you pocket the phone.

## Audio

Speech is recognised on your device by default, and **the audio is kept on
your phone** — this changed, and it changed deliberately.

**Home Assistant speech recognition, off by default.** In Settings > Voice >
Speech recognition you can choose "Home Assistant (Whisper)". Then the audio
of what the glasses hear for a question, a dictated note or a sentence of
live captions is sent to **your own Home Assistant**, at the address and
with the token you entered, and to the speech-to-text engine you have set up
there (Whisper running on your own machine, for instance); the text comes
back to the phone. It goes nowhere else from the app. What that engine does
with it is up to how you set up your Home Assistant: an engine that is
itself a cloud service would send it on. If your Home Assistant cannot be
reached or does not answer within a few seconds, the offline model on the
phone transcribes instead, and the log says so. Yes / no answers and the
wake word are always recognised on the phone.

**The wake word, off by default.** When it is on, the phone microphone
listens for one word, recognised by the offline model on the phone; nothing
it hears is recorded, kept or sent. Android shows a notification, with a
Stop button, for as long as it may listen, and listening stops when the
glasses disconnect. After the word, the question itself is heard by the
glasses' microphone, exactly like a question asked by holding the temple.

It used to be discarded the moment a transcript existed. That sounded
protective and was in fact destructive: every failure downstream — no speech
model installed, a word the recogniser did not know, an exception — silently
destroyed something you had said out loud and could not say again. Worse, a
note recorded by the glasses was deleted from their flash *before* any of
that ran, so nothing was left to retry from.

So the order is now the other way round. The audio is written to your phone
first, and only then is it transcribed. That is the glasses microphone, the
default. Choose the phone microphone in the Voice settings instead and
Android's own recogniser listens live: nothing is recorded, and that
recogniser is Android's, which may use the network. Concretely:

- Recordings live in the app's own private storage, in
  `voice_recordings/`, readable by no other app.
- **Recordings are never uploaded.** No recording file leaves the phone
  unless you send it yourself with the export button, which hands the file
  to Android's share sheet and lets you choose where it goes. We operate no
  server and there is nowhere for it to go on its own. (With Home Assistant
  chosen for speech recognition, the audio is sent to your Home Assistant
  for transcription, as described above; the file stays on the phone.)
- They are listed on the Recordings screen, where you can play, export or
  delete any of them, individually.
- The folder is capped at 512 MB; past that, the oldest are dropped, and the
  log says which.

Transcripts are kept separately in the dictation history, capped at the 200
most recent entries, and you can clear them at any time from that screen.
Deleting a transcript does not delete its recording, and deleting a
recording does not delete its transcript — they are two records of the same
moment and you may want to keep either one.

## Diagnostics

There is no telemetry. Nothing is collected in the background and nothing is
sent anywhere on its own.

Instead there is a diagnostic report you can generate yourself. It lives
behind developer options, which are hidden until you tap the version in
Settings > About ten times, so nobody meets it by accident.

By default the report leaves out anything that would tie it to you or to your
hardware: your phone's manufacturer and model, its exact OS build, its screen
size, the app's package name, the Bluetooth names of your glasses — which
carry their serial number — and the texts and road names of your last
directions. What remains is the app version, the operating system family,
whether the glasses are connected, battery percentages, any raw protocol
frames you chose to record, and the directions log: for the last navigation
notifications, how they were read (arrow, distance to the turn), and what was
sent to the glasses' navigation screen and what it answered. That is enough
to decode a protocol problem and not enough to identify a person.

You can switch that off if you are debugging your own device and want the
details. The app lists exactly what the file contains before writing it, saves
it as JSON you own, and hands it to your system share sheet. Where it goes is
entirely your decision.

No GPS position, no contacts, no audio, ever: the road names of the
directions are only in a report you chose not to redact. Recording protocol frames is off by
default and only records while you leave it on.

### The action journal

Behind developer mode, then ten taps on the protocol bench's title, sits a
journal that records the app's own actions — each Bluetooth write's command
byte and length, heartbeats, syncs, connection events with their reasons.
It exists to chase connection bugs, and three properties keep it honest:
it never records content (that a notification was sent, never what it
said); it never leaves the device unless you copy it out yourself; and it
switches itself off 24 hours after being enabled, so a journal forgotten
on cannot quietly record a stranger's week — the stranger being future
you.

## Where your data lives

On your phone, in the app's private storage: notes, checklists, reminders,
dictation history, your settings, a cached weather reading, and any feedback
draft or unsent feedback message. Uninstalling the app deletes all of it.
There is no backup to any server. The only copy that ever leaves is a
feedback message you sent.

## Children

The app is not directed at children and collects nothing on its own.

## Third parties

There are no advertising networks, no analytics SDKs, no crash reporting and
no tracking of any kind. No data is sold or shared. Feedback you send is read
by the maintainer and shared with no one.

## Changes

Any change to this policy will be committed to the repository, so the full
history is public:
<https://github.com/LabbeSimon/G1_Extended/commits/main/PRIVACY.md>

## Contact

Open an issue: <https://github.com/LabbeSimon/G1_Extended/issues>
