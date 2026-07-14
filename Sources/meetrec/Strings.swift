import Foundation

// Copy visible al usuario, centralizado en un solo lugar. La UI de meetrec está
// en inglés; los comentarios del código siguen en español (notas internas).
// Para futuros idiomas: esto es el único archivo a traducir. Regla de completitud:
// buscar acá cualquier literal con acentos/ñ para detectar textos sin migrar.

enum L {
    // MARK: - App

    static let tagline = "meetrec — local recorder for meetings and app audio"

    // MARK: - Menú: qué grabar

    enum Menu {
        static let question = "What do you want to record?"
        static let systemWide = "All system audio"
        static let noAppsHint = "no apps with audio yet: play something in the app and press r"
        static let controls = "↑/↓ move · space select · enter record · r refresh · q quit"
        static let audioTag = "audio"
    }

    // MARK: - Menú: micrófono

    enum Mic {
        static let question = "Include your microphone?"
        static let yes = "With microphone — your voice is recorded too (recommended for meetings)"
        static let no = "Without microphone — only the app audio"
        static func controls(allowBack: Bool) -> String {
            let back = allowBack ? "esc back · " : ""
            return "↑/↓ move · enter confirm · \(back)q quit"
        }
        static let requesting = "Requesting microphone permission…"
        static let denied = """
             Microphone access is denied for your terminal.
             Enable it in: System Settings → Privacy & Security → Microphone
            """
        static let fellBackNoMic = "no microphone access: recording only the app audio"
    }

    // MARK: - Pantalla de grabación

    enum Recording {
        static let recording = "recording"
        static let paused = "paused"
        static let appMeter = "APP"
        static let micMeter = "MIC"
        static let peak = "peak"
        static let controls = "space pause · q stop"
        static func format(sampleRateKHz: String) -> String {
            "\(sampleRateKHz) kHz · stereo · 24-bit"
        }
        static func part(_ index: Int) -> String { " · part \(index)" }
        static func clips(_ n: UInt64) -> String { "clips \(n)" }
        static func remaining(elapsed: String, limit: String) -> String {
            "\(elapsed) / \(limit)"
        }
        static let starting =
            "Starting capture… (the first time, macOS asks for the “System Audio Recording” permission: accept it)"
        static let closingFile = "Closing the file…"
        static let waitingPermission = "waiting for your permission…"
    }

    // MARK: - Resumen

    enum Summary {
        static let noFile = "No file was recorded."
        static let saved = "Recording saved"
        static func sha256(_ hash: String) -> String { "SHA-256: \(hash)" }
        static let sha256Failed = "could not compute the SHA-256 of this file"
        static func clippedWarning(_ n: UInt64) -> String {
            "\(n) clipped samples — consider lowering --mic-gain"
        }
    }

    // MARK: - Lista de procesos

    enum List {
        static let empty = "No audio processes registered. Play some audio and try again."
        static let header = "Processes with audio (● = playing now):"
    }

    // MARK: - Errores / avisos

    enum Errors {
        static func missingValue(_ flag: String) -> String { "missing value for \(flag)" }
        static let micGainRange = "--mic-gain must be a number between 0 and 8"
        static let secondsPositive = "--seconds must be a positive number"
        static func unknownOption(_ arg: String) -> String {
            "unknown option: \(arg)\nUse --help to see the usage."
        }
        static func noMatch(_ query: String) -> String {
            """
            No audio process matched “\(query)”.
            Tip: the app must have played audio at least once since it opened.
            Join the meeting (or play something) and try again, or list them
            with: meetrec --list
            """
        }
        static func recording(_ names: String, plural: Bool) -> String {
            "Recording \(plural ? "processes" : "process"): \(names)"
        }
        static func startFailed(_ error: String) -> String { "Could not start recording: \(error)" }
        static let permissionHint = """
             If it is a permissions issue: System Settings → Privacy & Security →
             Screen & System Audio Recording → “System Audio Recording only” →
             enable your terminal, and try again.
            """
        static let interactiveNeedsTTY =
            "interactive mode needs a terminal; use --app <name> or --system"
        static func cannotCreateDir(_ path: String, _ error: String) -> String {
            "could not create the folder \(path): \(error)"
        }
        static func listFailed(_ error: String) -> String { "error listing processes: \(error)" }
    }

    // MARK: - Avisos del grabador (mostrados en status.warning)

    enum RecorderWarnings {
        static func droppedSeconds(_ seconds: UInt64) -> String {
            "dropped \(seconds) s of audio (the disk can’t keep up)"
        }
        static let noAppSignal =
            "no signal from the app yet — check that it is playing audio and that the “System Audio Recording” permission is granted"
        static let micDisabled = "microphone disabled by an unexpected stream change"
        static let appQuitRestorable =
            "the recorded app quit — if you reopen it, capture resumes on its own"
        static let appQuitManual =
            "the recorded app quit — if you reopen it, restart meetrec to resume"
        static let deviceChanged = "the audio device changed — capture reconnected"
        static func reconnectFailed(_ error: String) -> String {
            "could not reconnect capture after the device change: \(error)"
        }
        static func stopped(_ error: String) -> String { "stopped: \(error)" }
    }

    // MARK: - Plano (no-TTY / lectores de pantalla)

    enum Plain {
        static func line(state: String, elapsed: String, size: String, file: String) -> String {
            "\(state) \(elapsed) · \(size) · \(file)"
        }
        static let warning = "WARNING"
        static let error = "ERROR"
    }

    // MARK: - Ayuda

    static let usage = """
        meetrec — records the audio of a macOS app (and optionally your microphone)
                  as a lossless 24-bit WAV, 100% local.

        USAGE:
          meetrec                     interactive: pick the app with the arrows
          meetrec --list              list the processes with audio and exit
          meetrec --app Firefox       record the app whose name matches
          meetrec --system            record ALL system audio

        OPTIONS:
          --mic / --no-mic            include (or not) your microphone in the mix
                                      (without the flag, a selector is shown)
          --mic-gain <factor>         microphone gain in the mix (default 1.0)
          --out <folder>              destination folder (default ~/Documents/Grabaciones)
          --seconds <n>               stop automatically after n seconds
          --sha256                    print the file's SHA-256 hash when done
          --json                      with --list: print the processes as JSON
          --all, -a                   with --list: also show system processes
          --quiet                     suppress non-essential progress output
          --no-color                  disable ANSI color
          --plain                     line-based output (screen-reader friendly)
          --debug                     technical diagnostic output
          --version, -V               print the version and exit
          -l                          alias of --list
          -h, --help                  this help

        CONTROLS:
          menu        arrows move · space select · enter confirm · r refresh
          recording   space pause/resume · q stop
          when a recording ends you return to the menu; q quits the app

        ENVIRONMENT:
          MEETREC_OUT                 default output folder
          MEETREC_MIC_GAIN            default microphone gain
          MEETREC_MIC = 1|0           default microphone on/off
          NO_COLOR / FORCE_COLOR      disable / force ANSI color
          MEETREC_PLAIN = 1           line-based output (screen-reader friendly)

        PERMISSIONS (first time only):
          macOS will ask for “System Audio Recording” and, if you use the
          microphone, also “Microphone”. The permission is granted to your
          terminal (Terminal.app, iTerm, etc.).
        """
}
