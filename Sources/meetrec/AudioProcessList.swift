import AppKit
import CoreAudio
import Darwin
import Foundation

// Enumera los procesos que Core Audio conoce (los que usan o usaron audio).

struct AudioProcess {
    let objectID: AudioObjectID
    let pid: pid_t
    let bundleID: String?
    let name: String
    let isPlayingOutput: Bool
    let isApp: Bool
}

enum AudioProcessList {
    static func fetch(includeAll: Bool) throws -> [AudioProcess] {
        let systemID = AudioObjectID(kAudioObjectSystemObject)
        let objectIDs: [AudioObjectID] = try caGetArray(
            systemID, kAudioHardwarePropertyProcessObjectList, filling: 0
        )
        let myPID = getpid()
        var seenPIDs = Set<pid_t>()
        var processes: [AudioProcess] = []

        for objectID in objectIDs {
            guard let pid = try? caGet(objectID, kAudioProcessPropertyPID, initial: pid_t(0)),
                pid != myPID, pid > 0, !seenPIDs.contains(pid)
            else { continue }
            seenPIDs.insert(pid)

            let bundleID = (try? caGetString(objectID, kAudioProcessPropertyBundleID))
                .map(sanitizeForDisplay)
                .flatMap { $0.isEmpty ? nil : $0 }
            let playing =
                ((try? caGet(objectID, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0)))
                    ?? 0) != 0
            let app = NSRunningApplication(processIdentifier: pid)
            let rawName = app?.localizedName ?? processName(pid: pid) ?? bundleID ?? "pid \(pid)"
            let name = sanitizeForDisplay(rawName)

            processes.append(
                AudioProcess(
                    objectID: objectID,
                    pid: pid,
                    bundleID: bundleID,
                    name: name,
                    isPlayingOutput: playing,
                    isApp: app != nil
                ))
        }

        let visible = includeAll ? processes : processes.filter { $0.isApp || $0.isPlayingOutput }
        return visible.sorted { a, b in
            if a.isPlayingOutput != b.isPlayingOutput { return a.isPlayingOutput }
            if a.isApp != b.isApp { return a.isApp }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    // Los nombres vienen de otros procesos: sin caracteres de control (C0/C1)
    // para que no puedan inyectar secuencias de escape en la terminal.
    static func sanitizeForDisplay(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars
        where scalar.value >= 0x20 && scalar.value != 0x7F && !(0x80...0x9F).contains(scalar.value) {
            scalars.append(scalar)
        }
        return String(scalars)
    }

    static func processName(pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }
}
