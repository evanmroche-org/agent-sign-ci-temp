#if DEBUG && targetEnvironment(simulator)
import XCTest

/// Opens the real notification card with a long press on a banner, and checks that iOS shows all of its
/// buttons. The text size is that of the simulator (`xcrun simctl ui <device> content_size <size>`).
@MainActor
final class NotificationUITests: XCTestCase {
    private let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    override func setUp() { continueAfterFailure = false }

    func testCommit() throws { try check("commit") }
    func testLongSubject() throws { try check("longSubject") }
    func testUnknownHost() throws { try check("unknownHost") }
    func testForwarded() throws { try check("forwarded") }
    func testAccess() throws { try check("access") }

    /// `sample`: a `SampleController.Kind`.
    private func check(_ sample: String) throws {
        let app = XCUIApplication()
        // The app stays in front: it shows the banner over itself.
        app.launchArguments = ["-gallery", "notify", "-gallery-banner", sample]
        app.launch()
        let allow = board.buttons["Allow"], banner = board.descendants(matching: .any)["NotificationShortLookView"].firstMatch
        let first = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in allow.exists || banner.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [first], timeout: 30), .completed, "no banner")
        if allow.exists { allow.tap() }
        XCTAssertTrue(banner.waitForExistence(timeout: 30), "no banner")
        banner.press(forDuration: 1.5)

        // The part of the card that iOS shows. The frame of a button is the same when iOS cuts it off.
        let shown = board.descendants(matching: .any)["notification-expanded-view"].firstMatch
        let deny = board.buttons["card.deny"].firstMatch, approve = board.buttons["card.approve"].firstMatch
        XCTAssertTrue(deny.waitForExistence(timeout: 30), "no card")
        var last = CGRect.null
        let still = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            defer { last = deny.frame }
            return deny.frame == last
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [still], timeout: 30), .completed, "the card still moves")
        let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        picture.name = sample
        picture.lifetime = .keepAlways
        add(picture)

        let time = board.staticTexts["card.timeleft"].firstMatch
        for (name, e) in [("the time", time), ("Deny", deny), ("Approve", approve)] {
            XCTAssertTrue(e.exists, "\(name) is not there")
            XCTAssertGreaterThanOrEqual(e.frame.minY, shown.frame.minY, name)
            // The card ends 16 points under its buttons, and iOS draws it at 0.92 of its size or more. With less
            // under them, iOS cut off the end of the card.
            XCTAssertLessThanOrEqual(e.frame.maxY + 14, shown.frame.maxY, "iOS cuts off the card at \(name)")
        }
        // Outside of the card, so that it closes.
        board.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.97)).tap()
    }
}
#endif
