@testable import AgentSignCore
import XCTest

@MainActor
final class AgeSignalTests: XCTestCase {
    private struct No: Error {}
    private let info: [String: Any] = ["AgentSignAsksAge": "YES", "CFBundleVersion": "7.0"]
    private var needed: Result<Bool, Error> = .success(true)
    private var answer: Result<Void, Error> = .success(())
    private var isShowing = false
    private var isStuck = false, ignoresCancel = false
    private var lookups = 0, requests = 0, holds = 0, releases = 0, waits = 0

    override func setUp() async throws { Store.ageAsked = nil }
    override func tearDown() async throws { Store.ageAsked = nil }

    private func signal(_ info: [String: Any]? = nil) -> AgeSignal? {
        AgeSignal(info: info ?? self.info, asks: .init(isNeeded: { self.lookups += 1; return try self.needed.get() }, request: {
            self.requests += 1
            while self.isStuck, self.ignoresCancel || !Task.isCancelled { await Task.yield() }
            try self.answer.get()
        }, isShowing: { self.isShowing }, wait: { self.waits += 1; for _ in 0..<20 { await Task.yield() } }))
    }

    private func look(_ s: AgeSignal?, isFree: Bool = true, times: Int = 4) async {
        for _ in 0..<times {
            s?.look(hold: { if isFree { self.holds += 1 }; return isFree }, release: { self.releases += 1 })
            for _ in 0..<60 { await Task.yield() }
        }
    }

    func testAsksOneTimeForEachBuild() async {
        await look(signal())
        XCTAssertEqual([lookups, requests, holds, releases], [1, 1, 1, 1])
        XCTAssertEqual(Store.ageAsked, "7.0")
        await look(signal())
        XCTAssertEqual(lookups, 1, "the next start asks nothing")
        await look(signal(["AgentSignAsksAge": "YES", "CFBundleVersion": "8.0"]))
        XCTAssertEqual(requests, 2, "a new build asks again")
    }

    func testOnlyTheStoreBuildAsks() {
        XCTAssertNil(signal(["CFBundleVersion": "7.0"]))
        XCTAssertNil(signal(["AgentSignAsksAge": "NO", "CFBundleVersion": "7.0"]))
    }

    func testNoLawMeansNoQuestion() async {
        for result in [Result<Bool, Error>.success(false), .failure(No())] {
            needed = result
            await look(signal())
        }
        XCTAssertEqual([lookups, requests, holds], [2, 0, 0], "one look for each start")
        XCTAssertNil(Store.ageAsked)
    }

    func testARequestGoesFirst() async {
        let s = signal()
        await look(s, isFree: false)
        XCTAssertEqual([lookups, requests, releases], [1, 0, 0], "it waits, and asks iOS nothing twice")
        await look(s)
        XCTAssertEqual([requests, releases], [1, 1])
    }

    func testAnErrorAsksAgainAtTheNextStart() async {
        answer = .failure(No())
        let s = signal()
        await look(s)
        XCTAssertEqual([requests, releases], [1, 1])
        XCTAssertNil(Store.ageAsked)
        answer = .success(())
        await look(signal())
        XCTAssertEqual(Store.ageAsked, "7.0")
    }

    func testAnAnswerThatNeverComesGivesTheScreenBack() async {
        isStuck = true
        answer = .failure(No())
        await look(signal(), times: 6)
        XCTAssertGreaterThan(releases, 0)
    }

    func testAnOpenWindowKeepsTheScreen() async {
        (isStuck, isShowing) = (true, true)
        await look(signal(), times: 6)
        XCTAssertGreaterThan(waits, 1)
        XCTAssertEqual(releases, 0, "a card under the window of iOS would be lost")
        isStuck = false
        await look(nil, times: 1)
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(releases, 1)
    }

    /// The screen went back after no answer. Another window of iOS can hold it when the call returns at last.
    func testALateReturnGivesTheScreenBackOnlyOnce() async {
        (isStuck, ignoresCancel) = (true, true)
        await look(signal(), times: 6)
        XCTAssertEqual(releases, 1)
        isStuck = false
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(Store.ageAsked, "7.0", "the call returned")
        XCTAssertEqual(releases, 1)
    }

    func testTheQueueKeepsThePlace() {
        struct Sheet: Identifiable { var id: String }
        var q = ScreenQueue<Sheet, String>()
        XCTAssertTrue(q.hold())
        XCTAssertFalse(q.hold())
        XCTAssertFalse(q.isFree(pages: 0), "no other question may open")
        q.show(Sheet(id: "card"))
        q.say("notice")
        XCTAssertNil(q.sheet)
        XCTAssertNil(q.notice)
        q.release()
        XCTAssertEqual(q.notice, "notice")
        q.closeNotice()
        q.closed()
        XCTAssertEqual(q.sheet?.id, "card")
        q.release()
        XCTAssertEqual(q.sheet?.id, "card", "a second release changes nothing")
        XCTAssertFalse(q.hold(), "a sheet is open")
    }
}
