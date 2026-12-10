<img src="docs/icon.png" alt="Redpen Voice app icon" width="84" height="84">

# Redpen Voice for Mac

A free, private dictation app for macOS from the Redpen family of writing tools. Hold a key, talk, let go, and your words land where the cursor is, in almost any app.

Dictation runs locally on your Mac. Meeting notes can be written locally too, with optional outside providers only when you turn them on or click them.

**[Download Redpen Voice 0.12.3](https://github.com/cjaynewton/redpen-voice-mac/releases/latest)** (free, macOS 26 or later, Apple silicon)

<p align="center">
  <img src="docs/screenshots/quiet-ink-hero.png" alt="Redpen Voice 0.12.3 Quiet Ink floating bar states: Resting filament, Talking wave, Finishing bead, and Done mint confirmation ripple" width="880">
</p>

## How it works

1. **Hold Fn or right Option and talk.** A quiet mark floats at the bottom of your screen and moves with your voice. Double-tap the key for hands-free, then tap once to stop.
2. **Let go.** A smooth bead sweeps the filament while Voice finishes your words, then a mint ripple confirms delivery. Live focus lock keeps your words in the box where you started talking.
3. **Click the mark for controls.** Finish, Cancel, and Settings stay in one compact dark bar that never steals focus. If an app refuses a paste, Voice holds your words and pastes on your next click into any text box.

<p align="center">
  <img src="docs/screenshots/quiet-ink-controls.png" alt="Redpen Voice 0.12.3 dark controls bar and click-to-paste recovery bar" width="880">
</p>

## Choose your shape and colour

**Ribbon** is the default, with **Strokes** and **Thread** as alternatives. Every shape works with Redpen red, Coral, Green, or any custom colour. Drag the mark anywhere, tuck it at the screen edge, or turn on the elapsed timer in Floating bar settings.

<p align="center">
  <img src="docs/screenshots/quiet-ink-shapes.png" alt="Ribbon, Strokes, and Thread floating bar shapes in Redpen red, Coral, and Green" width="880">
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/floating-bar-dark.png">
  <img src="docs/screenshots/floating-bar-light.png" alt="Floating bar settings with live shape previews, colour picker, timer, and edge tuck" width="880">
</picture>

## What it does

- **Three on-device engines.** Choose **Most accurate** (Whisper), **Instant** (Parakeet Unified, writes as you talk), or **Mac built-in**.
- **Your words, as said.** Nothing is rewritten by default. Turn on **Take out ums and uhs** to strip filler sounds only, or **Tidy it up** to clean repeats and punctuation with Apple's on-device model.
- **Stays in the right box.** Live focus lock keeps live typing inside the app, window, and conversation where you started. If an app refuses a paste, click any text box to paste or press `Control-Option-V` for Paste last. `Control-Option-Z` takes back the last dictation.
- **Pauses your video and music.** Automatically pauses playing Chrome tabs or media when you talk (including across multiple Chrome copies and background updates) and resumes when you finish.
- **Learns your names.** Keep a plain word list (`claw code = Claude Code`). Fix a name twice by hand and Voice learns it automatically.
- **History and stats on your Mac.** Searchable history (keeps the last 2,000 and archives older entries locally) plus words spoken, speaking pace, and time saved.
- **Transcribe audio or video files.** Drop any audio or video file macOS can read to save a transcript beside it.

## Menu, History, and Stats

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/menu-dark.png">
  <img src="docs/screenshots/menu-light.png" alt="Redpen Voice menu with last dictation, Paste last, switches, History, Stats, and Settings" width="290">
</picture>
&nbsp;
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/history-dark.png">
  <img src="docs/screenshots/history-light.png" alt="Searchable dictation History window with Copy, Delete, and retention choices" width="440">
</picture>
</p>

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/stats-dark.png">
  <img src="docs/screenshots/stats-light.png" alt="Stats window showing words spoken, time saved, speaking pace, and book comparisons" width="440">
</picture>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/settings-dark.png">
  <img src="docs/screenshots/settings-light.png" alt="General settings with appearance, login launch, sound cues, and history archive" width="880">
</picture>

## Meeting notes

Record calls from Zoom, Meet, Teams, or any Mac app as separate **Me** and **Others** tracks, saved as Markdown in `~/Redpen Meetings` with timestamped key points, decisions, and to-dos verified against the transcript. Works in person around one Mac with speaker separation, and supports local Apple or on-Mac MLX summaries as well as optional Better summary via Claude, ChatGPT, Gemini, Cursor, or your own command.

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/menu-meeting-dark.png">
  <img src="docs/screenshots/menu-meeting-light.png" alt="Meetings menu with Start meeting notes and Open meeting notes" width="300">
</picture>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/settings-meeting-dark.png">
  <img src="docs/screenshots/settings-meeting-light.png" alt="Meetings settings with folder, audio capture, and summary options" width="880">
</picture>
</p>

## Install

1. Download `Redpen-Voice-0.12.3.dmg` from the [latest release](https://github.com/cjaynewton/redpen-voice-mac/releases/latest).
2. Open the DMG and drag **Redpen Voice** into Applications.
3. Open it once to grant Microphone and Accessibility access (and set "Press 🌐 key to" to Do Nothing in Keyboard settings if you talk with Fn). Voice checks for updates automatically.

## More details

<details>
<summary><strong>Engine accuracy and benchmarks</strong></summary>

All three engines were run on [WildSpeech-Bench](https://huggingface.co/datasets/tencent/WildSpeech-Bench) (1,100 public recordings of quiet rooms, street noise, and overlapping speech).

| Engine | Words wrong | Engine wait after audio ends |
|---|---|---|
| Most accurate (Whisper) | 7.8% | about 2 s |
| Instant (Parakeet Unified) | 9.2% | about 0.05 s |
| Mac built-in | 12.0% | |

Comparison against [FluidVoice](https://github.com/altic-dev/FluidVoice)'s engines via [FluidAudio](https://github.com/FluidInference/FluidAudio) on an M1 Max (every fourth WildSpeech recording, plus 30 one-minute LibriSpeech recordings):

| Engine | WildSpeech (275) | One-minute (30) | Engine wait after audio | Peak memory |
|---|---|---|---|---|
| Most accurate (Whisper), Redpen Voice | 7.8% | 3.5% | about 1.2 s for last stretch | |
| Instant (Parakeet Unified), Redpen Voice | 9.9% | 3.4% | 0.03 s at any length | 51 MB |
| Parakeet TDT v3, FluidVoice default | 10.3% | 5.3% | 0.12 s short, 0.73 s for 1 min | 104 MB |
| Flash (Parakeet EOU), FluidVoice option | 22.1% | not run | 0.02 s | |

On [TORGO](https://www.cs.toronto.edu/~complingweb/data/TORGO/torgo.html) (slurred speech from people with dysarthria), Whisper scored 32.2% word error vs 39.4% for Mac built-in (2.2% vs 7.7% on clear speech).

</details>

<details>
<summary><strong>Privacy and local files</strong></summary>

- **On-device speech.** Dictation runs locally on your Mac. Optional outside meeting-note providers receive transcripts only when you explicitly turn them on or click them.
- **Local storage (`~/Library/Application Support/Redpen Voice/`).**
  - `history.jsonl` and `history-archive.jsonl` store dictation text and metadata (never audio), readable only by your account. Choose to keep the last 2,000, the last week, or nothing at all.
  - `stats.json` stores daily word and timing counts only.
  - `config.json`, `names.txt`, `talk.json`, `learned.json`, `word-suggestions.json`, and optional `voiceprint.json` stay on your Mac.
  - `~/Library/Logs/RedpenVoice.log` holds timings, app names, and counts, never your words.
- **Microphone and system audio.** The mic stays warm in memory (holding only a rolling 0.6-second buffer so first words are not clipped). Normal dictations never save audio files. When pausing a video, Voice briefly inspects system audio in memory only.
- **Clipboard.** Ordinary dictation leaves your clipboard untouched. Paste last restores every clipboard item after confirming delivery.
- **Network.** Downloads chosen speech or local summary models once from Hugging Face (or Apple speech files from Apple), and checks GitHub once a day for updates.

</details>

<details>
<summary><strong>Build from source and checks</strong></summary>

Needs macOS 26 and Xcode (open Xcode once before building, with the Metal Toolchain installed).

```sh
git clone https://github.com/cjaynewton/redpen-voice-mac.git
cd redpen-voice-mac
./build.sh
```

To keep Accessibility permission across rebuilds, create a `.local.env` beside `build.sh` with `REDPEN_SIGN_ID="Apple Development"` (or your full signing identity).

Run the automated checks:

```sh
swift run redpen-voice-test
swift test
```

</details>

## Credits

- [Whisper](https://github.com/openai/whisper) by OpenAI (MIT) and [WhisperKit](https://github.com/argmaxinc/argmax-oss-swift) by Argmax.
- [Parakeet Unified 0.6B](https://huggingface.co/nvidia/parakeet-unified-en-0.6b) by NVIDIA (CC BY 4.0) and [FluidAudio](https://github.com/FluidInference/FluidAudio) by Fluid Inference (Apache 2.0).
- [Newsreader](https://fonts.google.com/specimen/Newsreader) by Production Type (SIL Open Font License 1.1).
- Sibling app: [Redpen Grammar for Mac](https://github.com/cjaynewton/redpen-grammar-mac).

## License

MIT. See [LICENSE](LICENSE).
