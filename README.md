<div align="center">

<img src="docs/images/icon.svg" width="112" height="112" alt="Earshot icon: lines of text turning into sound waves">

# Earshot

**Listen instead of read.**<br>
A macOS menu bar app that reads anything on screen aloud in a natural local voice —<br>web pages, mail, docs, PDFs, notifications — at 2–3× speed, only into your headphones.

[![CI](https://github.com/Naman503/earshot/actions/workflows/ci.yml/badge.svg)](https://github.com/Naman503/earshot/actions/workflows/ci.yml)
![macOS 15+](https://img.shields.io/badge/macOS-15%2B-000000?logo=apple&logoColor=white)
![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-required-8E90FF)
![Runs fully offline](https://img.shields.io/badge/data%20sent-none-22C55E)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

<br>

<img src="docs/images/menu.png" width="420" alt="Earshot's menu bar popup while reading: status, output device, playback controls, slow and fast modes, and speed chips from 1.5× to 3×">

<sub>The menu bar popup while reading: live status, playback controls, slow/fast modes and one-click speeds.</sub>

</div>

---

## 📑 Contents

[See and hear it](#-see-and-hear-it) · [Why](#-why) · [Highlights](#-highlights) · [Setup](#-setup) · [Permissions](#-permissions) · [Default controls](#-default-controls) · [Features in detail](#-features-in-detail) · [How it works](#-how-it-works) · [Privacy](#-privacy) · [Troubleshooting](#-troubleshooting) · [License](#-license)

## 🎬 See and hear it

<div align="center">
<img src="docs/media/demo.gif" width="720" alt="Earshot reading a document: each word is highlighted as it is spoken, moving through the text">
</div>

The real thing, recorded from the app — the highlight you see is following the voice at **2.4× speed**:

- **[▶ Watch the demo with sound](docs/media/demo.mp4)** — the same clip with the voice you'd hear (Kokoro `af_heart`, 2.4×, time-stretched with WSOLA).
- **[🔊 Hear the voice at its natural pace](docs/media/voice-sample.mp4)** — what the voice sounds like before any speed-up.

## 💡 Why

Most of a day at a computer is reading — articles, replies, documentation, long chat answers. The Mac's built-in Spoken Content can read some of it, but:

- **It doesn't reach most apps.** Browser pages, Electron apps and PDFs need a selection first, if they work at all.
- **Robotic at speed.** System voices smear words together above ~1.5×; neural ones that sound good can't keep up.
- **No follow-along.** You can't glance back at the page and find the sentence being spoken.
- **It will happily blast your open-plan office.** There's no "headphones only".

Earshot is one app for all of it: point at any paragraph, tap the trackpad, and listen — with the spoken word highlighted on the page, the page scrolling itself like a teleprompter, and speech that stays clear at 2–3×. Reading runs entirely on your Mac; no text or audio leaves it.

## ✨ Highlights

| | |
|---|---|
| **Point and tap** | A four-finger tap reads from the sentence under the pointer; double-tap reads from there to the end. Tap a selection to read just the selection. Works in every app — Safari, Chrome, Brave, Arc, Edge, Mail, PDFs, Electron apps — with OCR as the fallback for images. |
| **Natural and fast** | Kokoro-82M runs locally on Apple Silicon (~12× real time, first words in ~0.3 s). Speech is generated at its natural pace and time-stretched with WSOLA, so words stay crisp at 2–3×. 28 English voices plus Hindi voices for Devanagari text, chosen per paragraph automatically. |
| **Follow along** | The spoken word is highlighted on the page and the page eases up one line at a time like a teleprompter, keeping the spoken line at the same height (or turns pages, if you prefer). Click any word to jump the voice there. |
| **Headphones only** | Never speaks on the Mac speakers unless you allow it. With no headphones in, a tap offers "Read anyway", which uses the speakers for that one reading only; every tap asks again. Pauses when headphones disconnect, resumes when they're back. |
| **Notification announcer** | "WhatsApp. Rahul. Read it?" — answer with a four-finger tap or ⌃⌥N. Long messages are summarized on-device first. Playing media can duck or pause while a notification is read. |
| **Media aware** | Other audio (videos, Spotify) ducks while Earshot speaks and fades back after — or pauses outright, your choice. |
| **Silent in meetings** | While another app uses the microphone, nothing plays on its own: no notifications, no ready cards or cues, and the call's audio is never touched. A tap asks first (“Read anyway”, that tap only); replies that finished during the call get one quiet card after it. |
| **Summaries of Claude replies** | Tap a long Claude reply and a Summarize pill shows at the top right of the window. Claude Haiku writes a short spoken summary through the `claude` command on your Mac (your own plan, about 1,500 tokens each); every number, version and file name in it is checked against the reply, and anything that doesn't match means the whole reply is read instead. Read all goes back to the full reply. Switch it off in Settings. |
| **Talk with Claude** | Press ⌃⌥T and just talk: your words are written down on the Mac, Claude answers in a sentence or two in Earshot's voice, about two seconds after you stop. Talk over it to interrupt; say “stop” for quiet and “hang up” to end. Needs macOS 26 and the `claude` command, signed in with your own plan. Ask for something that needs your files or the web and it says so, has a second Claude look, and reads you the answer while you keep talking. Nothing is ever changed. A card at the top right shows both sides and what's being looked at; *Past voice conversations* in the menu has the earlier ones. |
| **Summaries** | A 3–5 sentence spoken gist of any page or selection from Apple's on-device model, then "Read the whole page?". |
| **Auto-read** | New text on chosen sites or apps — a chat reply, a search answer — is read once it stops changing. Your own typing is never read. |
| **Insights** | How long you listened today, this week and overall; words heard and how long reading them yourself would take; your listening pace; when in the day you listen; which apps it comes from; streaks; and how long the listening queue would take. Kept on your Mac only — counts, never the text. |
| **Yours to tune** | Every shortcut and gesture is rebindable; voices, speeds, scrolling, highlight style, notification rules and text cleanup are all in Settings. |

## 🚀 Setup

Earshot is built from source (a notarized download may come later). You need:

- A Mac with **Apple Silicon** (M1 or newer — the voice model runs on [MLX](https://github.com/ml-explore/mlx))
- **macOS 15** or newer (macOS 26 for on-device summaries)
- **Xcode Command Line Tools** (`xcode-select --install`) and **[uv](https://docs.astral.sh/uv/)** (`brew install uv`)

**1. Clone and install the speech engine** (~1 GB download once — the Kokoro voice model and its Python packages; fully offline afterwards):

```bash
git clone https://github.com/Naman503/earshot.git
cd earshot
scripts/install-engine.sh
```

**2. Build and install the app:**

```bash
cd app
scripts/bundle.sh release
ditto build/Earshot.app /Applications/Earshot.app
open /Applications/Earshot.app
```

**3. Grant permissions** when Earshot asks (see below), plug in your headphones, put the pointer on any paragraph and **tap the trackpad with four fingers**.

> **Tip:** `scripts/bundle.sh` signs ad-hoc by default. If you have a development certificate, build with `SIGN_IDENTITY=<identity> scripts/bundle.sh release` so permission grants survive rebuilds.

## 🔐 Permissions

| Permission | Needed for | Required? |
|---|---|---|
| **Accessibility** | Reading text under the pointer, trackpad gestures, the follow-along highlight | Yes |
| **Screen Recording** | OCR fallback for images, PDFs and apps without accessible text | Optional |
| **Audio capture** | Ducking other apps' audio while Earshot speaks | Optional |
| **Microphone** | Voice conversations with Claude (asked the first time you start one), and hearing the Mac from the phone app | No |

Each one is explained and linked from **Earshot → Settings → General**; everything optional degrades gracefully when not granted.

## ⌨️ Default controls

Every shortcut and gesture below is rebindable in Settings.

| Action | Shortcut | Gesture |
|---|---|---|
| Read selection, or paragraph under pointer | ⌃⌥R | 4-finger tap |
| Read from pointer to the end | ⌃⌥A | 4-finger double-tap |
| Read the whole section (heading to heading) | ⌃⌥B | |
| Read everything visible on screen | ⌃⌥V | |
| Read the whole window | ⌃⌥W | |
| Pause / resume | ⌃⌥P | 3-finger double-tap |
| Stop | ⌃⌥S, or Esc while reading | 5-finger tap |
| Next / previous sentence | ⌃⌥→ / ⌃⌥← | |
| Next / previous paragraph | ⌃⌥⇧→ / ⌃⌥⇧← | |
| Faster / slower | ⌃⌥↑ / ⌃⌥↓ | |
| Slow / fast mode (hold, or toggle to stay) | configurable | |
| Read the clipboard | ⌃⌥C | |
| Read the last thing again | ⌃⌥Z | |
| Read the latest reply in the chat in front | ⌃⌥E | |
| What's needed from me? (only the question or decision in the latest reply) | ⌃⌥D | |
| Talk with Claude (start / end) | ⌃⌥T | |
| Play the listening queue (again: skip to the next) | ⌃⌥Q | |
| Auto-read new text on this page (on/off) | ⌃⌥L | |
| Summarize the page or selection, then offer to read it | ⌃⌥G | 4-finger triple-tap |
| Read latest notification / answer "yes" | ⌃⌥N | 4-finger tap while it asks |

## 🔎 Features in detail

**Reading anything.** Text comes from the Accessibility API — including web content in Chromium browsers and Electron apps via text markers, which most readers can't reach — with character-range precision in native text views, and Vision OCR as the fallback for images, PDFs and stubborn apps. Paragraph reach is configurable: just the paragraph, N paragraphs around it, or to the end.

**Speech that keeps up.** The Kokoro engine generates at the voice's natural pace and the app time-stretches it with WSOLA, which preserves consonants that pitch-correcting players smear. In a Whisper transcription test at 2×, mishearing dropped from 21% of words to 8% versus naive speed-up. Sentences are synthesized a few ahead at every speed mode you use, so speed switches are instant and seamless.

**Speeds up in long readings.** A reading over 45 seconds starts at your normal speed and climbs to a faster one (3.1× unless you change it), 0.01× every two seconds. The voice's own pace, which differs from sentence to sentence, is evened out, and code lines (read fast) are glided into and out of. Set the top speed or turn the climb off in the menu bar popup, even mid-reading.

**Earbud controls.** While Earshot reads, your earbuds' buttons (and the keyboard's media keys) control it: play/pause, next to skip a paragraph, previous to go back one. Music and videos get them back when the reading ends.

**Tables you can follow by ear.** Each value is read with its column's name ("Kokoro. Memory: 840 MB."), instead of a run of loose cells.

**Follow along.** Per-word timings from the engine drive a highlight drawn over the page. The spoken line stays at one height (just above the middle by default) while a few lines are read (six by default), then the page eases them up together in one soft glide; scroll yourself and it waits, then glides back. Where it sits, glide time, easing, and an older page-turn style are in Settings. The highlight rides your manual scrolling too, and clicking any word jumps the voice there. OCR readings get a highlight as well.

**Notifications.** Banners are announced by app and sender, with per-app rules and quiet hours: read in full, summarize first, announce only, or stay silent. Answer "Read it?" with a four-finger tap or ⌃⌥N; no microphone needed. A playing video can keep playing, duck, or pause while the notification is read.

**Voice conversations.** The Mac's own microphone (never the earbuds', which would turn their sound into a phone call) is on only while a conversation is, and macOS shows its orange dot. macOS's on-device recogniser writes down what you say; no sound is stored or sent. The words go to Claude like typed ones, through one `claude` process that saves nothing and ends with the call. A conversation ends by itself after two minutes of quiet, when the screen locks, or when another app starts a call. On speakers it listens only between its own sentences.

**Tasks in a conversation.** Claude decides what needs looking up and always says aloud that it passed it on. A second `claude` process then gets your exact words and the last few turns, runs only as long as the task (ten minutes at most, one at a time), and its answer is read in at most three sentences once there's a pause; ask about it to hear more. “Stop that” ends it, and so does hanging up. It can read files and search the web, nothing else: no commands, no changes, no opening of web pages. It sees only the folders you've used Claude Code in during the last 90 days, never ones in Desktop, Documents, Downloads or Library, and never keys, `.env` files or credentials. What it reads goes to Claude, as in Claude Code, and it uses your plan's limits.

**Doing something else meanwhile.** *Mic off* (or “turn off the mic”) switches the microphone off at once; what you asked for is still passed on, and *Mic on* goes on with the same conversation. *End* (or “hang up”) ends it. Tasks go on either way. When an answer comes, or a session needs your permission, a silent card appears at the top right and stays until you deal with it: *Read* reads it aloud with the microphone off, *Talk* or *Answer* turns the microphone on. *Open in Claude*, on the card and in the conversation, shows that session in the Claude app; one that's still working opens when it's done, and is the app's from then on. If Earshot quits, the sessions it runs stop.

**Your other sessions.** Off until you switch it on in Settings (*Voice conversations can message and open Claude sessions*). Then you can ask what's running, tell any recent session something, or have a new one opened in a project, all by voice. Earshot reads the sessions' names, states and last answers from what Claude keeps on this Mac. For a session in the Claude app it brings that chat to the front, puts your own words in its box and presses Send; if it's busy, the words wait until it's done. A new session is an ordinary `claude` session in the project's folder (one you've trusted in Claude Code), in auto mode with your own settings; it goes on after you hang up. Its permission questions are read aloud and your spoken yes counts. The name is always said first, and a no, a stop or a correction from you cancels it (a question or a remark doesn't); what could do harm (deleting, pushing, sending) is said back and asked about, and a yes only counts for the question just heard. Every yes-or-no question also shows on the voice window with *Yes* and *No* buttons. If sending doesn't work, it says why and offers to try again; if only the Send button fails, your words stay in that chat's box for you to press Return. Money, passwords, deleting in bulk and commands or file changes too long to read out need the Return key, held down for a moment. The words that sort these out are a list, so it can miss one. Permission questions of sessions in the Claude app stay on its screen.

**Hindi.** Paragraphs that are mostly Devanagari switch to a Hindi voice automatically (choose which in Settings → Voice), so mixed Hindi/English pages read naturally end to end.

**Pronunciations.** Teach it names and jargon once in Settings.

## ⚙️ How it works

```
┌──────────────┐  four-finger tap   ┌─────────────────┐  sentences   ┌──────────────────┐
│  Trackpad /  │ ─────────────────▶ │   Earshot.app    │ ───────────▶ │  Kokoro engine    │
│  shortcuts   │                    │  (Swift, AppKit) │ ◀─────────── │  (Python, MLX)    │
└──────────────┘                    └─────────────────┘  audio+words └──────────────────┘
                                     │          │
                        Accessibility│          │word timings
                        text markers ▼          ▼
                               the page    highlight + auto-scroll
```

- [`engine/server.py`](engine/server.py) — resident Kokoro-82M (MLX) process; the app drives it over stdio, one sentence per request, a few sentences ahead, every speed variant from one voice pass.
- [`app/Sources/Earshot/TextGrabber.swift`](app/Sources/Earshot/TextGrabber.swift) — Accessibility text markers for web content, character ranges for native text views, Vision OCR as fallback.
- [`app/Sources/Earshot/HUD.swift`](app/Sources/Earshot/HUD.swift) — the on-page word highlight and teleprompter auto-scroll.
- [`app/Sources/Earshot/Trackpad.swift`](app/Sources/Earshot/Trackpad.swift) — raw multitouch frames → tap recognizer.
- [`app/Sources/Earshot/NotificationWatcher.swift`](app/Sources/Earshot/NotificationWatcher.swift) — new Notification Center banners via Accessibility; `Announcer.swift` decides what to say.
- [`app/Sources/Earshot/Ducker.swift`](app/Sources/Earshot/Ducker.swift) — a Core Audio process tap of everything except Earshot, replayed through a private aggregate device at a ramped gain.
- [`app/Sources/Earshot/TalkMode.swift`](app/Sources/Earshot/TalkMode.swift) — voice conversations: `TalkMic` hears, `TalkEars` writes down, `TalkBrain` is Claude, `TalkVoice` speaks, `TalkWork` looks things up, `ChatBox` sends to chats in the Claude app, `TalkOwn` runs the sessions opened by voice, `TalkFlow` (in the core) decides whose turn it is.
- [`app/Sources/EarshotCore`](app/Sources/EarshotCore) — the testable core: text cleanup, tap recognition, OCR layout, auto-read diffing, preferences.

## 🔒 Privacy

Reading runs entirely on your Mac. **No text, audio or telemetry leaves it**, except what you ask Claude for: the words you say in a voice conversation, the files a task in it reads, what you have it send to a session, the names and last answers of your sessions when you ask about them, and a reply you have it summarize. (Never the sound.) The words of voice conversations are kept in `~/Library/Application Support/Earshot/conversations/` on this Mac only, readable by you alone and left out of Time Machine, for 30 days or until you delete them. For the voice, the engine downloads its model once at install and runs offline from then on. Logs stay in `~/Library/Logs/Earshot/` (`earshot.log`, and `earshot.old.log` before it; at most 2 MB each once the first full one is replaced); they hold times, places and lengths, not the text, unless you turn that on in Settings › General (it goes off again when Earshot restarts).

## 🩹 Troubleshooting

- **Nothing happens on a four-finger tap** — check Accessibility is granted (Settings → General), and that your trackpad gesture isn't taken by the system (System Settings → Trackpad).
- **"Couldn't find text under the pointer"** — some apps expose no accessible text; grant Screen Recording so OCR can take over.
- **No sound** — Earshot is headphones-only by default. Connect headphones, or allow the speakers in Settings → Media.
- **The voice is quiet next to your video** — turn on ducking (Settings → Media), or raise *Volume* in the menu bar popup; above 100% Earshot is louder than other sounds, without touching the Mac's own volume.
- **A fresh build lost its permissions** — sign with a stable identity: `SIGN_IDENTITY=<cert> scripts/bundle.sh release`.

## 📄 License

[MIT](LICENSE) © 2026 Naman
