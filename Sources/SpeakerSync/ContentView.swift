import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                Button(model.running ? "Stop" : "Start") { model.running.toggle() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.running && model.slots.allSatisfy { $0 == nil })
                LabeledSlider(label: "Volume", value: $model.master, range: 0...1, text: percent(model.master))
            }
            HStack(alignment: .top, spacing: 16) {
                SpeakerCard(slot: 0)
                SpeakerCard(slot: 1)
            }
            .disabled(model.syncing)
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Toggle("Sync click", isOn: $model.click).toggleStyle(.switch).disabled(!model.running || model.syncing)
                Text("Both speakers click once a second. If you hear two clicks, add delay to the one that clicks first until they merge.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Button("Auto-sync") { model.autoSync() }.disabled(!model.canSync)
                if model.syncing { ProgressView().controlSize(.small) }
                Text(model.syncMessage ?? "Plays chirps through both speakers and sets their timing and balance using the Mac's microphone, with Speaker 1 leading. Put the Mac where you listen. Do this after each Start, because Bluetooth timing changes.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            message
        }
        .padding(20)
        .frame(width: 680)
    }

    @ViewBuilder private var message: some View {
        if let error = model.playbackError {
            Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        } else if model.soundMissing {
            HStack {
                Label("An app is playing, but no sound is reaching Speaker Sync. If the app is not just paused or muted, allow Speaker Sync under System Audio Recording, then reopen it.",
                      systemImage: "speaker.slash")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Open Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                }
            }
            .font(.callout)
        }
    }
}

struct SpeakerCard: View {
    @EnvironmentObject var model: AppModel
    let slot: Int

    var body: some View {
        let uid = model.slots[slot]
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                Picker("Speaker \(slot + 1)", selection: $model.slots[slot]) {
                    Text("None").tag(String?.none)
                    ForEach(choices, id: \.self) { id in
                        Text(model.isConnected(id) ? model.name(id) : "\(model.name(id)) (not connected)")
                            .tag(String?.some(id))
                    }
                }
                LevelMeter(meters: model.meters, uid: uid)
                if let uid { controls(model.binding(uid)) }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private var choices: [String] {
        let other = model.slots[1 - slot]
        var ids = model.devices.map(\.id)
        if let mine = model.slots[slot], !ids.contains(mine) { ids.append(mine) }
        return ids.filter { $0 != other }
    }

    @ViewBuilder private func controls(_ s: Binding<SpeakerSettings>) -> some View {
        HStack {
            LabeledSlider(label: "Delay", value: s.delayMS, range: 0...500,
                          text: "\(Int(s.wrappedValue.delayMS.rounded())) ms")
            Stepper("Delay", value: s.delayMS, in: 0...500, step: 1).labelsHidden()
        }
        LabeledSlider(label: "Volume", value: s.volume, range: 0...1, text: percent(s.wrappedValue.volume))
        LabeledSlider(label: "Bass", value: s.bass, range: -12...12, text: decibels(s.wrappedValue.bass))
        LabeledSlider(label: "Treble", value: s.treble, range: -12...12, text: decibels(s.wrappedValue.treble))
        Picker("Plays", selection: s.mode) {
            Text("Stereo").tag(0)
            Text("Mono").tag(1)
            Text("Left only").tag(2)
            Text("Right only").tag(3)
        }
        Button("Reset") { s.wrappedValue = SpeakerSettings() }
            .disabled(s.wrappedValue == SpeakerSettings())
    }
}

struct LevelMeter: View {
    @ObservedObject var meters: Meters
    let uid: String?

    var body: some View {
        ProgressView(value: Double(min(uid.flatMap { meters.levels[$0] } ?? 0, 1)))
            .accessibilityLabel("Level")
    }
}

struct LabeledSlider: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let text: String

    var body: some View {
        HStack {
            Text(label).frame(width: 50, alignment: .leading)
            Slider(value: $value, in: range).accessibilityLabel(label)
            Text(text).monospacedDigit().foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
        }
    }
}

private func percent(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }
private func decibels(_ v: Double) -> String {
    let r = Int(v.rounded())
    return "\(r > 0 ? "+" : "")\(r) dB"
}
