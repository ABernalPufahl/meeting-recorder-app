import CoreAudio
import Foundation

// Helpers finos sobre la API C de Core Audio (AudioObjectGetPropertyData y cía.)

struct CoreAudioError: Error, CustomStringConvertible {
    let status: OSStatus
    let operation: String

    var description: String {
        if let code = fourCCString(UInt32(bitPattern: status)) {
            return "\(operation) — OSStatus \(status) ('\(code)')"
        }
        return "\(operation) — OSStatus \(status)"
    }
}

func fourCCString(_ value: UInt32) -> String? {
    let bytes = [
        UInt8((value >> 24) & 0xFF),
        UInt8((value >> 16) & 0xFF),
        UInt8((value >> 8) & 0xFF),
        UInt8(value & 0xFF),
    ]
    guard bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return nil }
    return String(bytes: bytes, encoding: .ascii)
}

func caCheck(_ status: OSStatus, _ operation: String) throws {
    guard status == noErr else {
        throw CoreAudioError(status: status, operation: operation)
    }
}

func caAddress(
    _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: scope,
        mElement: kAudioObjectPropertyElementMain
    )
}

func caGet<T>(
    _ objectID: AudioObjectID,
    _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
    initial: T
) throws -> T {
    var address = caAddress(selector, scope: scope)
    var size = UInt32(MemoryLayout<T>.size)
    var value = initial
    let status = withUnsafeMutablePointer(to: &value) {
        AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, $0)
    }
    try caCheck(status, "leer '\(fourCCString(selector) ?? String(selector))'")
    return value
}

func caGetArray<T>(
    _ objectID: AudioObjectID,
    _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
    filling element: T
) throws -> [T] {
    var address = caAddress(selector, scope: scope)
    var size: UInt32 = 0
    try caCheck(
        AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &size),
        "leer tamaño de '\(fourCCString(selector) ?? String(selector))'"
    )
    let count = Int(size) / MemoryLayout<T>.stride
    guard count > 0 else { return [] }
    var values = [T](repeating: element, count: count)
    var dataSize = UInt32(count * MemoryLayout<T>.stride)
    let status = values.withUnsafeMutableBytes {
        AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, $0.baseAddress!)
    }
    try caCheck(status, "leer '\(fourCCString(selector) ?? String(selector))'")
    let received = Int(dataSize) / MemoryLayout<T>.stride
    return received < count ? Array(values[0..<received]) : values
}

func caGetString(
    _ objectID: AudioObjectID,
    _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
) throws -> String {
    var address = caAddress(selector, scope: scope)
    var size = UInt32(MemoryLayout<CFString?>.size)
    var value: CFString?
    let status = withUnsafeMutablePointer(to: &value) {
        AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, $0)
    }
    try caCheck(status, "leer texto '\(fourCCString(selector) ?? String(selector))'")
    guard let value else {
        throw CoreAudioError(status: -1, operation: "propiedad de texto vacía")
    }
    return value as String
}

func caSet<T>(
    _ objectID: AudioObjectID,
    _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
    value: T
) throws {
    var address = caAddress(selector, scope: scope)
    var mutable = value
    let status = withUnsafeMutablePointer(to: &mutable) {
        AudioObjectSetPropertyData(objectID, &address, 0, nil, UInt32(MemoryLayout<T>.size), $0)
    }
    try caCheck(status, "escribir '\(fourCCString(selector) ?? String(selector))'")
}

func inputStreamCount(of deviceID: AudioObjectID) -> Int {
    let streams: [AudioStreamID] =
        (try? caGetArray(
            deviceID, kAudioDevicePropertyStreams,
            scope: kAudioObjectPropertyScopeInput, filling: 0
        )) ?? []
    return streams.count
}
