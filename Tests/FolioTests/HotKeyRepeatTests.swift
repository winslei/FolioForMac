import XCTest
@testable import Folio

final class HotKeyRepeatTests: XCTestCase {
    @MainActor
    func testHeldNavigationRepeatsAndStopsOnRelease() async {
        let repeatKey = HotKeyRepeat()
        let repeated = expectation(description: "Held shortcut triggers a second time")
        repeated.assertForOverFulfill = false
        var triggers: [Bool] = []
        repeatKey.press(.next, delay: .milliseconds(15), interval: .milliseconds(10)) {
            triggers.append($0)
            if $0 { repeated.fulfill() }
        }
        XCTAssertEqual(triggers, [false])
        await fulfillment(of: [repeated], timeout: 2)
        repeatKey.release(.next)
        let count = triggers.count
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertGreaterThan(count, 1)
        XCTAssertEqual(triggers.count, count)
    }

    @MainActor
    func testVisibilityFiresOnceUntilReleased() async {
        let repeatKey = HotKeyRepeat()
        var triggers = 0
        let perform: (Bool) -> Void = { repeating in
            XCTAssertFalse(repeating)
            triggers += 1
        }
        repeatKey.press(.visibility, delay: .milliseconds(10), interval: .milliseconds(10), perform: perform)
        repeatKey.press(.visibility, delay: .milliseconds(10), interval: .milliseconds(10), perform: perform)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(triggers, 1)
        repeatKey.release(.visibility)
        repeatKey.press(.visibility, delay: .milliseconds(10), interval: .milliseconds(10), perform: perform)
        XCTAssertEqual(triggers, 2)
    }
}
