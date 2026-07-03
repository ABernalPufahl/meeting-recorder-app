import Darwin
import Foundation

// Modo raw, lectura de teclas (flechas incluidas), menús navegables y
// render del estado de grabación. Estética sobria: sin emojis, marcadores
// tipo ❯ / ✓ / ● y texto atenuado para lo secundario.

enum ANSI {
    // false cuando stdout no es una terminal: toda la salida queda en texto plano.
    static var enabled = true

    static var reset: String { enabled ? "\u{1B}[0m" : "" }
    static var dim: String { enabled ? "\u{1B}[2m" : "" }
    static var bold: String { enabled ? "\u{1B}[1m" : "" }
    static var green: String { enabled ? "\u{1B}[32m" : "" }
    static var yellow: String { enabled ? "\u{1B}[33m" : "" }
    static var red: String { enabled ? "\u{1B}[31m" : "" }
    static var cyan: String { enabled ? "\u{1B}[36m" : "" }
    static var hideCursor: String { enabled ? "\u{1B}[?25l" : "" }
    static var showCursor: String { enabled ? "\u{1B}[?25h" : "" }
    static var clearLine: String { enabled ? "\u{1B}[2K" : "" }
    static var autowrapOff: String { enabled ? "\u{1B}[?7l" : "" }
    static var autowrapOn: String { enabled ? "\u{1B}[?7h" : "" }

    static func up(_ lines: Int) -> String { enabled ? "\u{1B}[\(lines)A" : "" }
}

// Recorta una línea al ancho visible de la terminal contando las secuencias
// de escape como ancho cero, para que nunca haya wrap (el repintado con
// cursor-arriba se rompería). Si corta, cierra con reset para no dejar un
// color abierto.
func fitToWidth(_ line: String, columns: Int) -> String {
    let limit = max(8, columns - 1)
    var visible = 0
    var result = String.UnicodeScalarView()
    var scalars = line.unicodeScalars[...]
    var truncated = false

    while let scalar = scalars.first {
        scalars = scalars.dropFirst()
        if scalar.value == 0x1B {
            result.append(scalar)
            if let next = scalars.first {
                result.append(next)
                scalars = scalars.dropFirst()
                if next == "[" {
                    while let inner = scalars.first {
                        result.append(inner)
                        scalars = scalars.dropFirst()
                        if (0x40...0x7E).contains(inner.value) { break }
                    }
                }
            }
            continue
        }
        if visible >= limit {
            truncated = true
            break
        }
        result.append(scalar)
        visible += 1
    }
    return String(result) + (truncated ? ANSI.reset + "…" : "")
}

final class TerminalRawMode {
    private var original = termios()
    private(set) var active = false

    func enable() {
        guard isatty(STDIN_FILENO) == 1, !active else { return }
        tcgetattr(STDIN_FILENO, &original)
        var raw = original
        // Sin eco ni modo línea; ISIG queda activo para que Ctrl-C siga
        // llegando como señal (el manejador la convierte en cierre limpio).
        raw.c_lflag &= ~tcflag_t(ECHO | ICANON)
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw)
        active = true
        // Copia para el manejador de señales de emergencia (main.swift).
        gOriginalTermios = original
        gRawModeActive = 1
    }

    func restore() {
        guard active else { return }
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &original)
        active = false
        gRawModeActive = 0
    }
}

func terminalColumns() -> Int {
    var size = winsize()
    if ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0, size.ws_col > 0 {
        return Int(size.ws_col)
    }
    return 80
}

// MARK: - Teclado

enum TerminalKey: Equatable {
    case up, down, enter, space, escape
    case character(Character)
    case timeout
    case interrupted  // señal recibida o stdin cerrado
}

// Devuelve nil por timeout, -1 si hay señal/EOF, o el byte leído.
private func readByte(timeoutMs: Int32) -> Int? {
    var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    let ready = poll(&descriptor, 1, timeoutMs)
    if ready < 0 { return -1 }
    if ready == 0 { return nil }
    var byte: UInt8 = 0
    let count = read(STDIN_FILENO, &byte, 1)
    if count <= 0 { return -1 }
    return Int(byte)
}

// timeoutMs < 0 → esperar indefinidamente.
func readKey(timeoutMs: Int32) -> TerminalKey {
    guard let first = readByte(timeoutMs: timeoutMs) else { return .timeout }
    if first < 0 { return .interrupted }
    switch first {
    case 0x1B:
        // ¿Flecha (ESC [ A/B) o ESC suelto?
        guard let second = readByte(timeoutMs: 25) else { return .escape }
        if second < 0 { return .escape }
        guard second == Int(UInt8(ascii: "[")) else { return .escape }
        guard let third = readByte(timeoutMs: 25), third >= 0 else { return .escape }
        switch third {
        case Int(UInt8(ascii: "A")): return .up
        case Int(UInt8(ascii: "B")): return .down
        default: return .timeout
        }
    case 0x0A, 0x0D:
        return .enter
    case 0x20:
        return .space
    case 0x04:
        return .interrupted  // Ctrl-D
    default:
        if first >= 0x21 && first < 0x7F {
            return .character(Character(UnicodeScalar(UInt8(first))))
        }
        return .timeout
    }
}

// MARK: - Menú re-pintable

final class MenuScreen {
    private var renderedLines = 0
    private var cursorHidden = false

    func render(_ lines: [String]) {
        if !cursorHidden {
            fputs(ANSI.hideCursor, stdout)
            cursorHidden = true
        }
        let columns = terminalColumns()
        var output = renderedLines > 0 ? ANSI.up(renderedLines) : ""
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

func meterBar(db: Float, width: Int) -> String {
    let clamped = max(-60, min(0, db))
    let filled = Int(((clamped + 60) / 60 * Float(width)).rounded())
    var bar = ""
    var currentColor = ""
    for index in 0..<width {
        let segmentDB = Float(index) / Float(width) * 60 - 60
        let color: String
        if segmentDB < -12 {
            color = ANSI.green
        } else if segmentDB < -6 {
            color = ANSI.yellow
        } else {
            color = ANSI.red
        }
        if color != currentColor {
            bar += color
            currentColor = color
        }
        bar += index < filled ? "█" : "░"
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

    init(label: String, includeMic: Bool, isTTY: Bool) {
        self.label = label
        self.includeMic = includeMic
        self.isTTY = isTTY
    }

    // Una línea plana cada ~30 s (para logs/pipes).
    private func renderPlain(_ status: RecorderStatus) {
        guard Date().timeIntervalSince(lastPlainRender) >= 30 else { return }
        lastPlainRender = Date()
        var line =
            "\(status.paused ? "pausado" : "grabando") \(formatDuration(status.seconds)) · \(formatBytes(status.totalBytes)) · \(status.currentFile?.lastPathComponent ?? "—")"
        if let warning = status.warning { line += " · AVISO: \(warning)" }
        if let error = status.errorMessage { line += " · ERROR: \(error)" }
        print(line)
        fflush(stdout)
    }

    func render(_ status: RecorderStatus) {
        guard isTTY else {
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
            ? "\(ANSI.yellow)‖ pausado \(ANSI.reset)"
            : "\(ANSI.red)●\(ANSI.reset) grabando"
        lines.append(" \(state)  \(ANSI.bold)\(label)\(ANSI.reset)")
        let fileName = status.currentFile?.lastPathComponent ?? "—"
        let partSuffix = status.partIndex > 1 ? " · parte \(status.partIndex)" : ""
        lines.append(
            "   \(ANSI.dim)\(fileName)\(partSuffix) · \(String(format: "%.1f", Double(status.sampleRate) / 1000)) kHz · estéreo · 24-bit\(ANSI.reset)"
        )
        lines.append("")
        lines.append(
            "   APP \(meterBar(db: decibels(smoothedAppRMS), width: barWidth)) \(formatDB(decibels(smoothedAppRMS)))  \(ANSI.dim)pico \(formatDB(decibels(appPeakHold)))\(ANSI.reset)"
        )
        if includeMic {
            lines.append(
                "   MIC \(meterBar(db: decibels(smoothedMicRMS), width: barWidth)) \(formatDB(decibels(smoothedMicRMS)))  \(ANSI.dim)pico \(formatDB(decibels(micPeakHold)))\(ANSI.reset)"
            )
        }
        lines.append("")
        var statsLine = "   \(formatDuration(status.seconds)) · \(formatBytes(status.totalBytes))"
        if status.clippedSamples > 0 {
            statsLine += " · \(ANSI.red)clips \(status.clippedSamples)\(ANSI.reset)"
        }
        statsLine += "   \(ANSI.dim)espacio pausa · q terminar\(ANSI.reset)"
        lines.append(statsLine)
        if let warning = status.warning {
            lines.append("   \(ANSI.yellow)! \(warning)\(ANSI.reset)")
        } else if let error = status.errorMessage {
            lines.append("   \(ANSI.red)✗ \(error)\(ANSI.reset)")
        } else {
            lines.append("")
        }

        var output = renderedLines > 0 ? ANSI.up(renderedLines) : ""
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
