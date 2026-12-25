import XCTest
@testable import AgentSignCore

/// The card in a notification must not be higher than iOS shows, or Deny and Approve are cut off.
final class NotificationSpaceTests: XCTestCase {
    /// What iOS showed of a card that was too high, in points of the card.
    private let measured: [(system: String, screen: CGFloat, shown: CGFloat)] = [
        ("26.5", 667, 514), ("26.5", 812, 564), ("26.5", 844, 590), ("26.5", 874, 601), ("26.5", 932, 660), ("26.5", 956, 676),
        ("27.2.1", 874, 566),
    ]

    func testTheCardIsNeverHigherThanIOSShows() {
        for m in measured {
            // iOS 27 shows 6% less than iOS 26.5 on the one screen that has both, so 5% must be left everywhere.
            XCTAssertLessThanOrEqual(NotificationSpace.height(screen: m.screen), m.shown * 0.95, "iOS \(m.system), a screen of \(m.screen)")
        }
    }

    /// The picture of the cut card, 920 pixels wide for a screen of 402 points. Deny is 104 points wide in the
    /// card and 235 pixels in the picture, and 1280 pixels of the card show.
    func testTheMeasurementOfTheIPhone() throws {
        let shown = 1280 / (235.0 / 104)
        XCTAssertEqual(shown, 566, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(measured.last).shown, shown, accuracy: 1)
    }

    /// The rows must keep some room between the header and the buttons, on the smallest screen too.
    func testTheRowsKeepRoom() {
        XCTAssertGreaterThanOrEqual(NotificationSpace.height(screen: 667), 400)
    }

    func testTheNotificationUsesThisLimit() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let code = try String(contentsOf: app.appendingPathComponent("Content/NotificationViewController.swift"), encoding: .utf8)
        XCTAssertTrue(code.contains("return NotificationSpace.height(screen: screen.bounds.height)"))
        XCTAssertTrue(code.contains("NotificationCard(cards, space: space,"))
        XCTAssertTrue(code.contains("DemoCard(run, space: space,"))
    }
}
