import CoreAudio
import Foundation

struct AudioError: LocalizedError {
    let what: String
    let status: OSStatus
    var errorDescription: String? { "\(what) (error \(status))" }
}

func check(_ status: OSStatus, _ what: String) throws {
    if status != noErr { throw AudioError(what: what, status: status) }
}

struct OutputDevice: Identifiable, Hashable {
    let id: String  // persistent UID
    let name: String
    let isBluetooth: Bool
}

extension AudioObjectID {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    func address(_ selector: AudioObjectPropertySelector,
                 _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    func get<T>(_ selector: AudioObjectPropertySelector, _ initial: T,
                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T? {
        var addr = address(selector, scope), value = initial, size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(self, &addr, 0, nil, &size, $0)
        }
        return status == noErr ? value : nil
    }

    func getString(_ selector: AudioObjectPropertySelector) -> String? {
        guard let s: Unmanaged<CFString>? = get(selector, nil) else { return nil }
        return s?.takeRetainedValue() as String?
    }

    func getIDs(_ selector: AudioObjectPropertySelector,
                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var addr = address(selector, scope), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(self, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(self, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    var sampleRate: Double { self.get(kAudioDevicePropertyNominalSampleRate, Double(0)) ?? 0 }

    /// Delay the device admits to, in seconds. Bluetooth speakers often under-report it.
    var reportedLatency: Double {
        let out = kAudioObjectPropertyScopeOutput
        let device = get(kAudioDevicePropertyLatency, UInt32(0), scope: out) ?? 0
        let stream = getIDs(kAudioDevicePropertyStreams, scope: out).first?
            .get(kAudioStreamPropertyLatency, UInt32(0)) ?? 0
        return sampleRate > 0 ? Swift.min(Double(device + stream) / sampleRate, 2) : 0
    }

    /// How far ahead of the speaker the device asks for audio, in seconds.
    var bufferLead: Double {
        let frames = get(kAudioDevicePropertyBufferFrameSize, UInt32(512)) ?? 512
        let safety = get(kAudioDevicePropertySafetyOffset, UInt32(0), scope: kAudioObjectPropertyScopeOutput) ?? 0
        return sampleRate > 0 ? Double(2 * frames + safety) / sampleRate : 0
    }

    static func device(uid: String) -> AudioObjectID? {
        system.getIDs(kAudioHardwarePropertyDevices).first { $0.getString(kAudioDevicePropertyDeviceUID) == uid }
    }

    static var defaultOutput: AudioObjectID? {
        return system.get(kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0)).flatMap { $0 == 0 ? nil : $0 }
    }
}

/// Whether any app other than this one has audio output running.
func anotherAppIsPlaying() -> Bool {
    AudioObjectID.system.getIDs(kAudioHardwarePropertyProcessObjectList).contains {
        $0.get(kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1
            && $0.get(kAudioProcessPropertyPID, pid_t(0)) != getpid()
    }
}

func listOutputDevices() -> [OutputDevice] {
    AudioObjectID.system.getIDs(kAudioHardwarePropertyDevices).compactMap { id in
        guard !id.getIDs(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput).isEmpty,
              let uid = id.getString(kAudioDevicePropertyDeviceUID),
              let name = id.getString(kAudioObjectPropertyName) else { return nil }
        let transport = id.get(kAudioDevicePropertyTransportType, UInt32(0)) ?? 0
        // Multi-output devices would feed the same speakers twice.
        guard transport != kAudioDeviceTransportTypeAggregate else { return nil }
        return OutputDevice(id: uid, name: name, isBluetooth: transport == kAudioDeviceTransportTypeBluetooth)
    }
}
