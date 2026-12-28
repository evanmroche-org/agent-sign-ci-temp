import Foundation
import XCTest
@testable import AgentSignCore

/// Several cards, with the real store and history: each signature that leaves this iPhone has a line.
@MainActor
final class KeptSignatureTests: XCTestCase {
    typealias World = RequestControllerTests.World
    typealias Attempt = RequestControllerTests.Attempt

    /// The real store of the iPhone, with the keys and pins of the fake world.
    struct RealStore: RequestStore {
        let w: World, s = SharedStore()
        func checkContext() -> CheckContext { w.checkContext() }
        func requestNumber(rk: String, id: String, now: Date) -> Int { 1 }
        func deniedMinutesAgo(_ review: Review, now: Date) -> Int? { nil }
        func denied(_ review: Review, at now: Date) {}
        func signatureLeft(_ r: SignRequest, _ sent: SentSignature, relay: Relay, accessUntil: Date?) { s.signatureLeft(r, sent, relay: relay, accessUntil: accessUntil) }
        func signatureSent(_ r: SignRequest, relay: Relay) -> SentSignature? { s.signatureSent(r, relay: relay) }
        func approved(_ r: SignRequest, _ review: Review, relay: Relay, accessUntil: Date?) { s.approved(r, review, relay: relay, accessUntil: accessUntil) }
        func log(_ entry: HistoryEntry) { s.log(entry) }
    }

    let w = World()
    var folder: URL!
    let refused = Result<SignRequest, Error>.failure(RelayError("bad signature", status: 400))
    let sig = Data("sig".utf8)

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Store.testDefaults = MemoryDefaults(suiteName: nil)
        Store.testFolder = folder
        w.trustHost()
    }
    override func tearDown() async throws {
        w.stopped = true
        Store.testDefaults = nil
        Store.testFolder = nil
        try? FileManager.default.removeItem(at: folder)
    }

    func open(_ r: SignRequest) async -> RequestController {
        w.reply = .success(r)
        let w = w
        let c = RequestController(relay: w.core.relay, requestID: r.id, services: RequestServices(
            relay: w, newAttempt: { let a = Attempt(); w.attempts.append(a); return a }, store: RealStore(w: w),
            now: { w.now }, sleep: { try await w.sleep($0) }), words: .iPhone)
        c.appeared()
        await w.pass(1.4);
        return c
    }
    var results: [HistoryEntry.Result] { Store.entries.compactMap(\.request?.result) }

    /// One ID, two contents: a login, then SSH access. Both signatures leave.
    func signTwo(secondID: String?) async {
        w.answerReply = refused
        let a = await open(w.login())
        a.approve(); await w.attempts[0].finish(.success(sig), w)
        XCTAssertEqual(a.phase, .signFailed(.notAccepted))
        w.reply = .success(w.ended("expired")); await w.pass(4)
        XCTAssertEqual(a.phase, .notConfirmed(timeOver: true))
        a.disappeared()
        var r = w.access()
        if let secondID { r.id = secondID }
        r.created += Int(w.seconds); r.expires += Int(w.seconds)
        let b = await open(r)
        XCTAssertEqual(b.phase, .ready)
        b.approve(); await w.attempts[1].finish(.success(sig), w)
        r.state = "failed"; r.result = "client went away"
        w.reply = .success(r); await w.pass(4)
        XCTAssertEqual(b.phase, .notConfirmed(timeOver: true))
        XCTAssertEqual(results, [.notConfirmed, .notConfirmed], "each signature has a line")
    }
    func testSameIDOtherContent() async { await signTwo(secondID: nil) }
    func testControlOtherID() async { await signTwo(secondID: Data(repeating: 0xAC, count: 16).base64URL) }

    /// The app has the card open. The notification card, another process, signs.
    func testOpenCardAndAnotherCardSigns() async {
        w.answerReply = refused
        let app = await open(w.login()), note = await open(w.login())
        note.approve(); await w.attempts[0].finish(.success(sig), w)
        XCTAssertEqual(note.phase, .signFailed(.notAccepted))
        w.reply = .success(w.ended("expired")); await w.pass(4)
        XCTAssertEqual(app.phase, .notConfirmed(timeOver: true))
        XCTAssertEqual(results, [.notConfirmed])
    }

    /// The same, with an honest relay: no warning about an approval that this iPhone did sign, and one line.
    func testOpenCardAndAnotherCardIsApproved() async {
        w.answerReply = .success(w.ended("approved"))
        let app = await open(w.login()), note = await open(w.login())
        note.approve(); await w.attempts[0].finish(.success(sig), w)
        w.reply = .success(w.ended("approved")); await w.pass(4)
        XCTAssertEqual([app.phase, note.phase], [.approved, .approved])
        XCTAssertEqual(results, [.approved])
    }

    /// The process stops while the signature is on its way. A new card then finds the end.
    func testStoppedWhileSending() async {
        w.answerReply = nil
        let a = await open(w.login())
        a.approve(); await w.attempts[0].finish(.success(sig), w)
        XCTAssertEqual(a.phase, .sending(.approve))
        XCTAssertEqual(w.answers.count, 1)
        a.disappeared()   // no reply ever comes to this one
        let b = await open(w.ended("denied"))
        XCTAssertEqual(b.phase, .notConfirmed(timeOver: true))
        XCTAssertEqual(Store.entries.count, 1, "the history says the same")
    }

    /// The relay says "approved on" another device for a signature of this one, right after another such end.
    func testApprovedOnDoesNotHideASignature() async {
        let a = await open(w.login())
        w.reply = .success(w.ended("failed", "approved on mac")); await w.pass(4)
        XCTAssertEqual(a.phase, .elsewhere(.approve, on: "mac"))
        var r = w.access()
        r.id = Data(repeating: 0xAC, count: 16).base64URL
        r.created += Int(w.seconds); r.expires += Int(w.seconds)
        let b = await open(r)
        var end = r
        end.state = "failed"; end.result = "approved on mac"
        w.answerReply = .failure(RelayError("HTTP 409", status: 409, current: end))
        b.approve(); await w.attempts[0].finish(.success(sig), w)

        XCTAssertEqual(Store.entries.count, 2, "each signature has a line")
    }

    /// An approved request that opens again must not get a second line.
    func testReopenApproved() async {
        w.answerReply = .success(w.ended("approved"))
        let a = await open(w.login())
        a.approve(); await w.attempts[0].finish(.success(sig), w)
        XCTAssertEqual(a.phase, .approved)
        let b = await open(w.ended("approved"))
        XCTAssertEqual(b.phase, .approved)
        XCTAssertEqual(Store.entries.count, 1)
    }

    /// The reply to the first signature comes late. Meanwhile the same ID asks for something else.
    func testLateReplyAndSameID() async {
        w.answerReply = nil
        let a = await open(w.login())
        a.approve(); await w.attempts[0].finish(.success(sig), w)
        XCTAssertEqual(a.phase, .sending(.approve))
        a.disappeared()
        // The second card has a relay object of its own, so that the first call stays open.
        let w2 = World(); w2.trustHost(); w2.tenths = w.tenths
        defer { w2.stopped = true }
        var r = w.access()
        w2.reply = .success(r)
        let b = RequestController(relay: w.core.relay, requestID: r.id, services: RequestServices(
            relay: w2, newAttempt: { let x = RequestControllerTests.Attempt(); w2.attempts.append(x); return x }, store: Store2(w: w, w2: w2),
            now: { w2.now }, sleep: { try await w2.sleep($0) }), words: .iPhone)
        b.appeared(); await w2.pass(1.4)
        XCTAssertEqual(b.phase, .ready)
        r.state = "failed"; r.result = "client went away"
        w2.answerReply = .failure(RelayError("HTTP 409", status: 409, current: r))
        b.approve(); await w2.attempts[0].finish(.success(sig), w2)
        XCTAssertEqual(b.phase, .notConfirmed(timeOver: true))
        w.tenths = w2.tenths
        w.answerReply = .failure(RelayError("HTTP 409", status: 409, current: w.ended("expired")))
        await w.run()
        XCTAssertEqual(a.phase, .notConfirmed(timeOver: true))
        XCTAssertEqual(Store.entries.count, 2, "each signature has a line")
    }
    /// The checks of the first world: its keys belong to the requests.
    struct Store2: RequestStore {
        let w: World, w2: World, s = SharedStore()
        func checkContext() -> CheckContext { w.checkContext() }
        func requestNumber(rk: String, id: String, now: Date) -> Int { 1 }
        func deniedMinutesAgo(_ review: Review, now: Date) -> Int? { nil }
        func denied(_ review: Review, at now: Date) {}
        func signatureLeft(_ r: SignRequest, _ x: SentSignature, relay: Relay, accessUntil: Date?) { s.signatureLeft(r, x, relay: relay, accessUntil: accessUntil) }
        func signatureSent(_ r: SignRequest, relay: Relay) -> SentSignature? { s.signatureSent(r, relay: relay) }
        func approved(_ r: SignRequest, _ review: Review, relay: Relay, accessUntil: Date?) {}
        func log(_ entry: HistoryEntry) { s.log(entry) }
    }

    /// Another card signed. The relay gives the open card other data in its last answer.
    func testOpenCardAndChangedData() async {
        w.answerReply = refused
        let app = await open(w.login()), note = await open(w.login())
        note.approve(); await w.attempts[0].finish(.success(sig), w)
        w.reply = .success(w.login { $0.remote = "x"; $0.state = "expired" }); await w.pass(4)
        XCTAssertFalse(Store.entries.contains { $0.request?.result == .refused }, "the page says: Nothing was signed")
    }

    /// 8 hours left. The owner then picks 15 minutes, and the relay says approved before a second signature.
    func testPickedAfterTheSignature() async throws {
        w.answerReply = refused
        let c = await open(w.access())
        let all = try XCTUnwrap(c.review?.durations), long = try XCTUnwrap(all.filter { Danger.access($0) == nil }.max())
        c.pick(long); await w.pass(1.4)
        c.approve(); await w.attempts[0].finish(.success(sig), w)
        XCTAssertEqual(w.attempts[0].duration, long)
        XCTAssertEqual(c.phase, .signFailed(.notAccepted))
        c.perform(.tryAgain); await w.run(); c.cancel(); c.pick(all.min()!)
        XCTAssertEqual(c.choices.time, all.min()!)
        var r = w.access(); r.state = "approved"
        w.reply = .success(r); await w.pass(4)
        XCTAssertEqual(Store.entries.first?.request?.granted, long)
    }

    /// Two cards sign the same request, the longer time first.
    func testTwoCardsSignTwoTimes() async throws {
        w.answerReply = refused
        let a = await open(w.access()), b = await open(w.access())
        let long = try XCTUnwrap(a.review?.durations.filter { Danger.access($0) == nil }.max())
        a.pick(long); await w.pass(1.4)
        a.approve(); await w.attempts[0].finish(.success(sig), w)
        await w.pass(1)
        b.approve(); await w.attempts[1].finish(.success(sig), w)
        b.disappeared(); a.disappeared()
        XCTAssertTrue(Store.entries.contains { $0.request?.granted == long })
    }

    func testOldFile() throws {
        let v = Checks.content(w.login(), relay: w.core.relay, context: w.checkContext())
        let e = HistoryEntry(date: Date(), v, request: w.login(), relay: w.core.relay, result: .approved, asked: Date(), signedHere: true, words: .iPhone)
        var t = String(decoding: try JSONEncoder().encode(e), as: UTF8.self)
        t = t.replacingOccurrences(of: #""signedHere":true,"#, with: "").replacingOccurrences(of: #","signedHere":true"#, with: "")
        XCTAssertFalse(t.contains("signedHere"))
        let old = try JSONDecoder().decode(HistoryEntry.self, from: Data(t.utf8))
        XCTAssertNil(old.request?.signedHere); XCTAssertTrue(old.hasSignature)
        XCTAssertNoThrow(try JSONDecoder().decode([String: SentSignature].self, from: Data(#"{"a":{"at":1,"granted":900,"isLogged":true}}"#.utf8)))
    }
}
