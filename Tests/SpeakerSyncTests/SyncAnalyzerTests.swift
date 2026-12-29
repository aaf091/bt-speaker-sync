import SyncDSP
import XCTest
@testable import SpeakerSync

/// Real chirps from the real audio engine, "heard" in a simulated room.
final class SyncAnalyzerTests: XCTestCase {
    struct Room {
        var latency = [0.0, 0.0], level: [Float] = [1, 1]
        var noise: Float = 0, echo: Float = 0
    }

    func record(_ room: Room, seconds: Int = 11) -> Recording {
        let rate = 48000.0, count = seconds * 48000
        let ring = SSRingCreate(rate, 0)!
        defer { SSRingDestroy(ring) }
        var mic = (0..<count).map { _ in room.noise * Float.random(in: -1...1) }
        for (k, signal) in [SSChirpUp, SSChirpDown].enumerated() {
            let lane = SSLaneCreate(ring, rate, SSParams(delay: 0.1, gain: 0.25, bassDB: 0, trebleDB: 0,
                                                         mode: 0, signal: Int32(signal.rawValue)))!
            defer { SSLaneDestroy(lane) }
            var out = [Float](repeating: 0, count: 512)
            for block in 0..<(count / 512) {
                SSLaneRender(lane, &out, nil, 1, 512, Double(block * 512) / rate)
                for i in 0..<512 {
                    let at = block * 512 + i + Int(((room.latency[k]) * rate).rounded())
                    if at < count { mic[at] += room.level[k] * out[i] }
                    if at + 200 < count { mic[at + 200] += room.echo * room.level[k] * out[i] }
                }
            }
        }
        // Start listening part-way through a second.
        return Recording(samples: Array(mic[17000...]), rate: rate, offset: 17000 / rate)
    }

    func gap(_ room: Room) -> Double? {
        let r = record(room).arrivals()
        guard let a = Recording.agreed(r.first), let b = Recording.agreed(r.second) else { return nil }
        return a - b
    }

    func testFindsGapEitherWay() throws {
        XCTAssertEqual(try XCTUnwrap(gap(Room(latency: [0.300, 0.263]))), 0.037, accuracy: 0.0003)
        XCTAssertEqual(try XCTUnwrap(gap(Room(latency: [0.150, 0.600]))), -0.450, accuracy: 0.0003)
        XCTAssertEqual(try XCTUnwrap(gap(Room(latency: [0.2, 0.2]))), 0, accuracy: 0.0003)
    }

    func testNoisyRoomWithUnevenSpeakersAndLoudEcho() throws {
        let g = try XCTUnwrap(gap(Room(latency: [0.31, 0.25], level: [0.05, 0.3], noise: 0.01, echo: 1.3)))
        XCTAssertEqual(g, 0.06, accuracy: 0.0005)
    }

    /// Seen on real speakers: in a quiet room the louder one was mistaken for the other.
    func testLoudSpeakerIsNotMistakenForQuietOne() throws {
        let quiet = try XCTUnwrap(gap(Room(latency: [0.374, 0.330], level: [1, 0.02], noise: 0.0002, echo: 0.5)))
        XCTAssertEqual(quiet, 0.044, accuracy: 0.0005)
        let silent = record(Room(latency: [0.374, 0.330], level: [1, 0], noise: 0.0002, echo: 0.5)).arrivals()
        XCTAssertEqual(silent.first.count, 4)
        XCTAssertEqual(silent.second, [])
    }

    func testMeasuresLoudnessDifference() throws {
        for (level, want) in [([0.9, 0.09], 10.0), ([0.1, 0.4], 0.25), ([0.5, 0.5], 1)] as [([Float], Double)] {
            let r = record(Room(latency: [0.36, 0.45], level: level, noise: 0.002, echo: 0.6)).arrivals()
            XCTAssertEqual(try XCTUnwrap(r.loudnessRatio) / want, 1, accuracy: 0.1)
        }
        // The balance chosen by ear is left as it is, and any other ends up with speaker 1 leading.
        for ratio in [0.2, 1, 1.85, 6] {
            let one = AppModel.matched(0.78, louderBy: ratio / AppModel.lead)
            let two = AppModel.matched(0.78, louderBy: AppModel.lead / ratio)
            XCTAssertEqual(ratio * one * one / (two * two), 1.85, accuracy: 0.001)
            XCTAssertEqual(max(one, two), 0.78)
        }
        // Loudness is the setting squared.
        let a = AppModel.matched(0.8, louderBy: 4), b = AppModel.matched(0.8, louderBy: 0.25)
        XCTAssertEqual(b, 0.8)
        XCTAssertEqual(a * a * 4, b * b, accuracy: 1e-9)
    }

    func testSilentSpeakerIsReportedNotGuessed() {
        XCTAssertNil(gap(Room(latency: [0.3, 0.2], level: [1, 0], noise: 0.01)))
        let r = record(Room(latency: [0.3, 0.2], level: [1, 0], noise: 0.01)).arrivals()
        XCTAssertNotNil(Recording.agreed(r.first))
        XCTAssertNil(Recording.agreed(r.second))
        XCTAssertNil(gap(Room(level: [0, 0], noise: 0.05)))
    }

    func testDisagreeingTimesAreRejected() {
        XCTAssertNil(Recording.agreed([0.30, 0.35, 0.41, 0.52]))
        XCTAssertEqual(Recording.agreed([0.300, 0.301, 0.299, 0.450])!, 0.300, accuracy: 0.001)
        XCTAssertNil(Recording.agreed([0.3]))
    }
}
