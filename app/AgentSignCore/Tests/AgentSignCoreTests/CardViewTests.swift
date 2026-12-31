#if os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import AgentSignCore

/// The drawn card, in a window that nobody sees: what moves, what fits, and what a reader gets.
@MainActor
final class CardViewTests: XCTestCase {
    private let checks = CheckHardeningTests()
    private var fingerprint: String { try! SSHPublicKey(blob: checks.core.hostBlob).fingerprint }

    struct Element {
        var id: String
        var label: String
        var frame: CGRect
        var isEnabled: Bool
    }

    struct Drawn {
        var size: CGSize
        /// How it looks, without the system parts.
        var picture: NSBitmapImageRep?
        var elements: [Element]
        func frame(_ id: String) -> CGRect? { elements.first { $0.id == id }?.frame }
    }

    private final class Host {
        var state: CardState
        var said: [Bool] = []
        init(_ s: CardState) { state = s }
    }

    private func state(_ phase: RequestPhase = .ready, change: (inout CardState) -> Void = { _ in }) -> CardState {
        var s = CardState(phase: phase, timeLeft: 48, now: Date(timeIntervalSince1970: 0))
        change(&s)
        return s
    }

    /// Draws the card with its own answers to `warningsSeen`, until it is quiet.
    private func draw(_ v: Review?, space: CGFloat = .infinity, said: ((Bool) -> Void)? = nil, change: (inout CardState) -> Void = { _ in }) -> Drawn {
        let model = CardModel(v, relay: "build-vm", state: state(change: change), words: .mac)
        let view = ApprovalCardView(model, space: space, actions: CardActions(warningsSeen: { said?($0) }))
        return Self.draw(view)
    }

    /// Draws a view in a window that nobody sees, until it is quiet.
    static func draw(_ view: some View) -> Drawn {
        let app = NSApplication.shared
        // SwiftUI makes its accessibility elements only for a reader.
        _ = app.perform(Selector(("accessibilitySetValue:forAttribute:")), with: true, with: "AXEnhancedUserInterface")
        let window = NSWindow(contentRect: CGRect(x: -20_000, y: -20_000, width: 460, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view.environment(\.lessMotion, true))
        window.contentView = host
        window.setContentSize(host.fittingSize)
        window.orderFrontRegardless()
        for _ in 0..<4 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            window.setContentSize(host.fittingSize)
        }
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        let picture = host.bitmapImageRepForCachingDisplay(in: host.bounds)
        if let picture { host.cacheDisplay(in: host.bounds, to: picture) }
        return Drawn(size: host.fittingSize, picture: picture, elements: elements(host, top: window.frame.maxY))
    }

    /// Every element in the order of a reader. The frames count from the top of the card.
    private static func elements(_ root: NSObject, top: CGFloat) -> [Element] {
        var out: [Element] = []
        func ask(_ e: NSObject, _ name: String, _ getter: String? = nil) -> Any? {
            e.responds(to: Selector((getter ?? name))) ? e.value(forKey: name) : nil
        }
        func walk(_ e: NSObject, _ depth: Int) {
            guard depth < 60 else { return }
            let frame = (ask(e, "accessibilityFrame") as? NSValue)?.rectValue ?? .zero
            let words = ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].compactMap { ask(e, $0) as? String }
            out.append(Element(id: ask(e, "accessibilityIdentifier") as? String ?? "", label: words.first { !$0.isEmpty } ?? "",
                               frame: CGRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height),
                               isEnabled: ask(e, "accessibilityEnabled", "isAccessibilityEnabled") as? Bool ?? false))
            for child in ask(e, "accessibilityChildren") as? [NSObject] ?? [] { walk(child, depth + 1) }
        }
        walk(root, 0)
        return out
    }

    // MARK: Nothing moves

    func testATimeAndItsSwitchMoveNothing() throws {
        let v = checks.cert("yk-ca")
        let ids = v.durations.map { "card.time.\($0)" } + ["card.details", "card.timeleft", "card.deny", "card.approve"]
        let first = draw(v)
        for id in ids { XCTAssertGreaterThan(try XCTUnwrap(first.frame(id), id).height, 0, id) }
        for time in v.durations {
            for on in [false, true] {
                let d = draw(v) { s in
                    s.choices.pick(time)
                    if let danger = Danger.access(time) { s.choices.set(danger, on) }
                }
                XCTAssertEqual(d.size, first.size, "\(time) \(on)")
                for id in ids { XCTAssertEqual(d.frame(id), first.frame(id), "\(id) at \(time) \(on)") }
            }
        }
    }

    func testASwitchMovesNothing() {
        let v = checks.login { $0.binds = [self.checks.core.bind(session: self.checks.session, forwarding: true)] }
        let off = draw(v), on = draw(v) { $0.choices.set(.unknownHost, true); $0.choices.set(.forwardedAgent, true) }
        XCTAssertEqual(off.elements.first { $0.id == "card.approve" }?.isEnabled, false)
        XCTAssertEqual(on.elements.first { $0.id == "card.approve" }?.isEnabled, true)
        XCTAssertEqual(off.size, on.size)
        for id in ["card.switch.1", "card.switch.2", "card.trust", "card.deny", "card.approve"] {
            XCTAssertNotNil(off.frame(id), id)
            XCTAssertEqual(off.frame(id), on.frame(id), id)
        }
    }

    func testTheKeyboardMovesNothing() {
        let v = checks.login(pins: [fingerprint: "web-01"])
        let off = draw(v), on = draw(v) { $0.hasKeyboard = true }
        XCTAssertEqual(off.size, on.size)
        for id in ["card.details", "card.deny", "card.approve"] { XCTAssertEqual(off.frame(id), on.frame(id), id) }
    }

    /// The first second and the low time must not change the height either. When no button is left, the card has no
    /// gap in their place.
    func testTheCardIsShorterOnlyWithoutButtons() {
        let v = checks.login(pins: [fingerprint: "web-01"])
        let ready = draw(v).size
        XCTAssertEqual(draw(v) { $0.phase = .notReady }.size, ready)
        XCTAssertEqual(draw(v) { $0.timeLeft = 9 }.size, ready)
        XCTAssertGreaterThanOrEqual(draw(v) { $0.phase = .denyNotSent }.size.height, ready.height)
        for p in [RequestPhase.sending(.deny), .denied] { XCTAssertLessThan(draw(v) { $0.phase = p }.size.height, ready.height, "\(p)") }
    }

    // MARK: Room

    func testTheButtonsStayInALittleRoom() throws {
        let long = String(repeating: "A long line of a message. ", count: 400)
        let reviews = [checks.git(checks.commit("Subject\n\n\(long)\n", author: "\(long) <a@x> 1 +0000")),
                       checks.login(user: "a b") { $0.binds = [self.checks.core.bind(session: self.checks.session, forwarding: true)] }]
        for v in reviews {
            for space: CGFloat in [300, 480, 700] {
                let d = draw(v, space: space) { $0.choices.showDetails = true }
                XCTAssertLessThanOrEqual(d.size.height, space + 0.5)
                for id in ["card.deny", "card.approve"] {
                    let f = try XCTUnwrap(d.frame(id))
                    XCTAssertGreaterThanOrEqual(f.height, Theme.Size.button)
                    XCTAssertGreaterThan(f.minY, 0)
                    XCTAssertLessThanOrEqual(f.maxY, d.size.height)
                }
            }
        }
    }

    /// The result scrolls before a button would leave the room. The rows keep some of it.
    func testALongErrorDoesNotPushTheButtonsOut() throws {
        let v = checks.git(checks.commit("Subject\n"))
        let long = String(repeating: "The token driver gave a long reason. ", count: 6)
        let free = draw(v) { $0.phase = .signFailed(.other(long)) }, result = try XCTUnwrap(free.frame("card.result")).height
        for space: CGFloat in [180, 220] {
            let d = draw(v, space: space) { $0.phase = .signFailed(.other(long)) }
            XCTAssertLessThanOrEqual(d.size.height, space + 0.5)
            for id in ["card.deny", "card.tryagain"] {
                let f = try XCTUnwrap(d.frame(id), id)
                XCTAssertGreaterThanOrEqual(f.height, Theme.Size.button, id)
                XCTAssertLessThanOrEqual(f.maxY, space - Theme.Size.cardPadding + 0.5, "\(id) at \(space)")
            }
            XCTAssertEqual(try XCTUnwrap(d.frame("card.result")).height, result, accuracy: 1, "the whole text is there, to scroll to")
        }
    }

    func testTheRuleForALongResult() {
        // The rows keep the least height, or their own when that is less.
        XCTAssertEqual(CardFit.result(330, rows: 500, middle: 88, room: 300), 212)
        XCTAssertEqual(CardFit.result(330, rows: 20, middle: 88, room: 300), 280)
        XCTAssertEqual(CardFit.result(330, rows: 0, middle: 88, room: 300), 300)
        // In a little room, both get half.
        XCTAssertEqual(CardFit.result(330, rows: 500, middle: 88, room: 150), 75)
        // A result that fits stays whole.
        XCTAssertEqual(CardFit.result(60, rows: 500, middle: 88, room: 150), 60)
        XCTAssertEqual(CardFit.result(60, rows: 500, middle: 88, room: -10), 0)
    }

    /// When the notices do not fit, the card asks for their end. A switch at the end is enough.
    func testTheCardAsksForTheEndOfTheNotices() {
        func said(_ v: Review, _ space: CGFloat) -> Bool? {
            var last: Bool?
            _ = draw(v, space: space, said: { last = $0 })
            return last
        }
        let amber = checks.login(user: "a b", pins: [fingerprint: "web-01"])
        XCTAssertEqual(said(amber, .infinity), true)
        XCTAssertEqual(said(amber, 260), false)
        XCTAssertEqual(said(checks.login(user: "a b"), 260), false, "the last notice has no switch")
        XCTAssertEqual(said(checks.login(), 260), false, "also with a switch")
        XCTAssertEqual(said(checks.cert(), 260), false, "the times")
        XCTAssertEqual(said(checks.cert(), .infinity), true)
        XCTAssertEqual(said(checks.login(pins: [fingerprint: "web-01"]), 200), true, "no notice, and the act fits")
        XCTAssertEqual(said(checks.login(pins: [fingerprint: "web-01"]), 150), false, "the act does not fit")
        XCTAssertEqual(said(checks.git(checks.commit("Subject")), 150), false, "the subject")
    }

    private final class Live: ObservableObject {
        @Published var model: CardModel
        init(_ m: CardModel) { model = m }
    }

    private struct LiveCard: View {
        @ObservedObject var live: Live
        let space: CGFloat
        let said: (Bool) -> Void
        var body: some View { ApprovalCardView(live.model, space: space, actions: CardActions(warningsSeen: said)).environment(\.lessMotion, true) }
    }

    /// One card that shows `first` and then `then`. What it says about the end of its text, after each of them.
    private func says(_ first: CardModel, then: CardModel, _ space: CGFloat) -> [Bool?] { says([(first, then, space)])[0] }

    /// The same for many cards, each in its own window. They wait at the same time, each as long as one alone.
    private func says(_ cards: [(CardModel, CardModel, CGFloat)]) -> [[Bool?]] {
        @MainActor
        final class Shown {
            let live: Live, window: NSWindow
            var host: NSView?
            var last: Bool?
            init(_ m: CardModel) {
                live = Live(m)
                window = NSWindow(contentRect: CGRect(x: -20_000, y: -20_000, width: 460, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
            }
        }
        let shown = cards.map { first, _, space -> Shown in
            let s = Shown(first)
            s.host = NSHostingView(rootView: LiveCard(live: s.live, space: space) { [weak s] in s?.last = $0 })
            s.window.contentView = s.host
            s.window.orderFrontRegardless()
            return s
        }
        defer { for s in shown { s.window.orderOut(nil); s.window.contentView = nil } }
        var said = cards.map { _ in [Bool?]() }
        for step in [cards.map { $0.0 }, cards.map { $0.1 }] {
            for (s, m) in zip(shown, step) { s.live.model = m }
            for _ in 0..<5 {
                for s in shown { if let host = s.host { s.window.setContentSize(host.fittingSize) } }
                RunLoop.main.run(until: Date().addingTimeInterval(0.06))
            }
            for i in shown.indices { said[i].append(shown[i].last) }
        }
        return said
    }

    private func model(_ v: Review, change: (inout CardState) -> Void = { _ in }) -> CardModel {
        CardModel(v, relay: "build-vm", state: state(change: change), words: .mac)
    }

    /// An error is higher than the time, so a card that was whole gets compact. Its act was on the screen, and that counts.
    func testAnErrorDoesNotMakeTheCardUnseen() {
        let v = checks.git(checks.commit(String(repeating: "word ", count: 50)))
        let error = String(repeating: "The token driver gave a long reason. ", count: 6)
        let ready = model(v), failed = model(v) { $0.phase = .signFailed(.other(error)) }
        var smaller = 0
        let spaces = Array(stride(from: CGFloat(380), through: 500, by: 20))
        let said = says(spaces.map { (ready, failed, $0) } + spaces.map { (failed, failed, $0) })
        for (i, space) in spaces.enumerated() {
            let (before, after) = (said[i], said[i + spaces.count])
            guard before[0] == true else { continue }
            if after[1] == false { smaller += 1 }
            XCTAssertEqual(before[1], true, "\(space)")
        }
        XCTAssertGreaterThan(smaller, 0, "no room where the error hides the act")
    }

    /// Other text must be seen again, at its own place. It does not matter what the card showed before.
    func testNewTextMustBeSeenAtItsNewPlace() {
        let known = checks.login(pins: [fingerprint: "web-01"]), amber = checks.login(user: "a b", pins: [fingerprint: "web-01"])
        let pairs = [("warning", model(known), model(amber)), ("no warning", model(amber), model(known))]
        for (name, first, then) in pairs {
            var results: Set<Bool> = []
            let spaces = Array(stride(from: CGFloat(180), through: 460, by: 70))
            let said = says(spaces.map { (then, then, $0) } + spaces.map { (first, then, $0) })
            for (i, space) in spaces.enumerated() {
                let fresh = said[i][1]
                XCTAssertEqual(said[i + spaces.count][1], fresh, "\(name) at \(space)")
                if let fresh { results.insert(fresh) }
            }
            XCTAssertEqual(results, [true, false], "\(name): the rooms do not cover both answers")
        }
    }

    /// The rest of a long subject goes on under the edge when the owner opens it. This holds in a compact card, and in one
    /// that keeps the act over the rows.
    func testAnOpenedSubjectMustBeSeen() {
        let v = checks.git(checks.commit(String(repeating: "word ", count: 600)))
        let closed = model(v), open = model(v) { $0.choices.subjectOpened = true }
        var wasSeen = 0
        let spaces = Array(stride(from: CGFloat(260), through: 620, by: 90))
        for (space, said) in zip(spaces, says(spaces.map { (closed, open, $0) })) {
            if said[0] == true { wasSeen += 1 }
            XCTAssertEqual(said[1], false, "\(space)")
        }
        XCTAssertGreaterThan(wasSeen, 1, "the closed subject was never on the screen")
        XCTAssertEqual(says(closed, then: open, 4000), [true, true], "with room for all of it")
    }

    /// Two buttons of one width need room for the longer text twice. Else they stand one under the other.
    func testARowOfEqualButtonsAsksForItsLongestText() {
        func width(_ v: some View) -> CGFloat { NSHostingView(rootView: v).fittingSize.width }
        let row = SharedRow(gap: 10) {
            Color.clear.frame(width: 40, height: 10)
            Color.clear.frame(width: 100, height: 10)
        }
        XCTAssertEqual(width(row.fixedSize()), 210)
    }

    func testTheRuleForTheRoom() {
        let h = CardFit.Heights(header: 40, top: 200, footer: 110)
        XCTAssertEqual(CardFit(h, middle: 88, space: 438), .full)
        XCTAssertEqual(CardFit(h, middle: 88, space: 437), .compact)
        // A smaller act after a tap does not bring the full form back.
        XCTAssertEqual(CardFit.compact.after(.init(header: 40, top: 50, footer: 110), middle: 88, space: 437), .compact)
        XCTAssertEqual(CardFit.full.after(.init(header: 40, top: 300, footer: 110), middle: 88, space: 437), .compact)
    }

    // MARK: Whole texts

    func testPiecesLoseNothing() {
        let words = String(repeating: "word ", count: 2000), solid = String(repeating: "x", count: 5001)
        for lines in [[""], ["a"], [words], [solid], ["a", words, "", solid, "b"], (0..<500).map { "line \($0)" }] {
            let pieces = LongText.pieces(lines)
            XCTAssertEqual(pieces.joined().filter { $0 != "\n" }, lines.joined())
            XCTAssertTrue(pieces.allSatisfy { $0.count <= LongText.maxCharacters })
        }
        XCTAssertEqual(LongText.pieces(["a", "", "b"]), ["a\n\nb"])
    }

    /// A long word breaks with no hyphen, and only the drawing changes.
    func testALongWordCanBreak() {
        XCTAssertEqual(LongText.breakable("Ada <ada@example.com>", over: 24), "Ada <ada@example.com>")
        XCTAssertEqual(LongText.breakable("authentication <ada@example.com>", over: 24, signed: 12), "authentication <ada@\u{200B}example.\u{200B}com>")
        XCTAssertEqual(LongText.breakable("Ada <ada@example.com>", over: 12), "Ada <ada@\u{200B}example.\u{200B}com>")
        XCTAssertEqual(LongText.breakable("timer", over: 3), "t\u{200B}i\u{200B}m\u{200B}e\u{200B}r\u{200B}")
        XCTAssertEqual(LongText.breakable("المؤقت", over: 3), "المؤقت", "its letters join")
        let long = String(repeating: "x", count: 40) + " a/b\n" + String(repeating: "a-", count: 20)
        XCTAssertEqual(LongText.breakable(long, over: 24).replacingOccurrences(of: "\u{200B}", with: ""), long)
    }

    /// The relay can send 1 MiB. A card that hangs cannot be denied.
    func testAHugeMessageDrawsQuickly() {
        let v = checks.git(checks.commit("Subject\n\n" + String(repeating: "word ", count: 150_000) + "\n" + String(repeating: "x\n", count: 50_000)))
        let start = Date()
        let d = draw(v, space: 600) { $0.choices.showDetails = true }
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        XCTAssertNotNil(d.frame("card.deny"))
    }

    func testTheCountOfHiddenLines() {
        XCTAssertEqual(FoldedText.hiddenLines(of: 3, limit: 6, drawn: 4, measured: 10, of: 10), 0)
        XCTAssertEqual(FoldedText.hiddenLines(of: 200, limit: 6, drawn: 6, measured: 10, of: 10), 194)
        XCTAssertEqual(FoldedText.hiddenLines(of: 1, limit: 6, drawn: 9, measured: 10, of: 10), 3)
        XCTAssertEqual(FoldedText.hiddenLines(of: 1, limit: 6, drawn: 50, measured: 3000, of: 6000), 94)
    }

    func testFingerprintsAndHashesBreakInOnePlace() {
        XCTAssertEqual(MachineText.lines(checks.objectID), "\(checks.objectID.prefix(20))\n\(checks.objectID.suffix(20))")
        let f = fingerprint
        XCTAssertEqual(MachineText.lines(f), "\(f.prefix(32))\n\(f.dropFirst(32))")
    }

    // MARK: For a reader

    func testTheOrderOfVoiceOver() throws {
        let d = draw(checks.login())
        let order = ["SSH login, build-vm", "Log in to an unknown host as root", "Unknown host key. ", "I expect a new host", "From, dev on build-vm", "Host key, ", "Trust this key…",
                     "Reported details", "Reported: Agent, Claude Code, ~/project", "Reported: Host, server", "Show details", "48 seconds left", "Deny", "Approve login"]
        var from = 0
        for text in order {
            let i = try XCTUnwrap(d.elements[from...].firstIndex { $0.label.hasPrefix(text) }, "\(text) is missing, or comes too early: \(d.elements.map(\.label))")
            from = i + 1
        }
    }

    /// The compiler keeps a claim off the surface. This asks the compiler.
    func testAClaimDoesNotCompileAsACheckedRow() throws {
        // The real path, as the build wrote it into its modules: the compiler takes a module from one path only.
        let build = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().resolvingSymlinksInPath()
        let modules = build.appendingPathComponent("Modules")
        guard FileManager.default.fileExists(atPath: modules.path) else { throw XCTSkip("no modules beside the tests") }
        // One run of the compiler for all lines: each run loads SwiftUI again.
        let good = ["_ = CheckedRow(\"Host\", \"web-01\")", "_ = ClaimRow(\"Host\", claim)",
                    "let f = { @MainActor in FactGroup([CheckedRow(\"Host\", \"web-01\")]) }"]
        let bad = ["_ = CheckedRow(\"Host\", claim)", "let g = { @MainActor in FactGroup([ClaimRow(\"Host\", claim)]) }"]
        let lines = ["import AgentSignCore", "let claim = Claim(\"web-01\")!"] + good + bad
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("claim-\(UUID().uuidString).swift")
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        p.arguments = ["swiftc", "-typecheck", "-swift-version", "5", "-I", modules.path, "-target", "x86_64-apple-macosx14.0",
                       // The build of the tests has SwiftUI ready there. The compiler takes it only with the C flags of that build.
                       "-module-cache-path", build.appendingPathComponent("ModuleCache").path, "-Xcc", "-fPIC", "-Xcc", "-g", file.path]
        #if arch(arm64)
        p.arguments?[7] = "arm64-apple-macosx14.0"
        #endif
        p.standardError = out
        try p.run()
        let said = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        // "<file>:<line>:<column>: error: ...". An error with no line, such as a missing module, has the line 0.
        let refused = said.split(separator: "\n").filter { $0.contains("error:") && !$0.hasPrefix(" ") }.map { e -> Int in
            let parts = e.components(separatedBy: file.lastPathComponent + ":")
            return parts.count == 2 ? Int(parts[1].prefix { $0.isNumber }) ?? 0 : 0
        }
        XCTAssertEqual(Set(refused), Set(lines.indices.suffix(bad.count).map { $0 + 1 }), said)
    }

    // MARK: Keyboard

    func testTheControlsInTheirOrder() {
        let v = checks.login { $0.binds = [self.checks.core.bind(session: self.checks.session, forwarding: true)] }
        let model = { (change: (inout CardState) -> Void) in CardModel(v, relay: "build-vm", state: self.state(change: change), words: .mac) }
        XCTAssertEqual(model { _ in }.controls, [.toggle(.unknownHost), .toggle(.forwardedAgent), .trust, .details, .button(.deny)])
        var pressed: [CardModel.Button.Action] = [], set: [Danger] = []
        let actions = CardActions(press: { pressed.append($0) }, set: { d, on in if on { set.append(d) } })
        actions.activate(.button(.approve), on: model { _ in })
        XCTAssertEqual(pressed, [], "not ready")
        actions.activate(.toggle(.unknownHost), on: model { _ in })
        XCTAssertEqual(set, [.unknownHost])
        actions.activate(.button(.approve), on: model { $0.choices.set(.unknownHost, true); $0.choices.set(.forwardedAgent, true) })
        XCTAssertEqual(pressed, [.approve])
        actions.activate(.button(.approve), on: model { $0.phase = .denied })
        XCTAssertEqual(pressed, [.approve], "the request is over")
    }
}
#endif
