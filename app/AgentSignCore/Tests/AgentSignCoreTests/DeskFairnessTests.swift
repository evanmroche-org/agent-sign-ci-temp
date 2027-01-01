#if os(macOS)
import Foundation
import XCTest
@testable import AgentSignCore

/// One relay must not take the screen, or the log, from the others.
final class DeskFairnessTests: XCTestCase {
    let q = DeskQueueTests()

    override func setUpWithError() throws { try q.setUpWithError() }
    override func tearDown() { q.tearDown() }

    // MARK: The card turn

    /// The requests of one relay all end first. The other relay still gets the next turn.
    func testManyShortRequestsDoNotKeepAnotherRelayAway() async throws {
        let busy = try q.relay("busy"), good = try q.relay("good")
        let d = q.desk(), hold = DispatchSemaphore(value: 0)
        q.owner.onAsk = { r in if r.title == "first" { hold.wait() }; return .approved }
        q.add("first", to: busy, subject: "first")
        d.startPolls()
        try await q.wait("the first card") { self.q.owner.cardCount == 1 }
        for i in 1...4 { q.add("b\(i)", to: busy, subject: "b\(i)", seconds: 40 - i) }
        q.add("good", to: good, subject: "good", seconds: 60)
        try await q.wait("all wait", polls: d) { self.q.owner.locked { self.q.owner.othersWaiting.last } == 5 }
        hold.signal()
        try await q.wait("the end") { self.q.state("b1", busy) == "approved" }
        XCTAssertEqual(q.owner.titles, ["first", "good", "b4", "b3", "b2", "b1"])
    }

    /// Requests that ended before their turn took no time, so they cost their relay nothing.
    func testATurnWithNoCardKeepsThePlace() async throws {
        let turn = CardTurn(), order = DispatchQueue(label: "order")
        nonisolated(unsafe) var got: [String] = []
        await turn.acquire(relay: "a", expires: Date())
        var tasks: [Task<Void, Never>] = []
        for (i, (name, relay)) in [("dead", "b"), ("live", "b"), ("later", "b"), ("c", "c")].enumerated() {
            tasks.append(Task {
                await turn.acquire(relay: relay, expires: Date().addingTimeInterval(Double(i) * 10))
                order.sync { got.append(name) }
                await turn.release(neverShown: name == "dead")
            })
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        await turn.release()
        for t in tasks { await t.value }
        XCTAssertEqual(order.sync { got }, ["dead", "live", "c", "later"])
    }

    // MARK: An old answer

    /// Somebody between this Mac and the relay can keep a signed list, and send it again a day later.
    func testARequestThatEndedLongAgoGetsNoCard() async throws {
        let a = try q.relay("a")
        q.add("old", to: a, seconds: 60, age: 24 * 3600)
        q.add("new", to: a, subject: "new")
        _ = await q.desk().pollOnce()
        XCTAssertEqual(q.owner.titles, ["new"])
        XCTAssertEqual(q.state("old", a), "pending")
    }

    // MARK: The log

    private func isClean(_ line: String) -> Bool { line.utf8.count < 5_000 && !line.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F } }

    /// The relay chooses the text of its errors. A text that changes each time is no news.
    func testTheErrorsOfARelayDoNotFillTheLog() async throws {
        let h = try q.relay("vm"), d = q.desk()
        for path in ["/v1/requests", "/v1/presence"] {
            var n = 0
            FakeRelays.locked { h.script = { c in
                guard c.path == path else { return nil }
                n += 1
                return .json(500, try! JSONEncoder().encode(["error": "\(n)\nsecond line\u{1b}[2J" + String(repeating: "x", count: 1_000_000)]))
            } }
            var lines: [String] = []
            for _ in 0..<5 { lines += await d.pollOnce() }
            lines.removeAll { $0.hasSuffix("at the desk") }
            XCTAssertEqual(lines.count, 1, path)
            XCTAssertTrue(lines.allSatisfy(isClean), path)
        }
    }

    /// The same for the reason that a request ended.
    func testTheReasonOfAnEndIsCutInTheLog() async throws {
        let h = try q.relay("vm")
        q.add("one", to: h)
        q.owner.onAsk = { [owner = q.owner] _ in
            FakeRelays.locked {
                h.requests[rid("one")]?.state = "failed"
                h.requests[rid("one")]?.result = "x\nsecond line " + String(repeating: "y", count: 1_000_000)
            }
            owner.waitForDismiss(10)
            return .timedOut
        }
        let lines = await q.desk().pollOnce()
        XCTAssertTrue(lines.contains { $0.contains("second line") }, "\(lines.map { $0.prefix(200) })")
        XCTAssertTrue(lines.allSatisfy(isClean))
    }

    /// What the relay said must not push the warning of the desk off the line.
    func testTheWarningAboutASignatureStaysOnTheLine() async throws {
        let h = try q.relay("vm")
        q.add("one", to: h)
        FakeRelays.locked { h.script = { c in
            guard c.path.hasSuffix("/answer"), var r = h.requests[rid("one")] else { return nil }
            r.state = "failed"
            r.result = String(repeating: "y", count: 100_000)
            return .json(409, try! JSONEncoder().encode(r))
        } }
        let lines = await q.desk().pollOnce()
        XCTAssertTrue(lines.contains { $0.hasSuffix("A signature had left this Mac, so it may have been used") }, "\(lines.map { $0.suffix(200) })")
        XCTAssertTrue(lines.allSatisfy(isClean))
    }

    /// The owner removes a relay while its requests wait. Then none of them shows, and nothing gets signed for it.
    func testARemovedRelayGetsNoCard() async throws {
        let a = try q.relay("a"), b = try q.relay("b"), hold = DispatchSemaphore(value: 0), d = q.desk()
        q.owner.onAsk = { r in if r.title == "first" { hold.wait() }; return .approved }
        q.add("first", to: b, subject: "first")
        d.startPolls()
        try await q.wait("the first card") { q.owner.cardCount == 1 }
        for i in 0..<3 { q.add("a\(i)", to: a, subject: "a\(i)") }
        try await q.wait("the others wait", polls: d) { q.owner.locked { q.owner.othersWaiting.last } == 3 }
        try q.store.saveRelays(q.store.relays.filter { $0.name != "a" })
        hold.signal()
        try await q.wait("no request waits") { q.owner.locked { q.owner.othersWaiting.last } == 0 && d.takeResults().events.isEmpty }
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(q.owner.titles, ["first"])
        XCTAssertEqual(q.answers(a).count, 0)
        XCTAssertEqual(q.answers(b).count, 1)
    }

    /// The same with a card that is open already: it goes, and an approval sends nothing.
    func testAnOpenCardOfARemovedRelaySignsNothing() async throws {
        let a = try q.relay("a"), hold = DispatchSemaphore(value: 0), d = q.desk()
        q.owner.onAsk = { _ in hold.wait(); return .approved }
        q.add("one", to: a, subject: "one")
        d.startPolls()
        try await q.wait("the card") { q.owner.cardCount == 1 }
        try q.store.saveRelays([])
        hold.signal()
        var lines: [String] = []
        try await q.wait("the end") { lines += d.takeResults().events.map(\.line); return lines.contains { $0.hasSuffix("the relay was removed") } }
        XCTAssertEqual(q.answers(a).count, 0)
    }

    /// The command line prints the error of a call as it is.
    func testTheErrorOfACallIsOneShortLine() async throws {
        let h = try q.relay("vm"), relay = q.store.relays[0], d = q.desk()
        FakeRelays.locked { h.script = { _ in .json(500, try! JSONEncoder().encode(["error": "a\nb\u{1b}" + String(repeating: "x", count: 1_000_000)])) } }
        do {
            _ = try await RelayClient(relay: relay, signer: d.transport, session: d.session).status()
            XCTFail("no error")
        } catch { XCTAssertTrue(isClean("\(error)")) }
        FakeRelays.locked { h.script = { _ in .json(401, Data(#"{"error":"unauthorized"}"#.utf8)) } }
        do {
            _ = try await RelayClient(relay: relay, signer: d.transport, session: d.session).status()
            XCTFail("no error")
        } catch { XCTAssertEqual((error as? RelayError).map { RelayTrouble($0, relay: "vm") }, .unpaired) }
    }
}
#endif
