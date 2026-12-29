import CoreAudio
import Foundation
import os
import SyncDSP

struct SpeakerSettings: Codable, Equatable {
    var delayMS = 0.0
    var volume = 0.8
    var bass = 0.0
    var treble = 0.0
    var mode = 0  // SSChannelMode
}

struct CoreConfig {
    var running = false
    var speakers: [String: SpeakerSettings] = [:]  // by device UID
    var master = 1.0
    var test = TestSound.none
}

enum TestSound: Equatable {
    case none, click
    /// Rising chirps on `first`, falling ones on the other speaker, at a fixed level
    /// with flat EQ. The user's delays are left out unless `withDelays`.
    case chirps(first: String, gain: Float, withDelays: Bool)
}

struct CoreStatus {
    var levels: [String: Float] = [:]  // speakers currently playing
    var inputLevel: Float = 0
    var capturing = false
    var error: String?
}

/// Owns the system-audio tap and one output per speaker. Everything runs on `queue`,
/// because starting a Bluetooth device can block for seconds.
final class AudioCore: @unchecked Sendable {
    let queue = DispatchQueue(label: "SpeakerSync.audio")

    private final class Capture {
        var tap = AudioObjectID(0), aggregate = AudioObjectID(0)
        var proc: AudioDeviceIOProcID?
        var ring: OpaquePointer?
        var source = ""  // default output and rate it was built for
        func stop() {
            if let proc {
                AudioDeviceStop(aggregate, proc)
                AudioDeviceDestroyIOProcID(aggregate, proc)
            }
            if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate) }
            if tap != 0 { AudioHardwareDestroyProcessTap(tap) }
            (proc, aggregate, tap) = (nil, 0, 0)
        }
        // Lanes hold a reference, so the ring outlives a speaker that is still starting.
        deinit { SSRingDestroy(ring) }
    }

    private final class Lane: @unchecked Sendable {
        enum State { case starting, running, cancelled }
        let device: AudioObjectID, rate: Double, lane: OpaquePointer, capture: Capture
        var proc: AudioDeviceIOProcID?
        var state = State.starting
        var latency = 0.0, lead = 0.0, underruns: UInt32 = 0, jumps: UInt32 = 0
        init(device: AudioObjectID, rate: Double, lane: OpaquePointer, capture: Capture) {
            (self.device, self.rate, self.lane, self.capture) = (device, rate, lane, capture)
        }
        func stop() {
            // Still starting: whoever is waiting for the start cleans up when it returns.
            if state == .starting { state = .cancelled } else { close() }
        }
        func close() {
            guard let proc else { return }
            AudioDeviceStop(device, proc)
            AudioDeviceDestroyIOProcID(device, proc)
            self.proc = nil
        }
        deinit { SSLaneDestroy(lane) }
    }

    private let log = Logger(subsystem: "local.speakersync", category: "playback")
    private var polls = 0
    private var config = CoreConfig()
    private var capture: Capture?
    private var lanes: [String: Lane] = [:]
    private var extraBuffer = 0.0  // grows if dropouts happen
    private var error: String?  // capture problem
    private var failed: [String: String] = [:]  // speakers that would not start

    func apply(_ new: CoreConfig) {
        queue.async { [self] in
            if !config.running && new.running { extraBuffer = 0; failed = [:] }
            failed = failed.filter { new.speakers[$0.key] != nil }
            config = new
            reconcile()
        }
    }

    /// `retry` gives speakers that failed to start another chance.
    func devicesChanged(retry: Bool) {
        queue.async { [self] in
            if retry { failed = [:] }
            reconcile()
        }
    }

    func shutdown() { queue.sync { stopAll() } }

    func status(_ done: @escaping @Sendable (CoreStatus) -> Void) {
        queue.async { [self] in
            var s = CoreStatus(error: error ?? failed.values.sorted().first)
            s.capturing = capture != nil
            if let ring = capture?.ring { s.inputLevel = SSRingTakePeak(ring) }
            var dropped = false
            for (uid, l) in lanes where l.state == .running {
                s.levels[uid] = SSLaneTakePeak(l.lane)
                let u = SSLaneUnderruns(l.lane)
                dropped = dropped || u > l.underruns
                let j = SSLaneJumps(l.lane)
                // Once a minute, and whenever playback was disturbed.
                if u > l.underruns || j > l.jumps || polls % 600 == 100 {
                    let name = l.device.getString(kAudioObjectPropertyName) ?? uid
                    log.notice("\(name, privacy: .public): dropouts \(u) skips \(j) wobble \(SSLaneWobble(l.lane) * 1000) ms extra \(self.extraBuffer * 1000) ms")
                }
                l.underruns = u
                l.jumps = j
            }
            polls += 1
            if dropped && extraBuffer < 0.3 {
                extraBuffer += 0.02
                pushParams()
            }
            done(s)
        }
    }

    private func stopAll() {
        lanes.values.forEach { $0.stop() }
        lanes = [:]
        capture?.stop()
        capture = nil
    }

    /// Make what is running match `config` and the devices that exist right now.
    private func reconcile() {
        error = nil
        var present: [String: AudioObjectID] = [:]
        if config.running {
            for uid in config.speakers.keys where failed[uid] == nil { present[uid] = AudioObjectID.device(uid: uid) }
        }
        // With no speaker to play to, stop capturing so the Mac is not left silent.
        guard !present.isEmpty else { return stopAll() }

        let out = AudioObjectID.defaultOutput
        let source = "\(out ?? 0)@\(out?.sampleRate ?? 0)"
        if capture?.source != source {
            stopAll()
            do { capture = try startCapture(source: source) } catch {
                self.error = error.localizedDescription
                return
            }
        }
        for (uid, l) in lanes where present[uid] != l.device || l.rate != l.device.sampleRate {
            log.notice("\(uid, privacy: .public): restarting, was \(l.rate) Hz, now \(l.device.sampleRate) Hz, present \(present[uid] != nil)")
            l.stop()
            lanes[uid] = nil
        }
        for (uid, device) in present where lanes[uid] == nil {
            startLane(uid, device)
        }
        if lanes.isEmpty { stopAll() }
        pushParams()
    }

    private func pushParams() {
        // Shared buffer long enough for the most demanding speaker, then hold back the
        // speakers that report less latency than the slowest one.
        let buffer = 0.04 + extraBuffer + (lanes.values.map(\.lead).max() ?? 0)
        let slowest = lanes.values.map(\.latency).max() ?? 0
        for (uid, l) in lanes {
            guard let s = config.speakers[uid] else { continue }
            let base = buffer + slowest - l.latency
            if case .chirps(let first, let gain, let withDelays) = config.test {
                SSLaneSetParams(l.lane, SSParams(
                    delay: base + (withDelays ? s.delayMS / 1000 : 0), gain: gain, bassDB: 0, trebleDB: 0,
                    mode: 0, signal: Int32((uid == first ? SSChirpUp : SSChirpDown).rawValue)))
                continue
            }
            SSLaneSetParams(l.lane, SSParams(
                delay: base + s.delayMS / 1000,
                gain: Float(pow(s.volume, 2) * pow(config.master, 2)),  // closer to how loudness is heard
                bassDB: Float(s.bass), trebleDB: Float(s.treble), mode: Int32(s.mode),
                signal: Int32((config.test == .click ? SSClick : SSProgram).rawValue)))
        }
    }

    private func startLane(_ uid: String, _ device: AudioObjectID) {
        guard let capture, let ring = capture.ring else { return }
        let rate = device.sampleRate
        guard rate > 0 else { return }  // not ready yet; the next check tries again
        let silent = SSParams(delay: 0.1, gain: 0, bassDB: 0, trebleDB: 0, mode: 0, signal: 0)
        let l = Lane(device: device, rate: rate, lane: SSLaneCreate(ring, rate, silent), capture: capture)
        l.latency = device.reportedLatency
        l.lead = device.bufferLead
        lanes[uid] = l
        // A speaker that does not answer can block this for many seconds.
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var proc: AudioDeviceIOProcID?
            var status = AudioDeviceCreateIOProcID(device, SSOutputProc, UnsafeMutableRawPointer(l.lane), &proc)
            if status == noErr { status = AudioDeviceStart(device, proc) }
            queue.async { [self, proc, status] in
                l.proc = proc
                if status != noErr || l.state == .cancelled {
                    l.close()
                    guard lanes[uid] === l else { return }
                    lanes[uid] = nil
                    let name = device.getString(kAudioObjectPropertyName) ?? "The speaker"
                    failed[uid] = "\(name) would not start. Check that it is on, then press Stop and Start. (error \(status))"
                    reconcile()
                } else {
                    l.state = .running
                    log.notice("\(device.getString(kAudioObjectPropertyName) ?? uid, privacy: .public): started at \(l.rate) Hz")
                }
            }
        }
    }

    private func startCapture(source: String) throws -> Capture {
        // Our own output must be left out of the tap, or it would feed back.
        var pid = getpid(), me = AudioObjectID(0), size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectID.system.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        try check(AudioObjectGetPropertyData(.system, &addr, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &me),
                  "Could not identify this app to the audio system")
        guard me != 0 else { throw AudioError(what: "Could not identify this app to the audio system", status: 0) }

        let c = Capture()
        c.source = source
        do {
            let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [me])
            desc.name = "Speaker Sync"
            desc.isPrivate = true
            desc.muteBehavior = .mutedWhenTapped  // hear it only through the chosen speakers
            try check(AudioHardwareCreateProcessTap(desc, &c.tap), "Could not capture the Mac's audio")
            let aggregate: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Speaker Sync Capture",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString,
                                                   kAudioSubTapDriftCompensationKey: false]],
            ]
            try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &c.aggregate),
                      "Could not set up audio capture")
            let format = c.tap.get(kAudioTapPropertyFormat, AudioStreamBasicDescription())
            let rate = c.aggregate.sampleRate > 0 ? c.aggregate.sampleRate : (format?.mSampleRate ?? 48000)
            c.ring = SSRingCreate(rate, SSHostSeconds(mach_absolute_time()))
            try check(AudioDeviceCreateIOProcID(c.aggregate, SSCaptureProc, UnsafeMutableRawPointer(c.ring!), &c.proc),
                      "Could not read the Mac's audio")
            try check(AudioDeviceStart(c.aggregate, c.proc), "Could not start audio capture")
        } catch {
            c.stop()
            throw error
        }
        return c
    }

    /// Records the Mac's own microphone, along with when captured second 0 happened.
    func record(seconds: Double) async throws -> Recording {
        // Never a Bluetooth microphone: opening one drops its speaker to call quality.
        let input = kAudioObjectPropertyScopeInput
        guard let mic = AudioObjectID.system.getIDs(kAudioHardwarePropertyDevices).first(where: {
            $0.get(kAudioDevicePropertyTransportType, UInt32(0)) == kAudioDeviceTransportTypeBuiltIn
                && !$0.getIDs(kAudioDevicePropertyStreams, scope: input).isEmpty
        }) else { throw SyncError.noMicrophone }
        let rate = mic.sampleRate
        guard rate > 0, let recorder = SSRecorderCreate(rate, seconds + 1) else { throw SyncError.noMicrophone }
        defer { SSRecorderDestroy(recorder) }
        var proc: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcID(mic, SSRecordProc, UnsafeMutableRawPointer(recorder), &proc),
                  "Could not open the microphone")
        defer {
            if let proc {
                AudioDeviceStop(mic, proc)
                AudioDeviceDestroyIOProcID(mic, proc)
            }
        }
        try check(AudioDeviceStart(mic, proc), "Could not start the microphone")
        try await Task.sleep(for: .seconds(seconds))

        let start: Double? = queue.sync { capture?.ring.map(SSRingStartHost) }
        guard let start else { throw SyncError.stopped }
        var count: UInt32 = 0, firstHost = 0.0
        let samples = SSRecorderSamples(recorder, &count, &firstHost)
        return Recording(samples: Array(UnsafeBufferPointer(start: samples, count: Int(count))),
                         rate: rate, offset: firstHost - start)
    }

    /// One-line state for `--diagnose`.
    func describe() -> String {
        queue.sync {
            let frames = capture?.ring.map(SSRingFramesWritten) ?? 0
            let l = lanes.map { uid, l in
                "\(l.device.getString(kAudioObjectPropertyName) ?? uid) \(l.state) rate=\(l.rate) latency=\(Int(l.latency * 1000))ms lead=\(Int(l.lead * 1000))ms underruns=\(SSLaneUnderruns(l.lane)) peak=\(SSLaneTakePeak(l.lane))"
            }
            let peak = capture?.ring.map(SSRingTakePeak) ?? 0
            return "capture=\(capture != nil) rate=\(capture?.aggregate.sampleRate ?? 0) frames=\(frames) peak=\(peak) extra=\(Int(extraBuffer * 1000))ms error=\(error ?? failed.values.first ?? "none") | " + l.joined(separator: " | ")
        }
    }
}
