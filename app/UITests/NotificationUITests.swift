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

    /// The second banner comes while the card of the first one is open.
    func testSecondRequest() throws {
        _ = try open("commit,access")
        let more = board.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS '1 more waiting'")).firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 60), "the card does not know the second request")
        XCTAssertTrue(board.buttons["Approve commit"].firstMatch.exists, "the second request took the place of the first one")
        keepPicture("second")
        board.buttons["card.deny"].firstMatch.tap()
        XCTAssertTrue(board.buttons["Approve for 15 minutes"].firstMatch.waitForExistence(timeout: 30), "the second request does not come")
        keepPicture("second.next")
        close()
    }

    /// The footer is the highest with an error that has many words.
    func testLongError() throws {
        let shown = try open("longError"), approve = board.buttons["card.approve"].firstMatch
        let isOn = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in approve.isEnabled }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [isOn], timeout: 30), .completed, "Approve stays off")
        approve.tap()
        let again = board.buttons["card.tryagain"].firstMatch
        XCTAssertTrue(again.waitForExistence(timeout: 30), "no error")
        waitUntilStill(again)
        keepPicture("longError.failed")
        print("the notification shows \(shown.frame), Deny \(board.buttons["card.deny"].firstMatch.frame), Try again \(again.frame)")
        checkInside(shown, [("Deny", board.buttons["card.deny"].firstMatch), ("Try again", again)])
        // In large text the error is higher than its room, and scrolls. Its end must come over the buttons.
        let text = board.descendants(matching: .any)["card.result"].firstMatch, deny = board.buttons["card.deny"].firstMatch
        for _ in 0..<6 where text.frame.maxY > deny.frame.minY + 1 {
            let from = board.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: deny.frame.midX, dy: deny.frame.minY - 20))
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -60)))
        }
        keepPicture("longError.end")
        XCTAssertLessThanOrEqual(text.frame.maxY, deny.frame.minY + 1, "nobody can read the end of the error")
        close()
    }

    /// `sample`: a `SampleController.Kind`.
    private func check(_ sample: String) throws {
        let shown = try open(sample)
        keepPicture(sample)
        checkInside(shown, [("the time", board.staticTexts["card.timeleft"].firstMatch), ("Deny", board.buttons["card.deny"].firstMatch),
                            ("Approve", board.buttons["card.approve"].firstMatch)])
        close()
    }

    /// Opens the card, and gives the part of it that iOS shows.
    private func open(_ sample: String, isSecondTry: Bool = false) throws -> XCUIElement {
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
        let deny = board.buttons["card.deny"].firstMatch
        XCTAssertTrue(deny.waitForExistence(timeout: 30), "no card")
        waitUntilStill(deny)
        // On a busy Mac, iOS can take the first touch for the rest of the long press. The card then flies down and closes,
        // as after a swipe. This touch is on no button, so the app has nothing to answer, and cannot close the card itself.
        board.staticTexts["card.timeleft"].firstMatch.tap()
        if deny.waitForNonExistence(timeout: 1) {
            XCTAssertFalse(isSecondTry, "a touch on the time closes the card")
            // Many of these in the results are a fault to look at, also when each test passes.
            XCTContext.runActivity(named: "RETRY: iOS closed the card \(sample) at a touch on the time") { _ in keepPicture("retry.\(sample)") }
            print("RETRY \(name): iOS closed the card \(sample) at a touch on the time")
            return try open(sample, isSecondTry: true)
        }
        return shown
    }

    private func waitUntilStill(_ e: XCUIElement) {
        var last = CGRect.null
        let still = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            defer { last = e.frame }
            return e.frame == last
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [still], timeout: 30), .completed, "the card still moves")
    }

    private func keepPicture(_ name: String) {
        let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        picture.name = name
        picture.lifetime = .keepAlways
        add(picture)
    }

    private func checkInside(_ shown: XCUIElement, _ parts: [(String, XCUIElement)]) {
        for (name, e) in parts {
            XCTAssertTrue(e.exists, "\(name) is not there")
            XCTAssertGreaterThanOrEqual(e.frame.minY, shown.frame.minY, name)
            // The card ends 16 points under its buttons, and iOS draws it at 0.92 of its size or more. With less
            // under them, iOS cut off the end of the card.
            XCTAssertLessThanOrEqual(e.frame.maxY + 14, shown.frame.maxY, "iOS cuts off the card at \(name)")
        }
    }

    /// Outside of the card, so that it closes.
    private func close() { board.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.97)).tap() }
}
#endif
