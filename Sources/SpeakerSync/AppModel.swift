import CoreAudio
import AVFoundation
import os
import SwiftUI

/// Changes ten times a second, so it is kept apart: only the meters redraw with it.
@MainActor
final class Meters: ObservableObject {
    @Published var levels: [String: Float] = [:]
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var devices: [OutputDevice] = []
    @Published var slots: [String?] { didSet { save(); push() } }
    @Published var settings: [String: SpeakerSettings] { didSet { save(); push() } }
    @Published var master: Double { didSet { save(); push() } }
    @Published var running = false { didSet { if !running { click = false; syncMessage = nil; syncTask?.cancel() }; push() } }
    @Published var click = false { didSet { push() } }
    @Published private(set) var syncing = false { didSet { push() } }
    @Published private(set) var syncMessage: String?
    @Published private(set) var playbackError: String?
    @Published private(set) var soundMissing = false
    let meters = Meters()
    private var status = CoreStatus()
    private var silentFor = 0.0 { didSet { if soundMissing != (silentFor > 5) { soundMissing.toggle() } } }

    let core = AudioCore()
    private let volumes = VolumeLink()
    private var names: [String: String]
    private var chirps: TestSound? { didSet { push() } }
    private var syncTask: Task<Void, Never>?
    private let log = Logger(subsystem: "local.speakersync", category: "sync")
    private var timer: Timer?
    private let store = UserDefaults.standard

    init() {
        let saved = store.array(forKey: "slots") as? [String] ?? []
        slots = (0..<2).map { $0 < saved.count && !saved[$0].isEmpty ? saved[$0] : nil }
        settings = store.data(forKey: "settings")
            .flatMap { try? JSONDecoder().decode([String: SpeakerSettings].self, from: $0) } ?? [:]
        master = store.object(forKey: "master") as? Double ?? 0.8
        names = store.dictionary(forKey: "names") as? [String: String] ?? [:]
        refreshDevices()

        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var addr = AudioObjectID.system.address(selector)
            AudioObjectAddPropertyListenerBlock(.system, &addr, .main) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.refreshDevices() }
            }
        }
        var ticks = 0
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.running else { return }
                ticks += 1
                // Catches sample-rate changes, e.g. when a call takes over a speaker.
                if ticks % 20 == 0 { self.core.devicesChanged(retry: false) }
                self.core.status { s in Task { @MainActor in self.received(s) } }
            }
        }
    }

    private func received(_ s: CoreStatus) {
        guard running else { return }
        show(s)
        volumes.follow(Set(s.levels.keys))
        // Silence only means trouble if some app is actually playing.
        let silent = s.capturing && s.inputLevel == 0 && !click && !syncing
        silentFor = silent && (silentFor < 5 || anotherAppIsPlaying()) ? silentFor + 0.1 : 0
    }

    private func show(_ s: CoreStatus) {
        status = s
        if playbackError != s.error { playbackError = s.error }
        if meters.levels != s.levels { meters.levels = s.levels }
    }

    func refreshDevices() {
        devices = listOutputDevices()
        for d in devices { names[d.id] = d.name }
        store.set(names, forKey: "names")
        // First run: pick the Bluetooth speakers.
        for d in devices where d.isBluetooth && !slots.contains(d.id) {
            guard !d.name.localizedCaseInsensitiveContains("airpods"),
                  let free = slots.firstIndex(of: nil) else { continue }
            slots[free] = d.id
        }
        core.devicesChanged(retry: true)
        volumes.defaultOutputChanged()
    }

    func isConnected(_ uid: String) -> Bool { devices.contains { $0.id == uid } }
    func name(_ uid: String) -> String { names[uid] ?? "Unknown speaker" }

    func binding(_ uid: String) -> Binding<SpeakerSettings> {
        Binding { self.settings[uid] ?? SpeakerSettings() } set: { self.settings[uid] = $0 }
    }

    private func save() {
        store.set(slots.map { $0 ?? "" }, forKey: "slots")
        store.set(try? JSONEncoder().encode(settings), forKey: "settings")
        store.set(master, forKey: "master")
    }

    private func push() {
        if !running { show(CoreStatus()); silentFor = 0; volumes.follow([]) }
        var speakers: [String: SpeakerSettings] = [:]
        for uid in slots.compactMap({ $0 }) { speakers[uid] = settings[uid] ?? SpeakerSettings() }
        core.apply(CoreConfig(running: running, speakers: speakers, master: master,
                              test: chirps ?? (syncing ? .none : click ? .click : .none)))
    }

    // MARK: - Auto-sync

    var canSync: Bool { !syncing && slots.allSatisfy { $0.map(isConnected) ?? false } }

    func autoSync() {
        guard canSync, let a = slots[0], let b = slots[1] else { return }
        syncing = true
        click = false
        syncMessage = "Getting ready…"
        syncTask = Task {
            do {
                syncMessage = try await runSync(a, b)
            } catch is CancellationError {
                syncMessage = "Stopped before it finished measuring, so your delays are unchanged."
            } catch {
                syncMessage = error.localizedDescription
            }
            log.notice("\(self.syncMessage ?? "", privacy: .public)")
            chirps = nil
            syncing = false
            syncTask = nil
        }
    }

    private func runSync(_ a: String, _ b: String) async throws -> String {
        guard await AVCaptureDevice.requestAccess(for: .audio) else { throw SyncError.microphoneDenied }
        let starting = !running
        if starting { running = true }
        for _ in 0..<100 where status.levels[a] == nil || status.levels[b] == nil {
            try await Task.sleep(for: .seconds(0.2))
        }
        guard status.levels[a] != nil, status.levels[b] != nil else { throw SyncError.notPlaying }

        if starting { try await countdown("Letting the speakers settle", 4) }

        // Quietly first; louder only if a speaker cannot be heard over the room.
        var measured: (gap: Double, ratio: Double)?
        for gain: Float in [0.25, 0.7] where measured == nil {
            let label = gain < 0.5 ? "Listening, keep the room quiet" : "Trying again, louder"
            do { measured = try await measure(a, b, gain: gain, withDelays: false, seconds: 10, label) }
            catch let error as SyncError { if gain > 0.5 { throw error } }
        }
        guard let (gap, ratio) = measured else { throw SyncError.notPlaying }
        guard abs(gap) <= 0.5 else { throw SyncError.tooFarApart(gap) }

        // Speaker 1 leads and speaker 2 fills in. Neither ends up above the higher setting.
        let before = settings
        let top = max(settings[a]?.volume ?? SpeakerSettings().volume, settings[b]?.volume ?? SpeakerSettings().volume)
        settings[a, default: SpeakerSettings()].volume = Self.matched(top, louderBy: ratio / Self.lead)
        settings[b, default: SpeakerSettings()].volume = Self.matched(top, louderBy: Self.lead / ratio)

        // Hold back whichever speaker is heard first.
        settings[a, default: SpeakerSettings()].delayMS = max(0, -gap * 1000).rounded()
        settings[b, default: SpeakerSettings()].delayMS = max(0, gap * 1000).rounded()
        do {
            let left = abs(try await measure(a, b, gain: 0.7, withDelays: true, seconds: 8, "Checking the result").gap) * 1000
            let held = name(gap > 0 ? b : a), ms = Int(abs(gap * 1000).rounded())
            guard left <= 10 else { throw SyncError.unstable }
            func volume(_ uid: String) -> String { "\(name(uid)) \(Int(((settings[uid]?.volume ?? 0) * 100).rounded()))%" }
            return "Synced and balanced: \(volume(a)), \(volume(b)). \(held) is held back \(ms) ms, and the check found them \(left < 1 ? "less than 1" : "\(Int(left.rounded()))") ms apart."
        } catch {
            settings = before
            throw error
        }
    }

    private func countdown(_ label: String, _ seconds: Int) async throws {
        for left in stride(from: seconds, to: 0, by: -1) {
            syncMessage = "\(label)… \(left) s"
            try await Task.sleep(for: .seconds(1))
        }
    }

    /// How many times stronger speaker 1 should arrive than speaker 2 (about 5 dB).
    /// Chosen by ear with a Motion X600 leading a Flip 6.
    nonisolated static let lead = 1.85

    /// Volume setting for a speaker that arrives `ratio` times louder than it should.
    /// Loudness follows the square of the setting.
    nonisolated static func matched(_ top: Double, louderBy ratio: Double) -> Double {
        ratio > 1 ? max(0.1, top / ratio.squareRoot()) : top
    }

    /// How much later `a` is heard than `b`, in seconds, and how many times louder.
    private func measure(_ a: String, _ b: String, gain: Float, withDelays: Bool, seconds: Int, _ label: String) async throws -> (gap: Double, ratio: Double) {
        chirps = .chirps(first: a, gain: gain, withDelays: withDelays)
        try await Task.sleep(for: .seconds(1))
        async let counting: Void = countdown(label, seconds)
        let recording = try await core.record(seconds: Double(seconds))
        try await counting
        let result = await Task.detached { recording.arrivals() }.value
        log.notice("gain \(gain) delays \(withDelays) first \(result.first.description, privacy: .public) second \(result.second.description, privacy: .public) clarity \(result.firstClarity.description, privacy: .public) \(result.secondClarity.description, privacy: .public)")
        guard let x = Recording.agreed(result.first) else { throw SyncError.notHeard(name(a)) }
        guard let y = Recording.agreed(result.second) else { throw SyncError.notHeard(name(b)) }
        let ratio = result.loudnessRatio ?? 1
        log.notice("first is \(ratio) times louder")
        return (x - y, ratio)
    }
}
