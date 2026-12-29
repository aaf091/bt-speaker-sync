import XCTest
import SyncDSP

/// Simulates capture and speakers on separate, drifting clocks. No hardware needed.
final class SyncDSPTests: XCTestCase {
    struct Speaker {
        var rate: Double, ppm: Double, params: SSParams
        var frames: UInt32 = 512
    }

    static func params(delay: Double = 0.1, gain: Float = 1, bass: Float = 0, treble: Float = 0,
                       mode: SSChannelMode = SSStereo, click: Bool = false) -> SSParams {
        SSParams(delay: delay, gain: gain, bassDB: bass, trebleDB: treble,
                 mode: Int32(mode.rawValue), signal: Int32((click ? SSClick : SSProgram).rawValue))
    }

    /// Returns, per speaker, left samples with the true time each one is heard.
    func simulate(_ speakers: [Speaker], seconds: Double, sourceRate: Double = 48000,
                  sourcePPM: Double = 0, change: ((Double, [OpaquePointer]) -> Void)? = nil,
                  source: (Double) -> (Float, Float)) -> (out: [[(t: Double, v: Float)]], underruns: [UInt32]) {
        let ring = SSRingCreate(sourceRate, 0)!
        let lanes = speakers.map { SSLaneCreate(ring, $0.rate, $0.params)! }
        defer { lanes.forEach(SSLaneDestroy); SSRingDestroy(ring) }
        var out = speakers.map { _ in [(t: Double, v: Float)]() }
        var captured = 0.0, played = speakers.map { _ in 0.0 }
        let realRate = sourceRate * (1 + sourcePPM * 1e-6)
        var now = 0.0
        while now < seconds {
            now += 0.001
            while (captured + 512) / realRate <= now {
                var buf = [Float](repeating: 0, count: 1024)
                for i in 0..<512 {
                    let s = source((captured + Double(i)) / realRate)
                    buf[2 * i] = s.0; buf[2 * i + 1] = s.1
                }
                buf.withUnsafeBufferPointer {
                    SSRingWrite(ring, $0.baseAddress!, $0.baseAddress! + 1, 2, 512, captured / realRate)
                }
                captured += 512
            }
            change?(now, lanes)
            for (k, s) in speakers.enumerated() {
                let r = s.rate * (1 + s.ppm * 1e-6)
                while played[k] / r <= now + 0.01 {
                    var buf = [Float](repeating: 0, count: Int(s.frames) * 2)
                    let start = played[k] / r
                    buf.withUnsafeMutableBufferPointer {
                        SSLaneRender(lanes[k], $0.baseAddress!, $0.baseAddress! + 1, 2, s.frames, start)
                    }
                    for i in 0..<Int(s.frames) { out[k].append((start + Double(i) / r, buf[2 * i])) }
                    played[k] += Double(s.frames)
                }
            }
        }
        return (out, lanes.map(SSLaneUnderruns))
    }

    func onsets(_ s: [(t: Double, v: Float)]) -> [Double] {
        var result: [Double] = [], last = -1.0
        for x in s where abs(x.v) > 0.1 && x.t - last > 0.3 { result.append(x.t); last = x.t }
        return result
    }

    func rms(_ s: [(t: Double, v: Float)], after: Double) -> Double {
        let v = s.filter { $0.t > after }.map { Double($0.v * $0.v) }
        return (v.reduce(0, +) / Double(v.count)).squareRoot()
    }

    func testStaysAlignedDespiteDrift() {
        let r = simulate([Speaker(rate: 44100, ppm: 150, params: Self.params()),
                          Speaker(rate: 48000, ppm: -150, params: Self.params(), frames: 1024)],
                         seconds: 60, sourcePPM: 80) { t in
            let p = t.truncatingRemainder(dividingBy: 1)
            let v: Float = p < 0.01 ? Float(0.8 * sin(2 * .pi * 1000 * p)) : 0
            return (v, v)
        }
        XCTAssertEqual(r.underruns, [0, 0])
        let a = onsets(r.out[0]).filter { $0 > 3 }, b = onsets(r.out[1]).filter { $0 > 3 }
        XCTAssertGreaterThan(a.count, 50)
        XCTAssertEqual(a.count, b.count)
        let worst = zip(a, b).map { abs($0 - $1) }.max()!
        print("worst misalignment over 60 s: \(worst * 1000) ms")
        XCTAssertLessThan(worst, 0.001)
    }

    func testDelayAndClickShiftBySliderAmount() {
        let r = simulate([Speaker(rate: 48000, ppm: 0, params: Self.params(click: true)),
                          Speaker(rate: 48000, ppm: 0, params: Self.params(delay: 0.35, click: true))],
                         seconds: 6) { _ in (0, 0) }
        for (a, b) in zip(onsets(r.out[0]).dropFirst(), onsets(r.out[1]).dropFirst()) {
            XCTAssertEqual(b - a, 0.25, accuracy: 0.0005)
        }
    }

    func testMovingDelayIsSmoothAndExact() {
        // Largest sample-to-sample step of a steady 100 Hz tone must stay small while dragging.
        let r = simulate([Speaker(rate: 48000, ppm: 0, params: Self.params())], seconds: 4,
                         change: { t, lanes in
            SSLaneSetParams(lanes[0], Self.params(delay: 0.1 + min(max(t - 1, 0), 1) * 0.2))
        }) { t in let v = Float(0.5 * sin(2 * .pi * 100 * t)); return (v, v) }
        let s = r.out[0].filter { $0.t > 0.5 }
        let biggest = zip(s, s.dropFirst()).map { abs($0.v - $1.v) }.max()!
        XCTAssertLessThan(biggest, 0.03)
        // Finally 0.3 s behind the source.
        for x in s where x.t > 3.5 {
            XCTAssertEqual(Double(x.v), 0.5 * sin(2 * .pi * 100 * (x.t - 0.3)), accuracy: 0.02)
        }
    }

    func testResamplingIsClean() {
        let r = simulate([Speaker(rate: 44100, ppm: 0, params: Self.params())], seconds: 6) { t in
            let v = Float(0.5 * sin(2 * .pi * 5000 * t)); return (v, v)
        }
        // Residual after removing the best-fit 5 kHz sine.
        let s = r.out[0].filter { $0.t > 5 && $0.t < 5.2 }
        var a = 0.0, b = 0.0
        for x in s { a += Double(x.v) * sin(2 * .pi * 5000 * x.t); b += Double(x.v) * cos(2 * .pi * 5000 * x.t) }
        a *= 2 / Double(s.count); b *= 2 / Double(s.count)
        let noise = s.map { pow(Double($0.v) - a * sin(2 * .pi * 5000 * $0.t) - b * cos(2 * .pi * 5000 * $0.t), 2) }
        let db = 10 * log10(noise.reduce(0, +) / Double(s.count) / ((a * a + b * b) / 2))
        print("resampler residual: \(db) dB, level \((a * a + b * b).squareRoot())")
        XCTAssertLessThan(db, -60)
        XCTAssertEqual((a * a + b * b).squareRoot(), 0.5, accuracy: 0.01)
    }

    /// Bluetooth clock readings wobble; high notes must stay clean anyway.
    func testHighNotesStayCleanWithWobblyClock() {
        let early = leftoverAt12kHz(after: 10), settled = leftoverAt12kHz(after: 100)
        print("12 kHz with wobbly clock: leftover \(early) dB after 10 s, \(settled) dB after 100 s")
        XCTAssertLessThan(early, -40)
        XCTAssertLessThan(settled, -60)
    }

    private func leftoverAt12kHz(after start: Double) -> Double {
        let ring = SSRingCreate(48000, 0)!
        let lane = SSLaneCreate(ring, 44100, Self.params(gain: 0.5))!
        defer { SSLaneDestroy(lane); SSRingDestroy(ring) }
        let f = 12000.0
        var generator = SystemRandomNumberGenerator(), written = 0, t = 0.0, n = 0
        var x: [Double] = []
        var buf = [Float](repeating: 0, count: 512)
        while x.count < 22050 {
            while Double(written) / 48000 < t + 0.05 {
                let block = (0..<512).map { Float(0.9 * sin(2 * .pi * f * Double(written + $0) / 48000)) }
                SSRingWrite(ring, block, block, 1, 512, Double(written) / 48000)
                written += 512
            }
            SSLaneRender(lane, &buf, nil, 1, 512, t + Double.random(in: -0.003...0.003, using: &generator))
            if t > start { x += buf.map(Double.init) }
            n += 512
            t = Double(n) / 44100
        }
        x = Array(x.prefix(22050))
        for i in x.indices { x[i] *= 0.5 - 0.5 * cos(2 * .pi * Double(i) / Double(x.count)) }
        let total = x.map { $0 * $0 }.reduce(0, +)
        var near = 0.0
        for bin in -4...4 {
            let w = 2 * .pi * (f + Double(bin) * 2) / 44100
            var c = 0.0, s = 0.0
            for (i, v) in x.enumerated() { c += v * cos(w * Double(i)); s += v * sin(w * Double(i)) }
            near += 2 * (c * c + s * s) / Double(x.count)
        }
        return 10 * log10(max(total - near, 1e-30) / near)
    }

    func testEQAndVolume() {
        func level(_ f: Double, _ p: SSParams) -> Double {
            let r = simulate([Speaker(rate: 48000, ppm: 0, params: p)], seconds: 2) { t in
                let v = Float(0.1 * sin(2 * .pi * f * t)); return (v, v)
            }
            return 20 * log10(rms(r.out[0], after: 1) / (0.1 / 2.0.squareRoot()))
        }
        XCTAssertEqual(level(40, Self.params(bass: 9)), 9, accuracy: 0.6)
        XCTAssertEqual(level(1000, Self.params(bass: 9)), 0, accuracy: 0.3)
        XCTAssertEqual(level(12000, Self.params(treble: -9)), -9, accuracy: 0.6)
        XCTAssertEqual(level(300, Self.params(treble: -9)), 0, accuracy: 0.3)
        XCTAssertEqual(level(1000, Self.params(gain: 0.5)), -6.02, accuracy: 0.1)
    }

    func testChannelModesAndLimiter() {
        let src: (Double) -> (Float, Float) = { _ in (0.4, 0.2) }
        for (mode, want) in [(SSStereo, 0.4), (SSMono, 0.3), (SSLeft, 0.4), (SSRight, 0.2)] {
            let r = simulate([Speaker(rate: 48000, ppm: 0, params: Self.params(mode: mode))], seconds: 1, source: src)
            XCTAssertEqual(Double(r.out[0].last!.v), want, accuracy: 0.001)
        }
        let loud = simulate([Speaker(rate: 48000, ppm: 0, params: Self.params(bass: 12))], seconds: 1) { t in
            let v = Float(0.9 * sin(2 * .pi * 60 * t)); return (v, v)
        }
        XCTAssertLessThanOrEqual(loud.out[0].map { abs($0.v) }.max()!, 0.981)
    }

    /// Seen on real speakers: clock readings are off just after starting.
    func testSettlesQuicklyAfterRoughStart() {
        let ring = SSRingCreate(48000, 0)!
        let lane = SSLaneCreate(ring, 48000, Self.params(click: true))!
        defer { SSLaneDestroy(lane); SSRingDestroy(ring) }
        var heard: [(t: Double, v: Float)] = []
        var buf = [Float](repeating: 0, count: 512)
        for block in 0..<470 {
            let t = Double(block * 512) / 48000
            SSLaneRender(lane, &buf, nil, 1, 512, t + (t < 0.5 ? 0.012 : 0))
            for i in 0..<512 { heard.append((t + Double(i) / 48000, buf[i])) }
        }
        for t in onsets(heard) where t > 2 {
            XCTAssertEqual((t - 0.1).truncatingRemainder(dividingBy: 1), 0, accuracy: 0.0012)
        }
    }

    func testLateCaptureIsCountedAsUnderrun() {
        let r = simulate([Speaker(rate: 48000, ppm: 0, params: Self.params(delay: 0.001))], seconds: 1) { _ in (0.1, 0.1) }
        XCTAssertGreaterThan(r.underruns[0], 0)
    }
}
