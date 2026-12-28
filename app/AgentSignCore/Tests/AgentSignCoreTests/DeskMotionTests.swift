#if os(macOS)
import AppKit
import LocalAuthentication
import LocalAuthenticationEmbeddedUI
import XCTest
@testable import AgentSignCore

/// What moves on the real panel, and the sound of a new request. The panels are beside the screen.
@MainActor
final class DeskMotionTests: XCTestCase {
    private let screen = CGRect(x: -20_000, y: -20_000, width: 1440, height: 875)
    private let defaults = UserDefaults(suiteName: "desk-motion-tests")!
    private var approver: PanelApprover!
    private var plays = 0
    private var said: [String] = []

    override func setUp() async throws {
        defaults.removePersistentDomain(forName: "desk-motion-tests")
        Theme.lessMotion = false
        plays = 0
        said = []
    }

    override func tearDown() async throws {
        approver?.close()
        Theme.lessMotion = nil
    }

    private func start(sound: Bool = true) {
        approver = PanelApprover(hooks: .init(playsSound: { sound }), screen: screen, defaults: defaults)
        approver.play = { [unowned self] in plays += 1 }
        approver.say = { [unowned self] in said.append($0) }
    }

    private let made = Date()

    private func card(_ id: String, _ phase: RequestPhase = .notReady) -> DeskCard {
        var (request, review) = DeskSampleRequest.make(now: made)
        request.id = id
        return DeskCard(request: request, review: review, relay: "vm", phase: phase, deadline: Date().addingTimeInterval(60))
    }

    /// As DeskSigner asks, from a thread of its own.
    private func ask(_ c: DeskCard) {
        nonisolated(unsafe) let c = c
        let a = approver!
        Thread.detachNewThread { _ = a.ask(c) }
        XCTAssertTrue(until { a.window?.controller.requestID == c.request.id && a.window?.controller.isAsking == true })
    }

    private func until(_ seconds: TimeInterval = 5, _ isTrue: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !isTrue() {
            guard Date() < end else { return false }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        return true
    }

    /// A new person learns from it what a card tells.
    func testTheSampleRequestShowsWhatACardShows() throws {
        let now = Date(timeIntervalSince1970: 1_800_006_060), (request, review) = DeskSampleRequest.make(now: now)
        XCTAssertEqual(review.status, .approvable)
        let m = CardModel(review, relay: request.relay, state: CardState(phase: .ready, timeLeft: 50, now: now), words: .mac)
        XCTAssertEqual(m.files?.count, 2, "checked against real git objects")
        XCTAssertTrue("\(m)".contains("ada on Sample"))
        XCTAssertTrue(m.claims.contains { $0.value.text.contains("Claude Code") })
        XCTAssertThrowsError(try SSHPublicKey(blob: XCTUnwrap(Data(base64Encoded: request.publicKey))), "no key can sign it")
    }

    func testOneSoundForEachRequest() {
        start()
        ask(card("a"))
        XCTAssertEqual(plays, 1)
        // The PIN is a second question on the same card.
        ask(card("a", .pin(.first)))
        XCTAssertEqual(plays, 1)
        // The card was away, and comes again for the same request.
        approver.close()
        XCTAssertNil(approver.window)
        ask(card("a"))
        XCTAssertEqual(plays, 1)
        approver.close()
        ask(card("b"))
        XCTAssertEqual(plays, 2)
    }

    /// Two relays can use one ID, and a relay can use it again for other content. Each such request gets its own
    /// window, so no switch of the owner goes on, and a late word about one never reaches the other.
    func testTheSameIDIsNotTheSameRequest() throws {
        start()
        ask(card("a"))
        var last = try XCTUnwrap(approver.window)
        var otherContent = card("a")
        otherContent.request.remote = "https://github.com/example/other"
        var otherRelay = otherContent
        otherRelay.relay = "vm2"
        for (n, next) in [otherContent, otherRelay].enumerated() {
            last.controller.actions.set(.unknownHost, true)
            XCTAssertFalse(last.controller.state.choices.switches.isEmpty)
            nonisolated(unsafe) let c = next
            let a = approver!
            Thread.detachNewThread { _ = a.ask(c) }
            XCTAssertTrue(until { a.window !== last && a.window?.controller.isAsking == true })
            let new = try XCTUnwrap(a.window)
            XCTAssertTrue(new.controller.state.choices.switches.isEmpty)
            XCTAssertEqual(plays, n + 2)
            a.show(card("a", .waitingForOwner(.biometry))) { _ in }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            XCTAssertEqual(new.controller.card.phase, .notReady, "a word about the other request")
            a.show({ var x = next; x.phase = .waitingForOwner(.biometry); return x }()) { _ in }
            XCTAssertTrue(until { new.controller.card.phase == .waitingForOwner(.biometry) })
            XCTAssertEqual(showTouchID(LAContext(), "a"), false)
            last = new
        }
    }

    func testNoSoundWithTheSettingOff() {
        start(sound: false)
        ask(card("a"))
        XCTAssertEqual(plays, 0)
    }

    /// After Approve the panel gets small step by step. Its middle does not move.
    func testTheWayToTheSmallPanel() throws {
        start()
        ask(card("a"))
        let panel = try XCTUnwrap(approver.window?.panel), first = panel.frame
        XCTAssertEqual(first.width, Theme.Size.cardWidth)
        approver.show(card("a", .waitingForOwner(.yubiKey))) { _ in }
        var frames: [CGRect] = []
        XCTAssertTrue(until {
            if frames.last != panel.frame { frames.append(panel.frame) }
            return panel.frame.width == Theme.Size.smallPanelWidth
        })
        // A slow Mac draws few steps, so their number says nothing. Each one is on the way. The width has whole points,
        // and one point of it is 4 points of the height.
        let last = try XCTUnwrap(frames.last)
        XCTAssertTrue(frames.contains { $0.width < first.width && $0.width > last.width }, "it went there in one step")
        for f in frames {
            let part = Double((first.width - f.width) / (first.width - last.width))
            XCTAssertEqual(f.height, DeskPlace.between(first, last, part).height, accuracy: 8)
            XCTAssertEqual(f.midY, first.midY, accuracy: 1)
            XCTAssertEqual(f.midX, first.midX, accuracy: 0.5)
        }
        XCTAssertEqual(frames.map(\.width), frames.map(\.width).sorted(by: >))
        XCTAssertEqual(frames.map(\.height), frames.map(\.height).sorted(by: >))
    }

    private func showTouchID(_ c: LAContext, _ id: String) -> Bool? {
        nonisolated(unsafe) var answer: Bool?
        nonisolated(unsafe) let card = card(id)
        let a = approver!
        Thread.detachNewThread { let shown = a.showTouchID(c, for: card); DispatchQueue.main.async { answer = shown } }
        _ = until { answer != nil }
        return answer
    }

    private func touchIDViews() -> [LAAuthenticationView] {
        func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }
        return approver.window?.panel.contentView.map(all)?.compactMap { $0 as? LAAuthenticationView } ?? []
    }

    /// macOS opens no window of its own only while the view of this context is on the screen.
    func testTouchIDIsOnTheSmallPanel() {
        start()
        let c = LAContext()
        XCTAssertEqual(showTouchID(c, "a"), false, "no panel")
        ask(card("a"))
        XCTAssertEqual(showTouchID(c, "a"), false, "the card asks for no finger yet")
        approver.show(card("a", .waitingForOwner(.biometry))) { _ in }
        XCTAssertEqual(showTouchID(c, "b"), false, "another request")
        XCTAssertEqual(showTouchID(c, "a"), true)
        XCTAssertEqual(touchIDViews().map(\.context), [c])
        XCTAssertNotNil(touchIDViews().first?.window)
        XCTAssertEqual(approver.window?.controller.model.footer.buttons.map(\.action), [.cancel])
        // It stays while the seconds count.
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        XCTAssertEqual(said.count, 2)
        XCTAssertEqual(said.last, "Use Touch ID. Press Escape to cancel.")
        XCTAssertEqual(touchIDViews().map(\.context), [c])
        approver.show(card("a", .sending(.approve))) { _ in }
        XCTAssertTrue(until { touchIDViews().isEmpty })
    }

    /// macOS reads the finger only while the panel has the keyboard, so the panel takes it for that time.
    func testThePanelHasTheKeyboardWhileTouchIDWaits() throws {
        start()
        ask(card("a"))
        let w = try XCTUnwrap(approver.window), c = w.controller
        XCTAssertFalse(w.panel.isKeyWindow)
        var pressed: [CardModel.Button.Action] = []
        approver.show(card("a", .waitingForOwner(.biometry))) { pressed.append($0) }
        XCTAssertEqual(showTouchID(LAContext(), "a"), true)
        XCTAssertTrue(until { w.panel.isKeyWindow })
        XCTAssertEqual(c.focus, .button(.cancel))
        XCTAssertEqual(c.model.footer.buttons.first?.keys, [.esc])
        c.key(.enter)
        c.key(.other)
        XCTAssertEqual(pressed, [], "Return is not for this panel")
        // The owner types on, for another app.
        c.key(.space)
        c.key(.other)
        c.key(.space)
        XCTAssertEqual(pressed, [])
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        c.key(.space)
        XCTAssertEqual(pressed, [.cancel])
        pressed = []

        // Another app takes the keyboard. A click on the panel starts Touch ID again.
        w.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        XCTAssertTrue(until { c.model.footer.result?.words.sentence?.hasPrefix("Click here first.") == true })
        c.clickedCard()
        XCTAssertTrue(w.panel.isKeyWindow)
        XCTAssertTrue(until { c.model.footer.result?.words.sentence?.hasSuffix("s left") == true && !c.state.needsClick })

        c.key(.escape)
        XCTAssertEqual(pressed, [.cancel])
        // The full card comes back as it was before: without the keyboard.
        ask(card("a"))
        XCTAssertTrue(until { !w.panel.isKeyWindow })
        XCTAssertFalse(c.state.hasKeyboard)
        XCTAssertTrue(w.panel.isVisible)
    }

    /// A busy Mac shows the view too late. Then macOS asks in its own window, and the panel stays out of its way.
    func testALateTouchIDViewGoesAway() throws {
        start()
        ask(card("a"))
        let w = try XCTUnwrap(approver.window), a = approver!
        a.showLimit = 0.05
        approver.show(card("a", .waitingForOwner(.biometry))) { _ in }
        nonisolated(unsafe) var answer: Bool?
        nonisolated(unsafe) let same = card("a")
        Thread.detachNewThread { let shown = a.showTouchID(LAContext(), for: same); DispatchQueue.main.async { answer = shown } }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(until { answer != nil })
        XCTAssertEqual(answer, false)
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        XCTAssertNil(w.controller.touchID)
        XCTAssertTrue(touchIDViews().isEmpty)
        XCTAssertFalse(w.panel.isKeyWindow)
        XCTAssertFalse(w.controller.state.needsClick)
    }

    /// A card that the owner clicked keeps the keyboard after Cancel, and gives it back at its end.
    func testCancelLeavesTheKeyboardWhereItWas() throws {
        start()
        ask(card("a"))
        let w = try XCTUnwrap(approver.window)
        w.controller.clickedCard()
        XCTAssertTrue(w.panel.isKeyWindow)
        approver.show(card("a", .waitingForOwner(.biometry))) { _ in }
        XCTAssertEqual(showTouchID(LAContext(), "a"), true)
        ask(card("a"))
        XCTAssertTrue(w.panel.isKeyWindow)
        approver.show(card("a", .waitingForOwner(.biometry))) { _ in }
        XCTAssertEqual(showTouchID(LAContext(), "a"), true)
        approver.show(card("a", .sending(.approve))) { _ in }
        XCTAssertTrue(until { !w.panel.isKeyWindow })
    }

    /// With no button, the panel ends under its last text.
    func testNoGapUnderTheResult() throws {
        Theme.lessMotion = true
        start()
        ask(card("a"))
        let panel = try XCTUnwrap(approver.window?.panel)
        func height(_ p: RequestPhase) -> CGFloat {
            approver.show(card("a", p)) { _ in }
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            return panel.frame.height
        }
        let withButton = height(.waitingForOwner(.yubiKey))
        XCTAssertEqual(height(.waitingForOwner(.biometry)), withButton, accuracy: 1)
        let sending = height(.sending(.approve)), approved = height(.approved)
        XCTAssertLessThan(sending, withButton - Theme.Size.button)
        XCTAssertLessThan(approved, withButton - Theme.Size.button / 2)
    }

    /// The full card comes back to its place, or beside it when the owner moved the small panel.
    func testTheFullCardComesBackToItsPlace() throws {
        start()
        ask(card("a"))
        let panel = try XCTUnwrap(approver.window?.panel), first = panel.frame
        func small() -> Bool {
            approver.show(card("a", .waitingForOwner(.yubiKey))) { _ in }
            return until { panel.frame.width == Theme.Size.smallPanelWidth && panel.frame.height < first.height / 2 }
        }
        XCTAssertTrue(small())
        // Another height keeps the middle too.
        approver.show(card("a", .sending(.approve))) { _ in }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(panel.frame.midY, first.midY, accuracy: 1)
        ask(card("a"))
        XCTAssertTrue(until { panel.frame == first }, "\(panel.frame) is not \(first)")

        XCTAssertTrue(small())
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        panel.setFrameOrigin(NSPoint(x: panel.frame.minX - 100, y: panel.frame.minY - 50))
        ask(card("a"))
        XCTAssertTrue(until { panel.frame.size == first.size && abs(panel.frame.minX - first.minX + 100) <= 1 && abs(panel.frame.minY - first.minY + 50) <= 1 }, "\(panel.frame)")
    }

    /// The way back after Cancel has steps too, also when the panel gives the keyboard back at that moment.
    func testTheWayBackHasSteps() throws {
        start()
        ask(card("a"))
        let panel = try XCTUnwrap(approver.window?.panel), first = panel.frame
        approver.show(card("a", .waitingForOwner(.biometry))) { _ in }
        XCTAssertEqual(showTouchID(LAContext(), "a"), true)
        XCTAssertTrue(until { panel.frame.height < first.height / 2 })
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        ask(card("a"))
        var heights: Set<CGFloat> = []
        let small = panel.frame.height + 1
        XCTAssertTrue(until { heights.insert(panel.frame.height); return panel.frame == first })
        // A slow Mac draws few steps. One on the way is enough.
        XCTAssertTrue(heights.contains { $0 > small && $0 < first.height }, "\(heights.sorted())")
    }

    func testReduceMotionCutsToTheSmallPanel() throws {
        Theme.lessMotion = true
        start()
        ask(card("a"))
        let panel = try XCTUnwrap(approver.window?.panel), first = panel.frame.width
        approver.show(card("a", .waitingForOwner(.yubiKey))) { _ in }
        var widths: Set<CGFloat> = []
        XCTAssertTrue(until {
            widths.insert(panel.frame.width)
            return panel.frame.width == Theme.Size.smallPanelWidth
        })
        XCTAssertEqual(widths, [first, Theme.Size.smallPanelWidth])
    }

    /// The end of a request stays until the next card is there, and then it goes.
    func testTheNextRequestTakesThePlace() throws {
        start()
        ask(card("a"))
        approver.show(card("a", .approved)) { _ in }
        let old = try XCTUnwrap(approver.window)
        XCTAssertTrue(until { old.controller.state.phase == .approved })
        nonisolated(unsafe) let next = card("b")
        let a = approver!
        Thread.detachNewThread { _ = a.ask(next) }
        var wasEmpty = false
        XCTAssertTrue(until {
            if a.window == nil { wasEmpty = true }
            return a.window?.controller.requestID == "b"
        })
        XCTAssertFalse(wasEmpty)
        XCTAssertTrue(old.panel.ignoresMouseEvents, "a click is for the new card")
        XCTAssertTrue(until { !old.panel.isVisible })
        let new = try XCTUnwrap(a.window?.panel)
        XCTAssertTrue(until { new.alphaValue == 1 && abs(new.frame.midX - screen.midX) <= 0.5 })
    }

    /// The next request ended while it waited, so the old card closes itself as always.
    func testTheEndStillClosesWhenTheNextRequestIsGone() throws {
        start()
        ask(card("a"))
        approver.show(card("a", .approved)) { _ in }
        let old = try XCTUnwrap(approver.window)
        XCTAssertTrue(until { old.controller.state.phase == .approved })
        nonisolated(unsafe) let next = card("b")
        let a = approver!
        Thread.detachNewThread { _ = a.ask(next) }
        XCTAssertTrue(until { old.controller.waitsForNext })
        a.dismiss()
        XCTAssertTrue(until { !old.panel.isVisible })
        XCTAssertNil(a.window)
    }

    func testBetween() {
        let a = CGRect(x: 100, y: 200, width: 460, height: 401), b = CGRect(x: 150, y: 420, width: 360, height: 181)
        XCTAssertEqual(DeskPlace.between(a, b, 0), a)
        XCTAssertEqual(DeskPlace.between(a, b, 1), b)
        for part in stride(from: 0.0, through: 1, by: 0.07) {
            let f = DeskPlace.between(a, b, part)
            XCTAssertEqual(f.maxY, 601)
            XCTAssertEqual(f.midX, 330, accuracy: 0.5, "on whole points")
            XCTAssertEqual(f, f.integral)
        }
    }
}
#endif
