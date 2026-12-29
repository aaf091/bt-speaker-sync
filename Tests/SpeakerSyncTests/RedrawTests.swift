import Combine
import XCTest
@testable import SpeakerSync

@MainActor
final class RedrawTests: XCTestCase {
    /// Meter updates used to redraw every control in the window.
    func testMetersDoNotRedrawTheWholeWindow() {
        let model = AppModel()
        var whole = 0, meters = 0
        let a = model.objectWillChange.sink { whole += 1 }, b = model.meters.objectWillChange.sink { meters += 1 }
        for i in 1...20 { model.meters.levels = ["a": Float(i) / 20] }
        XCTAssertEqual(meters, 20)
        XCTAssertEqual(whole, 0)
        a.cancel(); b.cancel()
    }
}
