import Darwin
import Foundation

// Modo raw, lectura de teclas (flechas incluidas), menús navegables y
// render del estado de grabación. Estética sobria: sin emojis, marcadores
// tipo ❯ / ✓ / ● y texto atenuado para lo secundario.

enum ANSI {
    // colorEnabled: secuencias SGR (color/negrita/atenuado). Se apagan con
    // NO_COLOR, --no-color, TERM=dumb o cuando stdout no es terminal.
    static var colorEnabled = true
    // controlEnabled: control de cursor/borrado/autowrap. Se apaga cuando
    // stdout no es terminal o TERM=dumb, independientemente del color.
    static var controlEnabled = true

    // SGR (estilo/color)
    static var reset: String { colorEnabled ? "\u{1B}[0m" : "" }
    static var dim: String { colorEnabled ? "\u{1B}[2m" : "" }
    static var bold: String { colorEnabled ? "\u{1B}[1m" : "" }
    static var green: String { colorEnabled ? "\u{1B}[32m" : "" }
    static var yellow: String { colorEnabled ? "\u{1B}[33m" : "" }
    static var red: String { colorEnabled ? "\u{1B}[31m" : "" }
    static var cyan: String { colorEnabled ? "\u{1B}[36m" : "" }

    // Control de terminal
    static var hideCursor: String { controlEnabled ? "\u{1B}[?25l" : "" }
    static var showCursor: String { controlEnabled ? "\u{1B}[?25h" : "" }
    static var clearLine: String { controlEnabled ? "\u{1B}[2K" : "" }
    static var autowrapOff: String { controlEnabled ? "\u{1B}[?7l" : "" }
    static var autowrapOn: String { controlEnabled ? "\u{1B}[?7h" : "" }

    static func up(_ lines: Int) -> String { controlEnabled && lines > 0 ? "\u{1B}[\(lines)A" : "" }

    // Secuencias que apagamos al entrar en raw mode para que un pegado (o el
    // reporte de mouse) no se cuele como pulsaciones de teclas.
    static let disableBracketedPaste = "\u{1B}[?2004l"
    static let enableBracketedPaste = "\u{1B}[?2004h"
    static let disableMouse = "\u{1B}[?1000l\u{1B}[?1006l"
}

// MARK: - Ancho de caracteres (display width)

// Ancho en celdas de terminal de un carácter (grafema). Aproxima wcwidth con
// conciencia de emoji y East-Asian-Wide, suficiente para que el layout no se
// descuadre con nombres de apps en chino/japonés/coreano o con emojis.
func displayWidth(of character: Character) -> Int {
    // Secuencias emoji (ZWJ, presentación emoji, selector de variación 16)
    // se dibujan como una sola celda doble.
    for scalar in character.unicodeScalars {
        if scalar.value == 0x200D || scalar.value == 0xFE0F || scalar.properties.isEmojiPresentation {
            return 2
        }
    }
    guard let first = character.unicodeScalars.first else { return 0 }
    return scalarWidth(first)
}

private func scalarWidth(_ scalar: Unicode.Scalar) -> Int {
    if scalar.value == 0 { return 0 }
    switch scalar.properties.generalCategory {
    case .nonspacingMark, .enclosingMark, .format:
        return 0
    default:
        break
    }
    return isWideEastAsian(scalar) ? 2 : 1
}

private func isWideEastAsian(_ scalar: Unicode.Scalar) -> Bool {
    let value = scalar.value
    switch value {
    case 0x1100...0x115F,  // Hangul Jamo
        0x2E80...0x303E,  // CJK radicals, Kangxi, símbolos CJK
        0x3041...0x33FF,  // Hiragana, Katakana, CJK symbols
        0x3400...0x4DBF,  // CJK Ext A
        0x4E00...0x9FFF,  // CJK Unified
        0xA000...0xA4CF,  // Yi
        0xAC00...0xD7A3,  // Hangul Syllables
        0xF900...0xFAFF,  // CJK Compatibility
        0xFE30...0xFE4F,  // CJK Compatibility Forms
        0xFF00...0xFF60,  // Fullwidth forms
        0xFFE0...0xFFE6,  // Fullwidth signs
        0x1F300...0x1FAFF,  // Emoji / símbolos
        0x20000...0x3FFFD:  // CJK Ext B+
        return true
    default:
        return false
    }
}

// Recorta una línea al ancho visible de la terminal contando las secuencias
// de escape como ancho cero y los caracteres anchos como dos celdas, para que
// nunca haya wrap (el repintado con cursor-arriba se rompería). Corta solo en
// límites de grafema y reserva una celda para la elipsis.
func fitToWidth(_ line: String, columns: Int) -> String {
    let hardLimit = max(8, columns - 1)
    var visible = 0
    var result = ""
    let characters = Array(line)
    var index = 0
    var truncated = false

    while index < characters.count {
        let character = characters[index]
        if character == "\u{1B}" {
            // Copiar la secuencia de escape entera (ancho cero). CSI: ESC [ … final.
            result.append(character)
            index += 1
            if index < characters.count {
                let next = characters[index]
                result.append(next)
                index += 1
                if next == "[" {
                    while index < characters.count {
                        let inner = characters[index]
                        result.append(inner)
                        index += 1
                        if let scalar = inner.unicodeScalars.first,
                            (0x40...0x7E).contains(scalar.value)
                        {
                            break
                        }
                    }
                }
            }
            continue
        }
        let width = displayWidth(of: character)
        // Reservar una celda para la elipsis si esto va a cortar.
        if visible + width > hardLimit {
            truncated = true
            break
        }
        result.append(character)
        visible += width
        index += 1
    }
    return result + (truncated ? ANSI.reset + "…" : "")
}

final class TerminalRawMode {
    private var original = termios()
    private(set) var active = false

    func enable() {
        guard isatty(STDIN_FILENO) == 1, !active else { return }
        tcgetattr(STDIN_FILENO, &original)
        var raw = original
        // Sin eco ni modo línea; sin IEXTEN (Ctrl-V/Ctrl-O) ni IXON/IXOFF
        // (Ctrl-S/Ctrl-Q congelarían la salida). ISIG queda activo para que
        // Ctrl-C siga llegando como señal. NO tocamos c_oflag (OPOST): el
        // render usa "\n" y necesita la traducción a CR-LF del driver.
        raw.c_lflag &= ~tcflag_t(ECHO | ICANON | IEXTEN)
        raw.c_iflag &= ~tcflag_t(IXON | IXOFF)
        // En no-canónico, VMIN/VTIME comparten slot con VEOF/VEOL: fijarlos
        // explícitamente (1 byte, sin timer) en vez de heredar basura.
        raw.c_cc.16 = 1  // VMIN
        raw.c_cc.17 = 0  // VTIME
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw)
        active = true
        // Apagar bracketed paste y reporte de mouse: sin esto, pegar texto se
        // interpretaría como teclas (una 'q' pegada cortaría la grabación).
        fputs(ANSI.disableBracketedPaste + ANSI.disableMouse, stdout)
        fflush(stdout)
        // Copia para el manejador de señales de emergencia (main.swift).
        gOriginalTermios = original
        gRawModeActive = 1
    }

    func restore() {
        guard active else { return }
        fputs(ANSI.enableBracketedPaste, stdout)
        fflush(stdout)
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &original)
        active = false
        gRawModeActive = 0
    }

    // Tras un SIGTSTP (Ctrl-Z), el handler devolvió la tty a modo cocido para
    // que el shell suspendido funcione; al reanudar (SIGCONT) hay que volver a
    // aplicar el modo raw. active sigue en true, así que enable() no serviría.
    func reapply() {
        guard active else { return }
        var raw = original
        raw.c_lflag &= ~tcflag_t(ECHO | ICANON | IEXTEN)
        raw.c_iflag &= ~tcflag_t(IXON | IXOFF)
        raw.c_cc.16 = 1  // VMIN
        raw.c_cc.17 = 0  // VTIME
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw)
        fputs(ANSI.disableBracketedPaste + ANSI.disableMouse, stdout)
        fflush(stdout)
        gRawModeActive = 1
    }
}

func terminalColumns() -> Int {
    terminalSize().columns
}

func terminalSize() -> (columns: Int, rows: Int) {
    var size = winsize()
    if ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0 {
        let columns = size.ws_col > 0 ? Int(size.ws_col) : 80
        let rows = size.ws_row > 0 ? Int(size.ws_row) : 24
        return (columns, rows)
    }
    return (80, 24)
}

// MARK: - Teclado

enum TerminalKey: Equatable {
    case up, down, enter, space, escape
    case character(Character)
    case timeout
    case interrupted  // señal recibida (poll/read interrumpido por EINTR)
    case eof  // stdin cerrado
}

private enum ByteRead {
    case byte(UInt8)
    case timeout
    case signal  // EINTR: llegó una señal, no es fin de stdin
    case eof  // EOF o error de lectura
}

// timeoutMs < 0 → esperar indefinidamente.
private func readByte(timeoutMs: Int32) -> ByteRead {
    var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    let ready = poll(&descriptor, 1, timeoutMs)
    if ready < 0 { return errno == EINTR ? .signal : .eof }
    if ready == 0 { return .timeout }
    var byte: UInt8 = 0
    let count = read(STDIN_FILENO, &byte, 1)
    if count == 1 { return .byte(byte) }
    if count < 0 && errno == EINTR { return .signal }
    return .eof  // count == 0 (EOF) o error
}

func readKey(timeoutMs: Int32) -> TerminalKey {
    switch readByte(timeoutMs: timeoutMs) {
    case .timeout: return .timeout
    case .signal: return .interrupted
    case .eof: return .eof
    case .byte(let first):
        return classify(first)
    }
}

private func classify(_ first: UInt8) -> TerminalKey {
    switch first {
    case 0x1B:
        // ¿Flecha (ESC [ A/B), o alguna otra secuencia CSI que hay que
        // consumir entera para no dejar bytes sueltos (Delete, F-keys…)?
        guard case .byte(let second) = readByte(timeoutMs: 25) else { return .escape }
        guard second == UInt8(ascii: "[") else { return .escape }
        var final: UInt8 = 0
        // Consumir hasta el byte final de la CSI (0x40–0x7E).
        while true {
            guard case .byte(let byte) = readByte(timeoutMs: 25) else { break }
            final = byte
            if (0x40...0x7E).contains(byte) { break }
        }
        switch final {
        case UInt8(ascii: "A"): return .up
        case UInt8(ascii: "B"): return .down
        default: return .timeout
        }
    case 0x0A, 0x0D:
        return .enter
    case 0x20:
        return .space
    case 0x04:
        return .eof  // Ctrl-D
    default:
        if first >= 0x21 && first < 0x7F {
            return .character(Character(UnicodeScalar(first)))
        }
        return .timeout
    }
}

// MARK: - Menú re-pintable

final class MenuScreen {
    private var renderedLines = 0
    private var cursorHidden = false

    func render(_ lines: [String]) {
        if !cursorHidden && !gPlainMode {
            fputs(ANSI.hideCursor, stdout)
            cursorHidden = true
        }
        let columns = terminalColumns()
        var output = ANSI.up(renderedLines)
        for line in lines {
            output += ANSI.clearLine + fitToWidth(line, columns: columns) + "\n"
        }
        if lines.count < renderedLines {
            let extra = renderedLines - lines.count
            for _ in 0..<extra { output += ANSI.clearLine + "\n" }
            output += ANSI.up(extra)
        }
        fputs(output, stdout)
        fflush(stdout)
        renderedLines = lines.count
    }

    // Borra el menú de la pantalla (deja el cursor donde empezaba el bloque),
    // para reemplazarlo por una línea compacta con lo elegido.
    func finish(clearing: Bool = true) {
        if clearing && renderedLines > 0 {
            var output = ANSI.up(renderedLines)
            for _ in 0..<renderedLines { output += ANSI.clearLine + "\n" }
            output += ANSI.up(renderedLines)
            fputs(output, stdout)
        }
        if cursorHidden {
            fputs(ANSI.showCursor, stdout)
            cursorHidden = false
        }
        fflush(stdout)
        renderedLines = 0
    }
}

// MARK: - Formato

func decibels(_ linear: Float) -> Float {
    guard linear > 0 else { return -99 }
    return max(-99, 20 * log10(linear))
}

// Glifos de relleno por zona: forman una rampa de densidad ░<▒<▓<█ que se lee
// como intensidad aunque el color esté apagado (NO_COLOR / daltonismo).
func meterBar(db: Float, width: Int) -> String {
    let clamped = max(-60, min(0, db))
    let filled = Int(((clamped + 60) / 60 * Float(width)).rounded())
    var bar = ""
    var currentColor = ""
    for index in 0..<width {
        let segmentDB = Float(index) / Float(width) * 60 - 60
        let color: String
        let glyph: Character
        if segmentDB < -12 {
            color = ANSI.green
            glyph = "▒"
        } else if segmentDB < -6 {
            color = ANSI.yellow
            glyph = "▓"
        } else {
            color = ANSI.red
            glyph = "█"
        }
        if color != currentColor {
            bar += color
            currentColor = color
        }
        bar += index < filled ? String(glyph) : "░"
    }
    return bar + ANSI.reset
}

func formatDB(_ db: Float) -> String {
    db <= -99 ? "  -∞ dB" : String(format: "%5.1f dB", db)
}

func formatDuration(_ seconds: Double) -> String {
    let total = Int(seconds)
    return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
}

func formatBytes(_ bytes: UInt64) -> String {
    if bytes >= 1_000_000_000 {
        return String(format: "%.2f GB", Double(bytes) / 1_000_000_000)
    }
    return String(format: "%.1f MB", Double(bytes) / 1_000_000)
}

// MARK: - Pantalla de grabación

final class StatusRenderer {
    private var renderedLines = 0
    private var smoothedAppRMS: Float = 0
    private var smoothedMicRMS: Float = 0
    private var appPeakHold: Float = 0
    private var micPeakHold: Float = 0
    private var screenClaimed = false
    private var lastPlainRender = Date.distantPast

    let label: String
    let includeMic: Bool
    let isTTY: Bool
    let secondsLimit: Double?

    init(label: String, includeMic: Bool, isTTY: Bool, secondsLimit: Double? = nil) {
        self.label = label
        self.includeMic = includeMic
        self.isTTY = isTTY
        self.secondsLimit = secondsLimit
    }

    private var usePlain: Bool { !isTTY || gPlainMode }

    // Una línea plana cada ~30 s (para logs/pipes/lectores de pantalla).
    private func renderPlain(_ status: RecorderStatus) {
        guard Date().timeIntervalSince(lastPlainRender) >= 30 else { return }
        lastPlainRender = Date()
        var line = L.Plain.line(
            state: status.paused ? L.Recording.paused : L.Recording.recording,
            elapsed: formatDuration(status.seconds),
            size: formatBytes(status.totalBytes),
            file: status.currentFile?.lastPathComponent ?? "—")
        if let warning = status.warning { line += " · \(L.Plain.warning): \(warning)" }
        if let error = status.errorMessage { line += " · \(L.Plain.error): \(error)" }
        print(line)
        fflush(stdout)
    }

    func render(_ status: RecorderStatus) {
        guard !usePlain else {
            renderPlain(status)
            return
        }
        if !screenClaimed {
            fputs(ANSI.hideCursor + ANSI.autowrapOff, stdout)
            screenClaimed = true
        }

        smoothedAppRMS = max(status.meter.appRMS, smoothedAppRMS * 0.82)
        smoothedMicRMS = max(status.meter.micRMS, smoothedMicRMS * 0.82)
        appPeakHold = max(status.meter.appPeak, appPeakHold * 0.995)
        micPeakHold = max(status.meter.micPeak, micPeakHold * 0.995)

        let columns = terminalColumns()
        let barWidth = max(10, min(34, columns - 36))

        var lines: [String] = []
        let state =
            status.paused
            ? "\(ANSI.yellow)‖ \(L.Recording.paused) \(ANSI.reset)"
            : "\(ANSI.red)●\(ANSI.reset) \(L.Recording.recording)"
        lines.append(" \(state)  \(ANSI.bold)\(label)\(ANSI.reset)")
        let fileName = status.currentFile?.lastPathComponent ?? "—"
        let partSuffix = status.partIndex > 1 ? L.Recording.part(status.partIndex) : ""
        let formatText = L.Recording.format(
            sampleRateKHz: String(format: "%.1f", Double(status.sampleRate) / 1000))
        lines.append("   \(ANSI.dim)\(fileName)\(partSuffix) · \(formatText)\(ANSI.reset)")
        lines.append("")
        lines.append(
            "   \(L.Recording.appMeter) \(meterBar(db: decibels(smoothedAppRMS), width: barWidth)) \(formatDB(decibels(smoothedAppRMS)))  \(ANSI.dim)\(L.Recording.peak) \(formatDB(decibels(appPeakHold)))\(ANSI.reset)"
        )
        if includeMic {
            lines.append(
                "   \(L.Recording.micMeter) \(meterBar(db: decibels(smoothedMicRMS), width: barWidth)) \(formatDB(decibels(smoothedMicRMS)))  \(ANSI.dim)\(L.Recording.peak) \(formatDB(decibels(micPeakHold)))\(ANSI.reset)"
            )
        }
        lines.append("")
        let elapsed = formatDuration(status.seconds)
        let timePart =
            secondsLimit.map { L.Recording.remaining(elapsed: elapsed, limit: formatDuration($0)) }
            ?? elapsed
        var statsLine = "   \(timePart) · \(formatBytes(status.totalBytes))"
        if status.clippedSamples > 0 {
            statsLine += " · \(ANSI.red)\(L.Recording.clips(status.clippedSamples))\(ANSI.reset)"
        }
        statsLine += "   \(ANSI.dim)\(L.Recording.controls)\(ANSI.reset)"
        lines.append(statsLine)
        if let warning = status.warning {
            lines.append("   \(ANSI.yellow)! \(warning)\(ANSI.reset)")
        } else if let error = status.errorMessage {
            lines.append("   \(ANSI.red)✗ \(error)\(ANSI.reset)")
        } else {
            lines.append("")
        }

        var output = ANSI.up(renderedLines)
        for line in lines {
            output += ANSI.clearLine + fitToWidth(line, columns: columns) + "\n"
        }
        fputs(output, stdout)
        fflush(stdout)
        renderedLines = lines.count
    }

    func finish() {
        if screenClaimed {
            fputs(ANSI.showCursor + ANSI.autowrapOn, stdout)
            fflush(stdout)
            screenClaimed = false
        }
        renderedLines = 0
    }
}
