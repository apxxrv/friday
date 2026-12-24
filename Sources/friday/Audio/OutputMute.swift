import AudioToolbox
import CoreAudio
import Foundation
import os

private let log = Logger(subsystem: "com.friday.app", category: "mute")

/// Silences the speakers while Fn is held, so media playing on the Mac does not leak into the mic.
/// Puts back only what it changed, and leaves it alone when the user changed it during the hold.
@MainActor
final class OutputMute {
    /// What was changed. Kept on disk while the speakers are silenced, so a crash cannot leave them that way.
    struct Change: Codable {
        enum Kind: String, Codable { case mute, volume }
        /// The device's UID: its numeric ID may belong to another device after a restart.
        var device: String
        var kind: Kind
        /// The volume to put back, for `.volume`.
        var volume: Float32
    }

    static let defaultsKey = "muteWhileDictating"

    /// The `muteWhileDictating` default, on unless set; FRIDAY_MUTE_WHILE_DICTATING=0 or 1 overrides it.
    static var enabled: Bool {
        switch ProcessInfo.processInfo.environment["FRIDAY_MUTE_WHILE_DICTATING"] {
        case "0": false
        case "1": true
        default: UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
        }
    }

    private let marker = AppFiles.directory.appendingPathComponent("output-mute.json")
    private var active: (device: AudioDeviceID, change: Change)?

    func engage() {
        guard active == nil, let device = OutputHAL.defaultOutput(), let uid = OutputHAL.uid(device) else { return }
        let change: Change
        if OutputHAL.canSet(device, kAudioDevicePropertyMute) {
            guard OutputHAL.mute(device) == false else { return }
            change = Change(device: uid, kind: .mute, volume: 0)
        } else if OutputHAL.canSet(device, OutputHAL.virtualMainVolume), let volume = OutputHAL.volume(device) {
            guard volume > OutputHAL.silent else { return }
            change = Change(device: uid, kind: .volume, volume: volume)
        } else {
            log.info("output mute unsupported")
            return
        }
        // The marker goes first, so a crash right after the change still finds it.
        guard save(change) else { return }
        let applied = change.kind == .mute ? OutputHAL.setMute(device, true) : OutputHAL.setVolume(device, 0)
        guard applied else {
            removeMarker()
            log.info("output mute failed: \(change.kind.rawValue, privacy: .public)")
            return
        }
        active = (device, change)
    }

    /// Restores right away; transcription does not need the speakers silent.
    func release() {
        guard let active else { return }
        self.active = nil
        Self.restore(active.change, on: active.device)
        removeMarker()
    }

    /// At launch: undoes a change that a crash left in place.
    func recover() {
        guard FileManager.default.fileExists(atPath: marker.path) else { return }
        if let data = try? Data(contentsOf: marker), let change = try? JSONDecoder().decode(Change.self, from: data),
           let device = OutputHAL.device(uid: change.device) {
            Self.restore(change, on: device)
        }
        removeMarker()
    }

    private static func restore(_ change: Change, on device: AudioDeviceID) {
        let untouched = switch change.kind {
        case .mute: OutputHAL.mute(device) == true
        case .volume: OutputHAL.volume(device).map { $0 <= OutputHAL.silent } ?? false
        }
        guard untouched else {
            log.info("output restore skipped: changed during hold")
            return
        }
        let restored = change.kind == .mute ? OutputHAL.setMute(device, false) : OutputHAL.setVolume(device, change.volume)
        if !restored { log.info("output restore failed: \(change.kind.rawValue, privacy: .public)") }
    }

    private func save(_ change: Change) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            guard fm.createFile(atPath: marker.path, contents: try JSONEncoder().encode(change),
                                attributes: [.posixPermissions: 0o600]) else { return false }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
            return true
        } catch {
            return false
        }
    }

    private func removeMarker() { try? FileManager.default.removeItem(at: marker) }
}

// MARK: - HAL (output scope, main element)

private enum OutputHAL {
    /// At or below this a volume counts as silent.
    static let silent: Float32 = 0.001
    /// The volume the menu bar shows; the HAL serves it even for devices with only per-channel volume.
    static let virtualMainVolume = kAudioHardwareServiceDeviceProperty_VirtualMainVolume

    static func defaultOutput() -> AudioDeviceID? {
        var id = AudioDeviceID(0)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
              id != kAudioObjectUnknown else { return nil }
        return id
    }

    static func uid(_ device: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr, let uid else { return nil }
        return uid.takeRetainedValue() as String
    }

    static func device(uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var cfUID = uid as CFString
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &cfUID) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       UInt32(MemoryLayout<CFString>.size), $0, &size, &id)
        }
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    static func canSet(_ device: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> Bool {
        var address = output(selector)
        var settable = DarwinBoolean(false)
        return AudioObjectHasProperty(device, &address)
            && AudioObjectIsPropertySettable(device, &address, &settable) == noErr && settable.boolValue
    }

    static func mute(_ device: AudioDeviceID) -> Bool? {
        var address = output(kAudioDevicePropertyMute)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value != 0
    }

    static func setMute(_ device: AudioDeviceID, _ muted: Bool) -> Bool {
        var address = output(kAudioDevicePropertyMute)
        var value: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    static func volume(_ device: AudioDeviceID) -> Float32? {
        var address = output(virtualMainVolume)
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectHasProperty(device, &address),
              AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    static func setVolume(_ device: AudioDeviceID, _ volume: Float32) -> Bool {
        var address = output(virtualMainVolume)
        var value = volume
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr
    }

    private static func output(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput,
                                   mElement: kAudioObjectPropertyElementMain)
    }
}
