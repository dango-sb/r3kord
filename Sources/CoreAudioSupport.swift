import AppKit
import CoreAudio
import Foundation

let unknownObject = AudioObjectID(kAudioObjectUnknown)
let systemObject = AudioObjectID(kAudioObjectSystemObject)

struct AudioError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

func caCheck(_ status: OSStatus, _ what: String) throws {
    guard status == noErr else {
        throw AudioError(message: "\(what) (Core Audio error \(status))")
    }
}

/// Small helpers for reading Core Audio object properties.
enum CA {
    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func value<T>(_ object: AudioObjectID,
                         _ selector: AudioObjectPropertySelector,
                         scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                         initial: T) throws -> T {
        var addr = address(selector, scope)
        var size = UInt32(MemoryLayout<T>.size)
        var result = initial
        let status = withUnsafeMutableBytes(of: &result) { raw in
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, raw.baseAddress!)
        }
        try caCheck(status, "Could not read an audio device property")
        return result
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var value: Unmanaged<CFString>? = nil
        let status = AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value)
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func objectList(_ object: AudioObjectID,
                           _ selector: AudioObjectPropertySelector,
                           scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var addr = address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    /// Channel count of each output stream of a device, in stream order.
    static func outputStreamChannels(_ device: AudioObjectID) -> [Int] {
        var addr = address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return [] }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.map { Int($0.mNumberChannels) }
    }
}

struct OutputDevice: Identifiable, Hashable {
    let id: AudioObjectID
    let uid: String
    let name: String
    let streamChannels: [Int]
    var totalChannels: Int { streamChannels.reduce(0, +) }

    static func all() -> [OutputDevice] {
        CA.objectList(systemObject, kAudioHardwarePropertyDevices).compactMap { id in
            let streams = CA.outputStreamChannels(id)
            guard streams.reduce(0, +) > 0,
                  let uid = CA.string(id, kAudioDevicePropertyDeviceUID),
                  let name = CA.string(id, kAudioObjectPropertyName),
                  !uid.hasPrefix("DJSetRecorder") else { return nil }
            return OutputDevice(id: id, uid: uid, name: name, streamChannels: streams)
        }
    }
}

enum AudioSystem {
    /// Core Audio process objects that belong to Rekordbox.
    static func rekordboxProcesses() -> [AudioObjectID] {
        let appPIDs = Set(NSWorkspace.shared.runningApplications.compactMap { app -> pid_t? in
            let bundle = (app.bundleIdentifier ?? "").lowercased()
            let name = (app.localizedName ?? "").lowercased()
            return (bundle.contains("rekordbox") || name.contains("rekordbox")) ? app.processIdentifier : nil
        })
        return CA.objectList(systemObject, kAudioHardwarePropertyProcessObjectList).filter { process in
            let bundle = (CA.string(process, kAudioProcessPropertyBundleID) ?? "").lowercased()
            let pid = (try? CA.value(process, kAudioProcessPropertyPID, initial: pid_t(0))) ?? 0
            return appPIDs.contains(pid) || bundle.contains("rekordbox")
        }
    }

    /// Output devices the given processes are currently playing to.
    static func outputDevices(of processes: [AudioObjectID]) -> [AudioObjectID] {
        processes.flatMap { CA.objectList($0, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput) }
    }

    static func defaultOutputID() -> AudioObjectID? {
        try? CA.value(systemObject, kAudioHardwarePropertyDefaultOutputDevice, initial: unknownObject)
    }
}
