# meetrec

App audio recorder for macOS, built to **record meetings** (Google Meet in
Firefox, or any app) and **transcribe them later, locally**. It runs in the
terminal, uses only native Apple APIs, and nothing leaves your Mac.

```
$ meetrec

 ✻ meetrec — local recorder for meetings and app audio

 What do you want to record?

 ❯ [ ] All system audio
   [x] Firefox  org.mozilla.firefox  · audio
   [ ] Music  com.apple.Music

 ↑/↓ move · space select · enter record · r refresh · q quit

 Include your microphone?

 ❯ With microphone — your voice is recorded too (recommended for meetings)
   Without microphone — only the app audio

 ● recording  Firefox
   2026-07-14_14-30-05_Firefox.wav · 48.0 kHz · stereo · 24-bit

   APP ████████████░░░░░░░░░░░░░░░░  -14.2 dB  peak  -3.1 dB
   MIC ████░░░░░░░░░░░░░░░░░░░░░░░░  -32.0 dB  peak -18.4 dB

   00:42:10 · 726.0 MB   space pause · q stop
```

When a recording ends the app doesn't close: you go back to the menu to record
another (or `q` to quit).

## Requirements

- macOS 14.4 or later (uses Core Audio *process taps*; tested on macOS 26)
- Xcode Command Line Tools (`xcode-select --install`) to build

## Build and install

```sh
cd meeting-recorder-app
swift build -c release
# optional: make it available as a command
sudo cp .build/release/meetrec /usr/local/bin/
```

For a signed/notarized universal (arm64 + x86_64) build for distribution, see
`scripts/build-release.sh`.

## Permissions (first time only)

When you start the first recording, macOS asks for two permissions **for your
terminal** (Terminal.app, iTerm, etc.):

1. **System Audio Recording** — a dialog appears; accept it.
   If you denied it by mistake: System Settings → Privacy & Security → Screen &
   System Audio Recording → “System Audio Recording only” section → enable your
   terminal.
2. **Microphone** (only if you record with the mic) — System Settings → Privacy
   & Security → Microphone.

You don't need the *screen* recording permission: the app uses the modern audio
tap API, which has its own, narrower permission.

## Usage

```sh
meetrec                      # interactive: pick app and microphone with arrows
meetrec --list               # see which processes have audio right now
meetrec --list --json        # same, machine-readable
meetrec --app Firefox        # direct, no app menu
meetrec --system             # all system audio
meetrec --app Firefox --no-mic --out ~/Meetings
meetrec --app Firefox --seconds 7200   # auto-stop at 2 h
```

In the menus: **↑/↓** move, **space** selects (you can pick several apps),
**enter** confirms, **r** refreshes the list, **esc** goes back.

| Option | Description |
|---|---|
| `--mic` / `--no-mic` | include your microphone in the mix or not (otherwise you're asked) |
| `--mic-gain <f>` | microphone gain in the mix (default `1.0`) |
| `--out <folder>` | destination (default `~/Documents/Grabaciones`) |
| `--seconds <n>` | stop automatically after *n* seconds |
| `--sha256` | print an integrity hash of the file when done |
| `--json` | with `--list`, print the processes as JSON |
| `--all`, `-a` | with `--list`, also show system processes |
| `--quiet` | suppress non-essential progress output |
| `--no-color` | disable ANSI color |
| `--plain` | line-based output (screen-reader friendly) |
| `--version`, `-V` | print the version and exit |

Environment variables (used as defaults below explicit flags):

| Variable | Effect |
|---|---|
| `MEETREC_OUT` | default output folder |
| `MEETREC_MIC_GAIN` | default microphone gain |
| `MEETREC_MIC` = `1`/`0` | default microphone on/off |
| `NO_COLOR` / `FORCE_COLOR` | disable / force ANSI color |
| `MEETREC_PLAIN` = `1` | line-based output (screen-reader friendly) |

During recording: **space** pauses/resumes, **q** stops and closes the file
cleanly (back to the menu); **Ctrl-C** also saves and closes but quits the app.
Press it three times to force an immediate exit if something is stuck.

### Usage notes

- **Audio is per application, not per window**: on macOS, audio belongs to
  processes. For a Meet in Firefox, pick “Firefox”: all the meeting audio comes
  out of that process.
- **Record with the microphone for meetings**: the app audio carries the other
  people's voices; your own voice only comes in through the microphone. Without
  the mic, your side of the conversation isn't recorded.
- If your app **isn't in the list**, it's because it hasn't played audio since
  it opened. Join the meeting (or play anything) and press `r` to refresh.
- You can **change your audio output** (headphones, AirPods) mid-meeting: capture
  reconnects on its own in under a second.
- Paused recording leaves no silence: the paused stretch simply doesn't exist in
  the file.
- **Accessibility**: `--plain` (or `MEETREC_PLAIN=1`) switches to a line-based
  output that's friendly to screen readers; it's selected automatically when
  VoiceOver is running. `NO_COLOR` disables color.

## Quality and format

- WAV PCM **24-bit stereo, lossless**, at the system's native rate (48 kHz
  usually) — an ideal source for local transcription.
- ~1 GB per hour. If a recording exceeds ~3.5 h, the file splits itself
  (`…parte2.wav`) to stay under the WAV format's 4 GB limit.
- The file is written incrementally: the header is updated every second and
  `fsync` runs every 10 s. If your Mac loses power at hour 59, you lose at most a
  few seconds, not the meeting.
- While recording, the Mac won't sleep (power assertion); the screen may still
  turn off.

## Security

- **Zero network**: there isn't a single network call in the code. Everything
  stays on your Mac.
- **Zero external dependencies**: only Apple frameworks. The whole codebase is
  ~1400 auditable lines.
- The audio *tap* and the aggregate device are created **private**: no other app
  can see them or read from them.
- Files are `0600` and the folder `0700`: only your user can read them.
- The system (TCC) permissions are revocable whenever you want in Settings.
- **Watch out for iCloud**: if you have “Desktop & Documents” syncing on, the
  default folder (`~/Documents/Grabaciones`) is uploaded to iCloud like anything
  else in Documents. To keep recordings off iCloud entirely, use
  `--out ~/Recordings` (outside Documents) or turn that sync off.
- For encryption at rest, enable FileVault (Settings → Privacy & Security).
- `--sha256` prints an integrity hash in case you need to prove the file wasn't
  altered.

## Local transcription

Any local tool understands these WAVs. For example with
[whisper.cpp](https://github.com/ggml-org/whisper.cpp):

```sh
brew install whisper-cpp
# download a model once (large-v3 is the strongest for Spanish)
whisper-cli -l es -m ggml-large-v3.bin \
  -f ~/Documents/Grabaciones/2026-07-14_14-30-05_Firefox.wav \
  --output-txt --output-srt
```

MacWhisper, Aiko, or `mlx_whisper` also work if you prefer a GUI or Apple-Silicon
GPU acceleration.

## How it works

```
private process tap (Firefox…) ───────┐
                                       ├─ private aggregate device ─ IOProc
microphone (optional, drift-comp) ─────┘            │
                                          in-memory queue (60 s cap)
                                                    │
                                          writer thread → 24-bit WAV
                                          (header every 1 s · fsync every 10 s)
```

It uses `CATapDescription` + `AudioHardwareCreateProcessTap` (macOS 14.4+) — the
API Apple replaced the old virtual audio extensions with — inside a private
*aggregate device* whose master clock is your output device, with drift
compensation on the tap and the microphone so a 2-hour meeting doesn't
accumulate offset.

## Development

```sh
swift build            # build
swift test             # run the unit tests (needs full Xcode for XCTest)
```

CI (build + tests + smoke checks) runs on GitHub Actions macOS runners; see
`.github/workflows/ci.yml`.
