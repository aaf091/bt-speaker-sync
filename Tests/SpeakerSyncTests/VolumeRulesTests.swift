import XCTest
@testable import SpeakerSync

final class VolumeRulesTests: XCTestCase {
    func started() -> VolumeRules {
        var r = VolumeRules()
        _ = r.start(["a": 0.5, "b": 0.5], now: 0)
        return r
    }

    func testStartsBothAtTheLowerVolume() {
        var r = VolumeRules()
        XCTAssertEqual(r.start(["a": 0.62, "b": 0.19], now: 0), ["a": 0.19])
    }

    func testEitherSpeakerMovesTheOther() {
        var r = started()
        XCTAssertEqual(r.changed("a", to: 0.56, now: 5), ["b": 0.56])
        XCTAssertEqual(r.changed("b", to: 0.4, now: 10), ["a": 0.4])
    }

    func testLateAndRoundedReportsDoNotBounceBack() {
        var r = started()
        XCTAssertEqual(r.changed("a", to: 0.56, now: 5), ["b": 0.56])
        XCTAssertEqual(r.changed("a", to: 0.62, now: 5.1), ["b": 0.62])
        XCTAssertEqual(r.changed("b", to: 0.56, now: 5.2), [:])  // late
        XCTAssertEqual(r.changed("b", to: 0.614, now: 7), [:])  // rounded
        XCTAssertEqual(r.level, 0.62)
    }

    func testOtherOutputNudgesBothWithinLimits() {
        var r = started()
        XCTAssertEqual(r.nudge(by: -0.25, now: 1), ["a": 0.25, "b": 0.25])
        XCTAssertEqual(r.nudge(by: -0.5, now: 2), ["a": 0, "b": 0])
        XCTAssertEqual(r.changed("stranger", to: 1, now: 3), [:])
    }
}
