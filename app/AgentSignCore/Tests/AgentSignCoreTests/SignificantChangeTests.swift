@testable import AgentSignCore
import CryptoKit
import XCTest

@MainActor
final class SignificantChangeTests: XCTestCase {
    private struct No: Error {}
    private typealias Need = SignificantChange.Need

    private let info: [String: Any] = ["AgentSignAsksAge": "YES", "AgentSignPushGateway": "push.example.com",
                                       "AgentSignPushGatewayKey": "7:" + Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.base64EncodedString()]
    private let suite = "agent-sign-change-\(UUID().uuidString)"
    private var needs: Result<Set<Need>, Error> = .success([])
    private var isAdult: Result<Bool, Error> = .success(true)
    private var window: Result<Void, Error> = .success(())
    private var isShowing = false, isStuck = false
    private var calls: [String] = [], holds: [Bool] = [], releases = 0, failedAsks = 0
    private var parent: AsyncStream<Bool>.Continuation?

    override func setUp() async throws { Store.testDefaults = UserDefaults(suiteName: suite) }
    override func tearDown() async throws {
        Store.testDefaults?.removePersistentDomain(forName: suite)
        Store.testDefaults = nil
    }

    private func change(_ info: [String: Any]? = nil) -> SignificantChange? {
        SignificantChange(info: info ?? self.info, asks: .init(needs: { self.calls.append("needs"); return try self.needs.get() },
            isAdult: { self.calls.append("age"); return try self.isAdult.get() },
            showNotice: { try await self.open("notice") }, askParent: { try await self.open("ask") },
            answers: { self.calls.append("listen"); return AsyncStream { self.parent = $0 } },
            isShowing: { self.isShowing }, wait: { for _ in 0..<5 { await Task.yield() } }))
    }

    private func open(_ name: String) async throws {
        calls.append(name)
        while isStuck, !Task.isCancelled { await Task.yield() }
        try window.get()
    }

    private func look(_ c: SignificantChange?, isFree: Bool = true, times: Int = 4) async {
        for _ in 0..<times {
            c?.look(hold: { if isFree { self.holds.append($0) }; return isFree }, release: { self.releases += 1 })
            await turns()
        }
    }

    private func turns() async { for _ in 0..<150 { await Task.yield() } }

    // MARK: Who gets the step

    func testOnlyTheStoreBuildWithAPushService() {
        XCTAssertEqual(change()?.gate, .wait)
        for key in info.keys { XCTAssertNil(change(info.filter { $0.key != key }), key) }
        XCTAssertNil(change(info.merging(["AgentSignAsksAge": "NO"]) { $1 }))
    }

    func testNoNeedChangesNothing() async {
        let c = change()
        await look(c)
        XCTAssertEqual(c?.gate, .open)
        XCTAssertEqual(calls, ["needs"])
        XCTAssertEqual(holds, [])
        XCTAssertNil(Store.changeDone, "another account can need the step, so the next start looks again")
    }

    func testAnErrorKeepsTheServiceOffAndLooksAgain() async {
        needs = .failure(No())
        let c = change()
        await look(c)
        XCTAssertEqual(c?.gate, .wait)
        XCTAssertEqual(calls, ["needs"])
        await look(c, times: SignificantChange.looksAfterError)
        XCTAssertEqual(calls, ["needs", "needs"], "once a minute")
        needs = .success([])
        c?.tryAgain()
        await look(c, times: 1)
        XCTAssertEqual(c?.gate, .open, "the owner does not wait for the minute")
    }

    // MARK: The notice

    func testAnAdultSeesTheNoticeOnce() async {
        needs = .success([.adultNotice])
        let c = change()
        await look(c, isFree: false)
        XCTAssertEqual(calls, ["needs"], "a request goes first")
        XCTAssertEqual(c?.gate, .wait)
        await look(c)
        XCTAssertEqual(calls, ["needs", "notice"])
        XCTAssertEqual(c?.gate, .open)
        XCTAssertEqual(holds, [false])
        XCTAssertEqual(releases, 1)
        XCTAssertEqual(Store.changeDone, "1.1")
        let next = change()
        XCTAssertEqual(next?.gate, .open)
        await look(next)
        XCTAssertEqual(calls, ["needs", "notice"], "the next start asks nothing")
    }

    func testANoticeThatFailsKeepsTheServiceOff() async {
        (needs, window) = (.success([.adultNotice]), .failure(No()))
        let c = change()
        await look(c)
        XCTAssertEqual(calls, ["needs", "notice"], "it does not come again by itself")
        XCTAssertEqual(c?.gate, .wait)
        XCTAssertEqual(releases, 1)
        XCTAssertNil(Store.changeDone)
        window = .success(())
        c?.tryAgain()
        await look(c)
        XCTAssertEqual(c?.gate, .open)
    }

    func testANoticeThatNeverAnswersGivesTheScreenBack() async {
        (needs, isStuck, window) = (.success([.adultNotice]), true, .failure(No()))
        let c = change()
        await look(c, times: 6)
        XCTAssertEqual(releases, 1)
        XCTAssertEqual(c?.gate, .wait)
    }

    func testAnOpenWindowKeepsTheScreen() async {
        (needs, isStuck, isShowing) = (.success([.adultNotice]), true, true)
        let c = change()
        await look(c, times: 6)
        XCTAssertEqual(releases, 0)
        (isStuck, isShowing) = (false, false)
        await turns()
        XCTAssertEqual(releases, 1)
        XCTAssertEqual(c?.gate, .open)
    }

    // MARK: A parent

    func testAParentMustAgreeFirst() async {
        needs = .success([.parent])
        let c = change()
        await look(c)
        XCTAssertEqual(c?.gate, .parent)
        XCTAssertEqual(calls, ["needs", "listen"], "nothing opens before the owner wants it")
        Store.setBanners(false, "a", by: .gateway)
        Store.setBanners(false, "a")
        c?.askParent { self.failedAsks += 1 }
        await look(c, isFree: false)
        XCTAssertFalse(calls.contains("ask"), "a request goes first")
        await look(c)
        XCTAssertEqual(calls, ["needs", "listen", "ask"])
        XCTAssertEqual(holds, [true])
        XCTAssertEqual([releases, failedAsks], [1, 0])
        XCTAssertEqual(c?.gate, .parent, "a question is no yes")
        parent?.yield(false)
        await turns()
        XCTAssertEqual(c?.gate, .parent)
        XCTAssertNil(Store.changeDone)
        parent?.yield(true)
        await turns()
        XCTAssertEqual(c?.gate, .open)
        XCTAssertEqual(Store.changeDone, "1.1")
        XCTAssertNil(Store.banners("a", by: .gateway), "the question about the service comes again")
        XCTAssertEqual(Store.banners("a"), false, "the other way keeps its answer")
    }

    func testAnAnswerFromAnEarlierStartCounts() async {
        needs = .success([.parent])
        let c = change()
        await look(c)
        parent?.yield(true)
        await turns()
        XCTAssertEqual(c?.gate, .open)
    }

    func testAQuestionThatFailsCanBeSentAgain() async {
        (needs, window) = (.success([.parent]), .failure(No()))
        let c = change()
        await look(c)
        c?.askParent { self.failedAsks += 1 }
        await look(c)
        XCTAssertEqual([releases, failedAsks], [1, 1])
        XCTAssertEqual(c?.gate, .parent)
        window = .success(())
        c?.askParent { self.failedAsks += 1 }
        await look(c)
        XCTAssertEqual(calls.filter { $0 == "ask" }.count, 2)
        XCTAssertEqual(failedAsks, 1)
    }

    func testAQuestionWithNoAnswerFromIOSSaysNothing() async {
        (needs, window, isStuck) = (.success([.parent]), .failure(No()), true)
        let c = change()
        await look(c)
        c?.askParent { self.failedAsks += 1 }
        await look(c, times: 6)
        XCTAssertEqual([releases, failedAsks], [1, 0], "it can be on its way")
        XCTAssertEqual(c?.gate, .parent)
    }

    // MARK: Both needs

    func testTheAgeRangeChoosesBetweenBothNeeds() async {
        needs = .success([.parent, .adultNotice])
        let adult = change()
        await look(adult)
        XCTAssertEqual(calls, ["needs", "age", "notice"])
        XCTAssertEqual(adult?.gate, .open)
        (calls, Store.changeDone, isAdult) = ([], nil, .success(false))
        let minor = change()
        await look(minor)
        XCTAssertEqual(calls, ["needs", "age", "listen"])
        XCTAssertEqual(minor?.gate, .parent)
        (calls, isAdult) = ([], .failure(No()))
        let unknown = change()
        await look(unknown)
        XCTAssertEqual(calls, ["needs", "age"])
        XCTAssertEqual(unknown?.gate, .wait)
        XCTAssertNil(Store.changeDone)
        XCTAssertEqual(releases, 3)
    }
}
