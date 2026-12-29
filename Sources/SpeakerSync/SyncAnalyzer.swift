import Accelerate
import Foundation
import SyncDSP

enum SyncError: LocalizedError {
    case microphoneDenied, noMicrophone, notPlaying, stopped, unstable
    case notHeard(String), tooFarApart(Double)

    var errorDescription: String? {
        switch self {
        case .microphoneDenied: "Auto-sync needs the microphone. Allow Speaker Sync in System Settings → Privacy & Security → Microphone."
        case .noMicrophone: "The Mac's built-in microphone is not available. Open the lid if it is closed."
        case .notPlaying: "Both speakers need to be playing. Check that they are on and connected."
        case .stopped: "Playback stopped before the measurement finished."
        case .unstable: "The timing changed while measuring, so your delays were left as they were. Try again."
        case .notHeard(let name): "The microphone could not hear \(name) clearly. Turn it up or move the Mac closer, then try again."
        case .tooFarApart(let gap): "The speakers are \(Int(abs(gap) * 1000)) ms apart, more than the 500 ms the app can correct."
        }
    }
}

/// Microphone audio containing rising chirps sent on even seconds and falling ones on odd seconds.
struct Recording: Sendable {
    var samples: [Float]
    var rate: Double
    /// Time of the first sample, in seconds since captured frame 0.
    var offset: Double

    struct Arrivals: Sendable {
        var first: [Double] = [], second: [Double] = []
        /// How far each chirp stood out from the background, found or not.
        var firstClarity: [Float] = [], secondClarity: [Float] = []
        /// How loud each chirp that was found arrived.
        var firstLevel: [Float] = [], secondLevel: [Float] = []

        /// How many times louder the first speaker arrives than the second.
        var loudnessRatio: Double? {
            guard !firstLevel.isEmpty, !secondLevel.isEmpty else { return nil }
            let a = firstLevel.sorted()[firstLevel.count / 2], b = secondLevel.sorted()[secondLevel.count / 2]
            return a > 0 && b > 0 ? Double(a / b) : nil
        }
    }

    /// For each chirp sent, how long after sending it was heard. Chirps not found are left out.
    func arrivals() -> Arrivals {
        let window = 1.9
        let length = Int(SS_CHIRP_SECONDS * rate)
        let rising = (0..<length).map { SSChirp(false, Double($0) / rate) }
        let falling = (0..<length).map { SSChirp(true, Double($0) / rate) }
        var result = Arrivals()
        var second = Int(offset.rounded(.up))
        while true {
            let from = Int((Double(second) - offset) * rate), lags = Int(window * rate)
            guard from + lags + length <= samples.count else { return result }
            let odd = second % 2 != 0
            let (lag, clarity, level) = find(odd ? falling : rising, not: odd ? rising : falling, from: from, lags: lags)
            let heard = lag.map { (Double(from) + $0) / rate + offset - Double(second) }
            if odd {
                result.secondClarity.append(clarity)
                if let heard { result.second.append(heard); result.secondLevel.append(level) }
            } else {
                result.firstClarity.append(clarity)
                if let heard { result.first.append(heard); result.firstLevel.append(level) }
            }
            second += 1
        }
    }

    private func correlate(_ chirp: [Float], from: Int, lags: Int) -> [Float] {
        var match = [Float](repeating: 0, count: lags)
        samples.withUnsafeBufferPointer {
            vDSP_conv($0.baseAddress! + from, 1, chirp, 1, &match, 1, vDSP_Length(lags), vDSP_Length(chirp.count))
        }
        return vDSP.absolute(match)
    }

    private func find(_ chirp: [Float], not other: [Float], from: Int, lags: Int) -> (lag: Double?, clarity: Float, level: Float) {
        let all = correlate(chirp, from: from, lags: lags)
        var match = all
        let background = max(match.sorted()[lags / 2], .leastNormalMagnitude)

        // A loud chirp from the other speaker also matches this one faintly. Ignore every
        // moment that has a better match for the other chirp close by.
        let reach = chirp.count, block = 64
        let rival = correlate(other, from: from, lags: lags)
        let peaks = stride(from: 0, to: lags, by: block).map { vDSP.maximum(rival[$0..<min($0 + block, lags)]) }
        for (b, start) in stride(from: 0, to: lags, by: block).enumerated() {
            let near = max(0, b - reach / block - 1)...min(peaks.count - 1, b + reach / block + 1)
            let limit = vDSP.maximum(peaks[near])
            for i in start..<min(start + block, lags) where match[i] <= limit { match[i] = 0 }
        }

        let peak = vDSP.maximum(match), clarity = peak / background
        guard clarity > 12, let top = match.firstIndex(of: peak) else { return (nil, clarity, 0) }
        // A reflection can be louder than the direct sound, which always comes first.
        let earliest = max(0, top - Int(0.015 * rate))
        guard var i = (earliest...top).first(where: { match[$0] >= 0.5 * peak }) else { return (nil, clarity, 0) }
        while i < top, match[i + 1] > match[i] { i += 1 }
        // Loudness includes early reflections, as hearing does, but only at the chirp's pitches.
        let around = max(0, i - Int(0.005 * rate))..<min(lags, i + Int(0.06 * rate))
        return (Double(i), clarity, vDSP.sumOfSquares(all[around]).squareRoot())
    }

    /// The typical arrival, if most chirps agree on it.
    static func agreed(_ times: [Double]) -> Double? {
        guard times.count >= 2 else { return nil }
        let median = times.sorted()[times.count / 2]
        let near = times.filter { abs($0 - median) < 0.004 }
        guard near.count >= 2, near.count * 3 >= times.count * 2 else { return nil }
        return near.reduce(0, +) / Double(near.count)
    }
}
