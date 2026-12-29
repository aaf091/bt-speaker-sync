import CoreAudio
import Foundation

/// Decides which speakers to move when one speaker's volume changes.
struct VolumeRules {
    private(set) var level: Float = 0
    private var speakers: [String] = []
    private var ignoreUntil: [String: Double] = [:]

    /// Both speakers start at the lower of their volumes, so nothing gets suddenly louder.
    mutating func start(_ volumes: [String: Float], now: Double) -> [String: Float] {
        speakers = volumes.keys.sorted()
        ignoreUntil = [:]
        level = volumes.values.min() ?? 0
        return move(speakers.filter { abs(volumes[$0]! - level) > 0.012 }, now: now)
    }

    mutating func changed(_ speaker: String, to volume: Float, now: Double) -> [String: Float] {
        // Speakers round the volume and report it back late; that is not someone changing it.
        guard speakers.contains(speaker), now >= ignoreUntil[speaker] ?? 0, abs(volume - level) > 0.012 else { return [:] }
        level = volume
        return move(speakers.filter { $0 != speaker }, now: now)
    }

    /// The volume keys moved an output that is not one of the speakers.
    mutating func nudge(by delta: Float, now: Double) -> [String: Float] {
        level = min(max(level + delta, 0), 1)
        return move(speakers, now: now)
    }

    private mutating func move(_ targets: [String], now: Double) -> [String: Float] {
        for t in targets { ignoreUntil[t] = now + 0.8 }
        return Dictionary(uniqueKeysWithValues: targets.map { ($0, level) })
    }
}

/// Keeps the Mac's volume for each speaker the same, so the volume keys and the speakers'
/// own buttons move both. The balance between them is set in the app.
final class VolumeLink: @unchecked Sendable {
    private struct Watch {
        let device: AudioObjectID; var address: AudioObjectPropertyAddress; let block: AudioObjectPropertyListenerBlock
    }
    private let queue = DispatchQueue(label: "SpeakerSync.volume")
    private var following: Set<String> = []
    private var devices: [String: AudioObjectID] = [:]
    private var watches: [Watch] = []
    private var rules = VolumeRules()
    private var other: (device: AudioObjectID, volume: Float)?  // default output, if not a speaker

    /// Pass the speakers now playing. With fewer than two there is nothing to link.
    func follow(_ uids: Set<String>) {
        queue.async { [self] in
            guard uids != following else { return }
            following = uids
            rebuild()
        }
    }

    func defaultOutputChanged() { queue.async { [self] in if !devices.isEmpty { rebuild() } } }

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    private func rebuild() {
        for var w in watches { AudioObjectRemovePropertyListenerBlock(w.device, &w.address, queue, w.block) }
        (watches, devices, other) = ([], [:], nil)
        guard following.count == 2 else { return }
        var volumes: [String: Float] = [:]
        for uid in following {
            guard let device = AudioObjectID.device(uid: uid), let v = device.outputVolume else { return devices = [:] }
            devices[uid] = device
            volumes[uid] = v
        }
        apply(rules.start(volumes, now: now))
        for (uid, device) in devices {
            watch(device, kAudioDevicePropertyVolumeScalar) { [weak self] in
                guard let self, let v = device.outputVolume else { return }
                apply(rules.changed(uid, to: v, now: now))
            }
            watch(device, kAudioDevicePropertyMute) { [weak self] in
                guard let self, let muted = device.outputMuted else { return }
                for d in devices.values where d != device && d.outputMuted != muted { d.outputMuted = muted }
            }
        }
        if let out = AudioObjectID.defaultOutput, !devices.values.contains(out), let v = out.outputVolume {
            other = (out, v)
            watch(out, kAudioDevicePropertyVolumeScalar) { [weak self] in
                guard let self, let last = other, let v = out.outputVolume, v != last.volume else { return }
                other = (out, v)
                apply(rules.nudge(by: v - last.volume, now: now))
            }
        }
    }

    private func apply(_ changes: [String: Float]) {
        for (uid, v) in changes { devices[uid]?.outputVolume = v }
    }

    private func watch(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector, _ changed: @escaping () -> Void) {
        for element in device.volumeElements {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
            guard AudioObjectHasProperty(device, &address) else { continue }
            let block: AudioObjectPropertyListenerBlock = { _, _ in changed() }
            if AudioObjectAddPropertyListenerBlock(device, &address, queue, block) == noErr {
                watches.append(Watch(device: device, address: address, block: block))
            }
        }
    }
}

extension AudioObjectID {
    fileprivate var volumeElements: [AudioObjectPropertyElement] { [kAudioObjectPropertyElementMain, 1, 2] }

    private func read<T>(_ selector: AudioObjectPropertySelector, _ initial: T) -> T? {
        for element in volumeElements {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
            var value = initial, size = UInt32(MemoryLayout<T>.size)
            if AudioObjectHasProperty(self, &address),
               AudioObjectGetPropertyData(self, &address, 0, nil, &size, &value) == noErr { return value }
        }
        return nil
    }

    private func write<T>(_ selector: AudioObjectPropertySelector, _ value: T) {
        for element in volumeElements {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
            var value = value, settable = DarwinBoolean(false)
            guard AudioObjectHasProperty(self, &address),
                  AudioObjectIsPropertySettable(self, &address, &settable) == noErr, settable.boolValue else { continue }
            AudioObjectSetPropertyData(self, &address, 0, nil, UInt32(MemoryLayout<T>.size), &value)
            if element == kAudioObjectPropertyElementMain { return }  // covers both channels
        }
    }

    /// The Mac's own volume for this output, 0 to 1.
    var outputVolume: Float? {
        get { read(kAudioDevicePropertyVolumeScalar, Float(0)) }
        nonmutating set { if let newValue { write(kAudioDevicePropertyVolumeScalar, newValue) } }
    }

    var outputMuted: Bool? {
        get { read(kAudioDevicePropertyMute, UInt32(0)).map { $0 != 0 } }
        nonmutating set { if let newValue { write(kAudioDevicePropertyMute, UInt32(newValue ? 1 : 0)) } }
    }
}
