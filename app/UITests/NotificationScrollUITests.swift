#if DEBUG && targetEnvironment(simulator)
import XCTest

/// The rows of the real notification card: up with a finger, and back to the first row with the button.
/// The rows must not all fit, so set a large text size first, for example
/// `xcrun simctl ui <device> content_size extra-extra-extra-large`.
@MainActor
final class NotificationScrollUITests: XCTestCase {
    private let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    private var card: XCUIElement { board.descendants(matching: .any)["notification-expanded-view"].firstMatch }
    private var top: XCUIElement { board.buttons["card.top"].firstMatch }

    override func setUp() { continueAfterFailure = false }

    func testBackToTopCommit() { checkBack("commit") }
    func testBackToTopUnknownHost() { checkBack("unknownHost") }

    /// The reason for the button. When this fails on a new iOS, the card may not need the button any more.
    func testDragDownClosesTheCard() {
        open("commit")
        let rows = self.rows
        drag(from: rows.maxY - 30, to: rows.minY + 20)
        XCTAssertTrue(card.exists, "a drag up closed the card")
        drag(from: rows.midY - 80, to: rows.midY + 150)
        XCTAssertTrue(card.waitForNonExistence(timeout: 5), "the card stays open now")
    }

    private func checkBack(_ sample: String) {
        open(sample)
        let rows = self.rows, row = card.scrollViews.allElementsBoundByIndex.last!.staticTexts.firstMatch, start = row.frame
        XCTAssertTrue(rows.contains(CGPoint(x: start.midX, y: start.midY)), "the first row is not on the screen")
        XCTAssertFalse(top.exists, "the button shows at the first row")
        drag(from: rows.maxY - 30, to: rows.minY + 20)
        XCTAssertTrue(top.waitForExistence(timeout: 5), "no button to go back")
        XCTAssertEqual(top.label, "Back to top")
        XCTAssertLessThan(row.frame.minY, start.minY - 5, "the rows did not scroll")
        top.tap()
        XCTAssertTrue(top.waitForNonExistence(timeout: 5), "the button stays")
        XCTAssertTrue(card.exists, "the card closed")
        XCTAssertEqual(row.frame.minY, start.minY, accuracy: 1, "the first row is not back")
        board.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.97)).tap()
    }

    /// The part that scrolls. The first scroll view is the one of iOS, around the whole card.
    private var rows: CGRect { card.scrollViews.allElementsBoundByIndex.last?.frame ?? .zero }

    private func open(_ sample: String) {
        let app = XCUIApplication()
        app.launchArguments = ["-gallery", "notify", "-gallery-banner", sample]
        app.launch()
        let allow = board.buttons["Allow"], banner = board.descendants(matching: .any)["NotificationShortLookView"].firstMatch
        let first = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in allow.exists || banner.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [first], timeout: 30), .completed, "no banner")
        if allow.exists { allow.tap() }
        XCTAssertTrue(banner.waitForExistence(timeout: 30), "no banner")
        banner.press(forDuration: 1.5)
        let deny = board.buttons["card.deny"].firstMatch
        XCTAssertTrue(deny.waitForExistence(timeout: 30), "no card")
        var last = CGRect.null
        let still = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            defer { last = deny.frame }
            return deny.frame == last
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [still], timeout: 30), .completed, "the card still moves")
    }

    private func drag(from: CGFloat, to: CGFloat) {
        let zero = board.coordinate(withNormalizedOffset: .zero), x = board.frame.midX
        zero.withOffset(CGVector(dx: x, dy: from)).press(forDuration: 0.05, thenDragTo: zero.withOffset(CGVector(dx: x, dy: to)),
                                                        withVelocity: 600, thenHoldForDuration: 0.05)
    }
}
#endif
