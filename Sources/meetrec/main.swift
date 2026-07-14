import AVFoundation
import AppKit
import CoreAudio
import CryptoKit
import Foundation

// meetrec — grabador local de audio de aplicaciones para macOS.
// Pensado para grabar reuniones (Google Meet en Firefox, etc.) y
// transcribirlas después localmente. Nada sale de tu Mac.

// Mantener sincronizado con CFBundleShortVersionString en Info.plist.
let meetrecVersion = "1.0.0"

struct Options {
    var list = false
    var all = false
    var json = false
    var appQuery: String?
    var systemWide = false
    var mic: Bool?
    var micGain: Float = 1.0
    var outputDirectory: String?
    var seconds: Double?
    var sha256 = false
    var quiet = false
    var noColor = false
    var plain = false
    var debug = false
}

enum ParseResult {
    case options(Options)
    case help
    case version
    case failure(message: String, code: Int32)
}

func printUsage() {
    print(L.usage)
}

// Parser puro y testeable: no lee argv global ni llama a exit(); el call site
// decide qué hacer con cada resultado.
func parseOptions(_ rawArguments: [String]) -> ParseResult {
    var options = Options()

    // Expandir `--opt=value` en `--opt value` (convención GNU).
    var arguments: [String] = []
    for argument in rawArguments {
        if argument.hasPrefix("--"), let equals = argument.firstIndex(of: "=") {
            arguments.append(String(argument[..<equals]))
            arguments.append(String(argument[argument.index(after: equals)...]))
        } else {
            arguments.append(argument)
        }
    }

    var index = 0
    func nextValue(for flag: String) -> String? {
        index += 1
        guard index < arguments.count, !arguments[index].hasPrefix("--") else { return nil }
        return arguments[index]
    }

    while index < arguments.count {
        let argument = arguments[index]
        switch argument {
        case "--list", "-l": options.list = true
        case "--all", "-a": options.all = true
        case "--json": options.json = true
        case "--system": options.systemWide = true
        case "--mic": options.mic = true
        case "--no-mic": options.mic = false
        case "--sha256": options.sha256 = true
        case "--quiet": options.quiet = true
        case "--no-color": options.noColor = true
        case "--plain": options.plain = true
        case "--debug": options.debug = true
        case "--version", "-V": return .version
        case "-h", "--help": return .help
        case "--app":
            guard let value = nextValue(for: "--app") else {
                return .failure(message: L.Errors.missingValue("--app"), code: 2)
            }
            options.appQuery = value
        case "--out":
            guard let value = nextValue(for: "--out") else {
                return .failure(message: L.Errors.missingValue("--out"), code: 2)
            }
            options.outputDirectory = value
        case "--mic-gain":
            guard let value = nextValue(for: "--mic-gain"), let gain = Float(value), gain > 0,
                gain <= 8
            else {
                return .failure(message: L.Errors.micGainRange, code: 2)
            }
            options.micGain = gain
        case "--seconds":
            guard let value = nextValue(for: "--seconds"), let seconds = Double(value), seconds > 0
            else {
                return .failure(message: L.Errors.secondsPositive, code: 2)
            }
            options.seconds = seconds
        default:
            return .failure(message: L.Errors.unknownOption(argument), code: 2)
        }
        index += 1
    }
    return .options(options)
}

// MARK: - Estado global de terminal / señales

// > 0 cuando llegó SIGINT/SIGTERM/SIGHUP/SIGQUIT (cuenta las repeticiones: a la
// tercera se fuerza la salida). Los loops lo consultan y cierran limpio.
var terminationRequested: Int32 = 0
// 1 cuando llegó SIGWINCH: los loops repintan.
var resizeRequested: Int32 = 0
// 1 cuando se reanudó tras Ctrl-Z (SIGCONT): re-aplicar raw mode y repintar.
var gResumeRequested: Int32 = 0
// Salida en modo plano (línea por línea): no-TTY, --plain, MEETREC_PLAIN o VoiceOver.
var gPlainMode = false
// Suprime la salida informativa (--quiet).
var gQuiet = false

// Estado que los manejadores de señales pueden tocar sin objetos Swift.
var gOriginalTermios = termios()
var gRawModeActive: Int32 = 0
let gRestoreSequence: [UInt8] = Array("\u{1B}[?25h\u{1B}[?7h\n".utf8)

func info(_ text: String) {
    guard !gQuiet else { return }
    print(text)
    fflush(stdout)
}

// Restaura la terminal desde un handler de señal usando solo primitivas
// async-signal-safe (write) más tcsetattr (thin ioctl, seguro en Darwin).
private func emergencyRestore() {
    if gRawModeActive == 1 {
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &gOriginalTermios)
    }
    gRestoreSequence.withUnsafeBufferPointer {
        _ = write(STDOUT_FILENO, $0.baseAddress, $0.count)
    }
}

func installCooperativeSignalHandlers() {
    for signalNumber in [SIGINT, SIGTERM, SIGHUP, SIGQUIT] {
        signal(signalNumber) { _ in
            terminationRequested += 1
            // A la tercera señal, forzar salida por si un stop/start quedó colgado.
            if terminationRequested >= 3 {
                emergencyRestore()
                _exit(130)
            }
        }
    }
    signal(SIGWINCH) { _ in resizeRequested = 1 }
    signal(SIGTSTP, handleSuspend)
    signal(SIGCONT) { _ in
        signal(SIGTSTP, handleSuspend)
        gResumeRequested = 1
        resizeRequested = 1
    }
}

// Restaura la tty antes de suspender de verdad (si no, el shell queda sin eco).
func handleSuspend(_ signalNumber: Int32) {
    emergencyRestore()
    signal(SIGTSTP, SIG_DFL)
    raise(SIGTSTP)
}

// Durante recorder.start() el proceso puede quedar bloqueado esperando que
// el usuario acepte el permiso de macOS; ahí la señal no puede ser
// cooperativa: restaura la terminal y sale.
func installEmergencySignalHandlers() {
    for signalNumber in [SIGINT, SIGTERM, SIGHUP, SIGQUIT] {
        signal(signalNumber) { _ in
            emergencyRestore()
            _exit(130)
        }
    }
}

// Red de seguridad ante traps del runtime de Swift (fatalError, overflow…),
// que terminan en SIGABRT/SIGILL/etc. sin correr atexit: restaurar y re-lanzar.
func installFatalSignalHandlers() {
    for signalNumber in [SIGABRT, SIGSEGV, SIGILL, SIGBUS, SIGTRAP, SIGFPE] {
        signal(signalNumber) { signalNumber in
            emergencyRestore()
            signal(signalNumber, SIG_DFL)
            raise(signalNumber)
        }
    }
}

// MARK: - Lista de procesos (--list)

struct ProcessJSON: Encodable {
    let name: String
    let pid: pid_t
    let bundleID: String?
    let playing: Bool
}

func printProcessList(all: Bool, json: Bool) {
    do {
        let processes = try AudioProcessList.fetch(includeAll: all)
        if json {
            let payload = processes.map {
                ProcessJSON(
                    name: $0.name, pid: $0.pid, bundleID: $0.bundleID, playing: $0.isPlayingOutput)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(payload), let text = String(data: data, encoding: .utf8)
            {
                print(text)
            } else {
                print("[]")
            }
            return
        }
        if processes.isEmpty {
            print(L.List.empty)
            return
        }
        print(L.List.header + "\n")
        for process in processes {
            let marker = process.isPlayingOutput ? "\(ANSI.green)●\(ANSI.reset)" : " "
            let bundle = process.bundleID.map { "  \(ANSI.dim)\($0)\(ANSI.reset)" } ?? ""
            print("  \(marker) \(process.name) (pid \(process.pid))\(bundle)")
        }
    } catch {
        fputs(L.Errors.listFailed("\(error)") + "\n", stderr)
        exit(1)
    }
}

func resolveByName(_ query: String) -> ([AudioObjectID], String) {
    let processes = (try? AudioProcessList.fetch(includeAll: true)) ?? []
    let matches = processes.filter {
        $0.name.localizedCaseInsensitiveContains(query)
            || ($0.bundleID?.localizedCaseInsensitiveContains(query) ?? false)
    }
    guard !matches.isEmpty else {
        fputs(L.Errors.noMatch(AudioProcessList.sanitizeForDisplay(query)) + "\n", stderr)
        exit(1)
    }
    let names = Set(matches.map(\.name))
    info(L.Errors.recording(names.sorted().joined(separator: ", "), plural: names.count != 1))
    return (matches.map(\.objectID), names.sorted().joined(separator: "+"))
}

// MARK: - Menú: qué grabar

private struct PickerEntry {
    let objectID: AudioObjectID?  // nil → todo el sistema
    let name: String
    let bundleID: String?
    let playing: Bool
}

private func fetchPickerEntries() -> [PickerEntry] {
    let processes = (try? AudioProcessList.fetch(includeAll: false)) ?? []
    let system = PickerEntry(objectID: nil, name: L.Menu.systemWide, bundleID: nil, playing: false)
    return [system]
        + processes.map {
            PickerEntry(
                objectID: $0.objectID, name: $0.name, bundleID: $0.bundleID,
                playing: $0.isPlayingOutput)
        }
}

// Vuelve a aplicar raw mode y pide repintado si se reanudó tras Ctrl-Z.
private func handleResumeIfNeeded() {
    if gResumeRequested != 0 {
        gResumeRequested = 0
        rawMode.reapply()
    }
}

// nil → salir de la app.
func pickTargets() -> ([AudioObjectID]?, String)? {
    let menu = MenuScreen()
    var entries = fetchPickerEntries()
    var pointer = 0
    var selectedIDs = Set<AudioObjectID>()
    var systemSelected = false
    var needsRender = true

    defer { menu.finish() }
    while true {
        if terminationRequested != 0 { return nil }
        handleResumeIfNeeded()

        if needsRender {
            var lines: [String] = []
            lines.append(" \(ANSI.bold)\(L.Menu.question)\(ANSI.reset)")
            lines.append("")
            for (index, entry) in entries.enumerated() {
                let isSelected = entry.objectID.map { selectedIDs.contains($0) } ?? systemSelected
                let pointerMark = index == pointer ? "\(ANSI.cyan)❯\(ANSI.reset)" : " "
                let box = isSelected ? "\(ANSI.cyan)[x]\(ANSI.reset)" : "\(ANSI.dim)[ ]\(ANSI.reset)"
                var text = index == pointer ? "\(ANSI.bold)\(entry.name)\(ANSI.reset)" : entry.name
                if let bundleID = entry.bundleID {
                    text += "  \(ANSI.dim)\(bundleID)\(ANSI.reset)"
                }
                if entry.playing {
                    text += "  \(ANSI.green)· \(L.Menu.audioTag)\(ANSI.reset)"
                }
                lines.append(" \(pointerMark) \(box) \(text)")
            }
            if entries.count == 1 {
                lines.append("     \(ANSI.dim)\(L.Menu.noAppsHint)\(ANSI.reset)")
            }
            lines.append("")
            lines.append(" \(ANSI.dim)\(L.Menu.controls)\(ANSI.reset)")
            menu.render(lines)
            needsRender = false
        }

        switch readKey(timeoutMs: 250) {
        case .up:
            pointer = max(0, pointer - 1)
            needsRender = true
        case .down:
            pointer = min(entries.count - 1, pointer + 1)
            needsRender = true
        case .space:
            let entry = entries[pointer]
            if let objectID = entry.objectID {
                if selectedIDs.contains(objectID) {
                    selectedIDs.remove(objectID)
                } else {
                    selectedIDs.insert(objectID)
                    systemSelected = false
                }
            } else {
                systemSelected.toggle()
                if systemSelected { selectedIDs.removeAll() }
            }
            needsRender = true
        case .enter:
            var chosen = entries.filter { entry in
                entry.objectID.map { selectedIDs.contains($0) } ?? systemSelected
            }
            if chosen.isEmpty { chosen = [entries[pointer]] }
            if chosen.contains(where: { $0.objectID == nil }) {
                return (nil, "system")
            }
            return (chosen.compactMap(\.objectID), chosen.map(\.name).joined(separator: "+"))
        case .character("r"), .character("R"):
            entries = fetchPickerEntries()
            pointer = min(pointer, entries.count - 1)
            selectedIDs.formIntersection(Set(entries.compactMap(\.objectID)))
            needsRender = true
        case .character("q"), .character("Q"), .escape, .eof:
            return nil
        case .timeout:
            if resizeRequested != 0 {
                resizeRequested = 0
                needsRender = true
            }
        case .interrupted:
            if terminationRequested != 0 { return nil }
        default:
            break
        }
    }
}

// MARK: - Menú: micrófono

enum MicChoice: Equatable { case yes, no, back, quit }

func chooseMic(allowBack: Bool) -> MicChoice {
    let menu = MenuScreen()
    var pointer = 0
    var needsRender = true
    let items = [L.Mic.yes, L.Mic.no]
    defer { menu.finish() }
    while true {
        if terminationRequested != 0 { return .quit }
        handleResumeIfNeeded()

        if needsRender {
            var lines = [" \(ANSI.bold)\(L.Mic.question)\(ANSI.reset)", ""]
            for (index, item) in items.enumerated() {
                let mark = index == pointer ? "\(ANSI.cyan)❯\(ANSI.reset)" : " "
                let text = index == pointer ? "\(ANSI.bold)\(item)\(ANSI.reset)" : item
                lines.append(" \(mark) \(text)")
            }
            lines.append("")
            lines.append(" \(ANSI.dim)\(L.Mic.controls(allowBack: allowBack))\(ANSI.reset)")
            menu.render(lines)
            needsRender = false
        }

        switch readKey(timeoutMs: 250) {
        case .up:
            pointer = 0
            needsRender = true
        case .down:
            pointer = 1
            needsRender = true
        case .enter: return pointer == 0 ? .yes : .no
        case .escape: if allowBack { return .back }
        case .character("q"), .character("Q"), .eof: return .quit
        case .timeout:
            if resizeRequested != 0 {
                resizeRequested = 0
                needsRender = true
            }
        case .interrupted:
            if terminationRequested != 0 { return .quit }
        default: break
        }
    }
}

// MARK: - Permiso de micrófono

func ensureMicrophonePermission() -> Bool {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized:
        return true
    case .notDetermined:
        info(" \(ANSI.dim)\(L.Mic.requesting)\(ANSI.reset)")
        let semaphore = DispatchSemaphore(value: 0)
        var granted = false
        AVCaptureDevice.requestAccess(for: .audio) { ok in
            granted = ok
            semaphore.signal()
        }
        semaphore.wait()
        return granted
    default:
        fputs(L.Mic.denied + "\n", stderr)
        return false
    }
}

// MARK: - Utilidades

func sanitizeForFileName(_ text: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
    let mapped = text.map { character -> Character in
        if character.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
            return character
        }
        return "-"
    }
    return String(String(mapped).prefix(40))
}

func computeSHA256(url: URL) -> String? {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? handle.close() }
    var hasher = SHA256()
    while let chunk = try? handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
        hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

// MARK: - Grabación

enum NextAction { case again, quit }

struct RecordingResult {
    let next: NextAction
    let success: Bool
}

@discardableResult
func printSummary(recorder: Recorder, status: RecorderStatus, options: Options) -> Bool {
    print("")
    if let error = status.errorMessage {
        fputs(" \(ANSI.red)✗ \(error)\(ANSI.reset)\n", stderr)
    }
    let parts = recorder.allPartURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
    guard !parts.isEmpty else {
        print(" \(L.Summary.noFile)\n")
        return false
    }
    print(" \(ANSI.green)✓ \(L.Summary.saved)\(ANSI.reset)")
    for part in parts {
        let size =
            (try? FileManager.default.attributesOfItem(atPath: part.path)[.size] as? UInt64) ?? nil
        let path = AudioProcessList.sanitizeForDisplay(part.path)
        print("   \(path) \(ANSI.dim)(\(formatBytes(size ?? 0)))\(ANSI.reset)")
        if options.sha256 {
            if let hash = computeSHA256(url: part) {
                print("   \(ANSI.dim)\(L.Summary.sha256(hash))\(ANSI.reset)")
            } else {
                print("   \(ANSI.yellow)! \(L.Summary.sha256Failed)\(ANSI.reset)")
            }
        }
    }
    let formatText = L.Recording.format(
        sampleRateKHz: String(format: "%.1f", Double(status.sampleRate) / 1000))
    print("   \(ANSI.dim)\(formatDuration(status.seconds)) · \(formatText)\(ANSI.reset)")
    if status.clippedSamples > 0 {
        print("   \(ANSI.yellow)! \(L.Summary.clippedWarning(status.clippedSamples))\(ANSI.reset)")
    }
    print("")
    return status.errorMessage == nil
}

func runRecording(
    targetIDs: [AudioObjectID]?,
    label: String,
    includeMic: Bool,
    options: Options,
    outputDirectory: URL,
    stdinIsTTY: Bool,
    stdoutIsTTY: Bool,
    returnToMenu: Bool
) -> RecordingResult {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
    let baseName = "\(formatter.string(from: Date()))_\(sanitizeForFileName(label))"

    let config = RecorderConfig(
        processObjectIDs: targetIDs,
        label: label,
        includeMic: includeMic,
        micGain: options.micGain,
        outputDirectory: outputDirectory,
        fileBaseName: baseName,
        debug: options.debug
    )
    let recorder = Recorder(config: config)

    info(" \(ANSI.dim)\(L.Recording.starting)\(ANSI.reset)")

    installEmergencySignalHandlers()
    do {
        try recorder.start()
    } catch {
        installCooperativeSignalHandlers()
        fputs(" \(ANSI.red)✗ \(L.Errors.startFailed("\(error)"))\(ANSI.reset)\n", stderr)
        fputs(L.Errors.permissionHint + "\n", stderr)
        // En modo interactivo se vuelve al menú (el error queda visible arriba).
        return RecordingResult(
            next: returnToMenu && terminationRequested == 0 ? .again : .quit, success: false)
    }
    installCooperativeSignalHandlers()

    let renderer = StatusRenderer(
        label: label, includeMic: includeMic, isTTY: stdoutIsTTY, secondsLimit: options.seconds)
    var exitApp = false
    var stdinUsable = stdinIsTTY
    let wallStart = Date()

    recordLoop: while true {
        if terminationRequested != 0 {
            exitApp = true
            break
        }
        handleResumeIfNeeded()
        let status = recorder.status()
        renderer.render(status)
        if status.errorMessage != nil { break }
        if let limit = options.seconds, Date().timeIntervalSince(wallStart) >= limit { break }

        if stdinUsable {
            switch readKey(timeoutMs: 100) {
            case .character("q"), .character("Q"):
                break recordLoop
            case .space:
                recorder.togglePause()
            case .eof:
                // stdin murió: seguir grabando sin teclado.
                stdinUsable = false
            case .interrupted:
                if terminationRequested != 0 {
                    exitApp = true
                    break recordLoop
                }
            default:
                break
            }
        } else {
            usleep(100_000)
        }
    }

    renderer.finish()
    info(" \(ANSI.dim)\(L.Recording.closingFile)\(ANSI.reset)")
    recorder.stop()
    let finalStatus = recorder.status()
    let success = printSummary(recorder: recorder, status: finalStatus, options: options)

    if exitApp || !stdinIsTTY || !stdoutIsTTY {
        return RecordingResult(next: .quit, success: success)
    }
    // Directo de vuelta al menú; con --app la corrida termina acá.
    return RecordingResult(next: returnToMenu ? .again : .quit, success: success)
}

// MARK: - Programa principal

let stdoutIsTTY = isatty(STDOUT_FILENO) == 1
let stdinIsTTY = isatty(STDIN_FILENO) == 1
signal(SIGPIPE, SIG_IGN)
installFatalSignalHandlers()
installCooperativeSignalHandlers()
atexit {
    // Red de seguridad para salidas por exit() que no pasaron por shutdown().
    guard gRawModeActive == 1 else { return }
    tcsetattr(STDIN_FILENO, TCSAFLUSH, &gOriginalTermios)
    gRestoreSequence.withUnsafeBufferPointer { _ = write(STDOUT_FILENO, $0.baseAddress, $0.count) }
}

var options: Options
switch parseOptions(Array(CommandLine.arguments.dropFirst())) {
case .help:
    printUsage()
    exit(0)
case .version:
    print("meetrec \(meetrecVersion)")
    exit(0)
case .failure(let message, let code):
    fputs(message + "\n", stderr)
    exit(code)
case .options(let parsed):
    options = parsed
}

gQuiet = options.quiet

// Capacidades de terminal: color (SGR) y control (cursor) por separado.
let environment = ProcessInfo.processInfo.environment
let isDumbTerminal = environment["TERM"] == "dumb"
ANSI.controlEnabled = stdoutIsTTY && !isDumbTerminal
let noColor = environment["NO_COLOR"] != nil || options.noColor
let forceColor = environment["FORCE_COLOR"] != nil
ANSI.colorEnabled = !noColor && (forceColor || (stdoutIsTTY && !isDumbTerminal))
gPlainMode =
    options.plain || environment["MEETREC_PLAIN"] == "1" || NSWorkspace.shared.isVoiceOverEnabled

if options.list {
    printProcessList(all: options.all, json: options.json)
    exit(0)
}

// Defaults por variable de entorno (por debajo de los flags explícitos).
if options.outputDirectory == nil, let envOut = environment["MEETREC_OUT"], !envOut.isEmpty {
    options.outputDirectory = envOut
}

let outputDirectory: URL
if let custom = options.outputDirectory {
    outputDirectory = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
} else {
    outputDirectory = FileManager.default
        .homeDirectoryForCurrentUser
        .appendingPathComponent("Documents/Grabaciones")
}
do {
    try FileManager.default.createDirectory(
        at: outputDirectory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
} catch {
    fputs(L.Errors.cannotCreateDir(outputDirectory.path, "\(error)") + "\n", stderr)
    exit(1)
}

let rawMode = TerminalRawMode()

func shutdown(_ code: Int32) -> Never {
    rawMode.restore()
    fputs(ANSI.showCursor + ANSI.autowrapOn, stdout)
    fflush(stdout)
    exit(code)
}

let interactiveMode = options.appQuery == nil && !options.systemWide

if interactiveMode && (!stdinIsTTY || !stdoutIsTTY) {
    fputs(L.Errors.interactiveNeedsTTY + "\n", stderr)
    exit(2)
}

if stdinIsTTY { rawMode.enable() }

// Default de micrófono: si no viene por flag ni env, se elige en el selector;
// sin terminal (no-interactivo) el micrófono NO se graba salvo pedido explícito,
// para no capturar tu voz por sorpresa en corridas automatizadas.
if options.mic == nil, let envMic = environment["MEETREC_MIC"] {
    options.mic = envMic == "1"
}

if interactiveMode {
    info(
        "\n \(ANSI.cyan)✻\(ANSI.reset) \(ANSI.bold)meetrec\(ANSI.reset) \(ANSI.dim)— \(L.tagline)\(ANSI.reset)\n"
    )
    var lastSuccess = true
    appLoop: while terminationRequested == 0 {
        guard let (targetIDs, targetLabel) = pickTargets() else { break }

        let choice =
            options.mic.map { $0 ? MicChoice.yes : MicChoice.no } ?? chooseMic(allowBack: true)
        if choice == .back { continue }
        if choice == .quit { break }
        var includeMic = choice == .yes
        if includeMic && !ensureMicrophonePermission() {
            info(" \(ANSI.yellow)! \(L.Mic.fellBackNoMic)\(ANSI.reset)")
            includeMic = false
        }

        info(
            " \(ANSI.cyan)❯\(ANSI.reset) \(ANSI.bold)\(AudioProcessList.sanitizeForDisplay(targetLabel))\(ANSI.reset)\(includeMic ? " \(ANSI.dim)+ mic\(ANSI.reset)" : "")"
        )
        let result = runRecording(
            targetIDs: targetIDs, label: targetLabel, includeMic: includeMic,
            options: options, outputDirectory: outputDirectory,
            stdinIsTTY: stdinIsTTY, stdoutIsTTY: stdoutIsTTY, returnToMenu: true)
        lastSuccess = result.success
        if result.next == .quit { break }
    }
    shutdown(lastSuccess ? 0 : 1)
} else {
    let targetIDs: [AudioObjectID]?
    let targetLabel: String
    if options.systemWide {
        targetIDs = nil
        targetLabel = "system"
    } else {
        let resolved = resolveByName(options.appQuery ?? "")
        targetIDs = resolved.0
        targetLabel = resolved.1
    }

    var includeMic: Bool
    if let flag = options.mic {
        includeMic = flag
    } else if stdinIsTTY && stdoutIsTTY {
        let choice = chooseMic(allowBack: false)
        if choice == .quit { shutdown(0) }
        includeMic = choice == .yes
    } else {
        // No-interactivo sin flag: micrófono apagado por defecto (privacidad).
        includeMic = false
        fputs(" \(L.Mic.fellBackNoMic)\n", stderr)
    }
    if includeMic && !ensureMicrophonePermission() {
        if options.mic == true { shutdown(1) }
        info(" \(ANSI.yellow)! \(L.Mic.fellBackNoMic)\(ANSI.reset)")
        includeMic = false
    }

    var lastSuccess = false
    while terminationRequested == 0 {
        let result = runRecording(
            targetIDs: targetIDs, label: targetLabel, includeMic: includeMic,
            options: options, outputDirectory: outputDirectory,
            stdinIsTTY: stdinIsTTY, stdoutIsTTY: stdoutIsTTY, returnToMenu: false)
        lastSuccess = result.success
        if result.next == .quit { break }
    }
    shutdown(lastSuccess ? 0 : 1)
}
