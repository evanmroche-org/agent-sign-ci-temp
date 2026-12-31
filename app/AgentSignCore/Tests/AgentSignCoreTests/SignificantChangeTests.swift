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
    private var isAdult: Result<Bool?, Error> = .success(true)
    private var window: Result<Void, Error> = .success(())
    private var isShowing = false, isStuck = false
    private var calls: [String] = [], holds: [Bool] = [], releases = 0, failedAsks = 0
    private var parent: AsyncStream<SignificantChange.Answer>.Continuation?
    /// The notice opens, whatever `window` says.
    private var noticeWorks = false
    private var isEnded = false
    private var needsHang = false, ageHangs = false, ignoresCancel = false

    override func setUp() async throws { Store.testDefaults = UserDefaults(suiteName: suite) }
    override func tearDown() async throws {
        Store.testDefaults?.removePersistentDomain(forName: suite)
        Store.testDefaults = nil
    }

    private func change(_ info: [String: Any]? = nil) -> SignificantChange? {
        SignificantChange(info: info ?? self.info, asks: .init(needs: {
                self.calls.append("needs")
                while self.needsHang { await Task.yield() }
                return try self.needs.get()
            },
            isAdult: {
                self.calls.append("age")
                while self.ageHangs { await Task.yield() }
                return try self.isAdult.get()
            },
            showNotice: {
                if self.noticeWorks { return self.calls.append("notice") }
                try await self.open("notice")
            }, askParent: { try await self.open("ask") },
            answers: { self.calls.append("listen"); return AsyncStream { self.parent = $0 } },
            isShowing: { self.isShowing }, wait: {
                // The app ended, so nothing comes after this.
                if self.isEnded { try? await Task.sleep(for: .seconds(3600)) }
                for _ in 0..<5 { await Task.yield() }
            }))
    }

    private func answer(_ isYes: Bool, _ question: String = PhoneText.changeDescription) async {
        parent?.yield(.init(question: question, isYes: isYes))
        await turns()
    }

    private func open(_ name: String) async throws {
        calls.append(name)
        while isStuck, ignoresCancel || !Task.isCancelled { await Task.yield() }
        try window.get()
    }

    private func look(_ c: SignificantChange?, isFree: Bool = true, times: Int = 4) async {
        for _ in 0..<times {
            c?.look(hold: { if isFree { self.holds.append($0) }; return isFree }, release: { self.releases += 1 })
            await turns()
        }
    }

    private func turns() async { for _ in 0..<500 { await Task.yield() } }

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
        XCTAssertFalse(Store.isDone(.notice) || Store.isDone(.parent) || Store.isDone(.adult))
    }

    func testAnErrorKeepsTheServiceOffAndLooksAgain() async {
        needs = .failure(No())
        let c = change()
        var ready: [Bool] = []
        await look(c)
        XCTAssertEqual(c?.gate, .wait)
        XCTAssertEqual(calls, ["needs"])
        await look(c, times: SignificantChange.looksAfterError)
        XCTAssertEqual(calls, ["needs", "needs"], "once a minute")
        c?.prepare { ready.append($0) }
        await look(c, times: 1)
        XCTAssertEqual(ready, [false], "the owner hears that it failed")
        needs = .success([])
        c?.prepare { ready.append($0) }
        await look(c, times: 1)
        XCTAssertEqual(ready, [false, true], "the owner does not wait for the minute")
        XCTAssertEqual(c?.gate, .open)
    }

    func testNeedsWithNoAnswerAreReadAgain() async {
        needsHang = true
        let c = change()
        await look(c, times: 1)
        XCTAssertEqual(c?.gate, .wait)
        needsHang = false
        await turns()
        XCTAssertEqual(c?.gate, .wait, "the first call is over")
        await look(c, times: SignificantChange.looksAfterError + 1)
        XCTAssertEqual(calls, ["needs", "needs"])
        XCTAssertEqual(c?.gate, .open)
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
        let next = change()
        XCTAssertEqual(next?.gate, .wait, "each start reads the needs")
        await look(next)
        XCTAssertEqual(next?.gate, .open)
        XCTAssertEqual(calls, ["needs", "notice", "needs"])
    }

    func testANoticeIsNoYesOfAParent() async {
        needs = .success([.adultNotice])
        await look(change())
        XCTAssertTrue(Store.isDone(.notice))
        // Now a child uses the iPhone.
        needs = .success([.parent])
        let c = change()
        await look(c)
        XCTAssertEqual(c?.gate, .parent)
    }

    func testANoticeThatFailsKeepsTheServiceOff() async {
        (needs, window) = (.success([.adultNotice]), .failure(No()))
        let c = change()
        await look(c)
        XCTAssertEqual(calls, ["needs", "notice"], "it does not come again by itself")
        XCTAssertEqual(c?.gate, .wait)
        XCTAssertEqual(releases, 1)
        XCTAssertFalse(Store.isDone(.notice))
        window = .success(())
        var ready: [Bool] = []
        c?.prepare { ready.append($0) }
        await look(c)
        XCTAssertEqual(c?.gate, .open)
        XCTAssertEqual(ready, [true])
        XCTAssertEqual(holds, [false, true], "the owner asked for the second one")
    }

    // MARK: The screen

    private var calm: Int { SignificantChange.limit }
    /// One look, and a few seconds. `look` lets more than the limit pass.
    private func start(_ c: SignificantChange?) async {
        c?.look(hold: { self.holds.append($0); return true }, release: { self.releases += 1 })
        await seconds(3)
        XCTAssertFalse(calls.isEmpty)
    }
    private func seconds(_ n: Int) async { for _ in 0..<n * 8 { await Task.yield() } }

    func testACallThatDoesNotReturnGivesTheScreenBackLate() async {
        (needs, isStuck, window) = (.success([.adultNotice]), true, .failure(No()))
        let c = change()
        await look(c, times: 1)
        await start(c)
        XCTAssertGreaterThanOrEqual(calm, 60, "a person needs time to read a notice that the app does not see")
        await seconds(calm / 2)
        XCTAssertEqual(calls, ["needs", "notice"])
        XCTAssertEqual(releases, 0)
        await seconds(calm * 2)
        XCTAssertEqual(releases, 1)
        XCTAssertEqual(c?.gate, .wait)
    }

    /// The app does not see each window of iOS. Between two windows, no card may open.
    func testAGapBetweenTwoWindowsKeepsTheScreen() async {
        (needs, isStuck, isShowing) = (.success([.adultNotice]), true, true)
        let c = change()
        await look(c, times: 2)
        await seconds(calm * 2)
        XCTAssertEqual(releases, 0, "an open window has no limit")
        isShowing = false
        await seconds(calm / 4)
        XCTAssertEqual(releases, 0, "the call did not return")
        isShowing = true
        await seconds(calm)
        isShowing = false
        await seconds(calm / 4)
        XCTAssertEqual(releases, 0, "the count starts again")
        isStuck = false
        await seconds(5)
        XCTAssertEqual(releases, 1)
        XCTAssertEqual(c?.gate, .open)
    }

    func testARequestThatTheOwnerOpensGetsTheScreen() async {
        (needs, isStuck, isShowing) = (.success([.adultNotice]), true, true)
        let c = change()
        await look(c, times: 2)
        c?.giveWay()
        await seconds(5)
        XCTAssertEqual(releases, 0, "a card under a window would be lost")
        isShowing = false
        await seconds(5)
        XCTAssertEqual(releases, 1)
        isStuck = false
        await turns()
        XCTAssertEqual(c?.gate, .open, "the notice still counts")
        XCTAssertEqual(releases, 1)
    }

    /// After the age range, the notice must not open over the card of a request.
    func testNoSecondWindowOpensOverACard() async {
        (needs, ageHangs) = (.success([.parent, .adultNotice]), true)
        let c = change()
        var ready: [Bool] = []
        c?.prepare { ready.append($0) }
        await look(c, times: 1)
        await start(c)
        XCTAssertEqual(calls.last, "age")
        XCTAssertEqual(releases, 0)
        c?.giveWay()
        await seconds(5)
        XCTAssertEqual(releases, 1)
        ageHangs = false
        await turns()
        XCTAssertEqual(calls, ["needs", "listen", "age"])
        XCTAssertEqual(c?.gate, .wait)
        XCTAssertEqual(ready, [false])
        c?.prepare { ready.append($0) }
        await look(c)
        XCTAssertEqual(calls.suffix(2), ["age", "notice"], "it comes again when the owner wants banners")
        XCTAssertEqual(ready, [false, true])
        XCTAssertEqual(releases, 2)
    }

    /// The age range after a question with no parent to ask, and a call that returns after the limit.
    func testNoAgeRangeOpensOverACard() async {
        (needs, window, isStuck) = (.success([.parent]), .failure(SignificantChange.NoParentNeeded()), true)
        for isLate in [false, true] {
            (isStuck, ignoresCancel, calls) = (true, true, [])
            let c = change()
            await look(c)
            c?.askParent {}
            let before = releases
            await start(c)
            XCTAssertEqual(releases, before)
            if isLate { await seconds(calm * 2) } else { c?.giveWay() }
            await seconds(5)
            isStuck = false
            await turns()
            XCTAssertEqual(calls, ["needs", "listen", "ask"])
            XCTAssertEqual(c?.gate, .parent)
        }
        XCTAssertEqual(releases, 2)
    }

    /// The owner hears it when a call never returns, also when the card of a request took the screen.
    func testACallThatNeverReturnsIsNotSilent() async {
        (needs, isStuck, ignoresCancel) = (.success([.adultNotice]), true, true)
        for givesWay in [false, true] {
            let c = change()
            var ready: [Bool] = []
            c?.prepare { ready.append($0) }
            await look(c, times: 1)
            await start(c)
            XCTAssertEqual(ready, [])
            if givesWay { c?.giveWay() }
            await seconds(calm * 2)
            XCTAssertEqual(ready, [false], "the owner waited")
            c?.prepare { ready.append($0) }
            XCTAssertEqual(ready, [false, false], "at once")
            isStuck = false
            await turns()
            XCTAssertEqual(c?.gate, .open, "a late return still counts")
            (isStuck, calls) = (true, [])
            Store.setDone(.notice, false)
        }
        XCTAssertEqual(releases, 2)
        needs = .success([.parent])
        let c = change()
        await look(c)
        c?.askParent { self.failedAsks += 1 }
        await look(c, times: 2)
        await seconds(calm * 2)
        XCTAssertEqual(failedAsks, 0)
        c?.askParent { self.failedAsks += 1 }
        XCTAssertEqual(failedAsks, 1)
        isStuck = false
        await turns()
    }

    // MARK: A parent

    func testAParentMustAgreeFirst() async {
        needs = .success([.parent])
        let c = change()
        Store.setBanners(true, "b", by: .gateway)
        await look(c)
        XCTAssertEqual(c?.gate, .parent)
        XCTAssertEqual(calls, ["needs", "listen"], "nothing opens before the owner wants it")
        XCTAssertNil(Store.banners("b", by: .gateway), "a yes from before does not count")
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
        await answer(true)
        XCTAssertEqual(c?.gate, .open)
        XCTAssertNil(Store.banners("a", by: .gateway), "the question about the service comes again")
        XCTAssertEqual(Store.banners("a"), false, "the other way keeps its answer")
        let next = change()
        await look(next)
        XCTAssertEqual(next?.gate, .open)
    }

    func testTheNewestAnswerOfAParentWins() async {
        needs = .success([.parent])
        let c = change()
        await look(c)
        await answer(true, "another change")
        XCTAssertEqual(c?.gate, .parent, "a yes to another question")
        await answer(true)
        XCTAssertEqual(c?.gate, .open)
        Store.setBanners(true, "a", by: .gateway)
        await answer(false, "another change")
        XCTAssertEqual(c?.gate, .open)
        await answer(false)
        XCTAssertEqual(c?.gate, .parent)
        XCTAssertNil(Store.banners("a", by: .gateway))
        let next = change()
        await look(next)
        XCTAssertEqual(next?.gate, .parent, "the next start knows the no")
        await answer(true)
        Store.setBanners(false, "a", by: .gateway)
        await answer(true)
        XCTAssertEqual(Store.banners("a", by: .gateway), false, "the same yes again asks nothing")
    }

    func testAQuestionThatFailsCanBeSentAgain() async {
        (needs, window) = (.success([.parent]), .failure(No()))
        let c = change()
        await look(c)
        c?.askParent { self.failedAsks += 1 }
        await look(c)
        XCTAssertEqual([releases, failedAsks], [1, 1])
        XCTAssertEqual(c?.gate, .parent)
        XCTAssertFalse(calls.contains("age"), "only a clear word of iOS leads to the age range")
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
        await look(c, times: 2)
        await seconds(calm * 2)
        XCTAssertEqual([releases, failedAsks], [1, 0], "it can be on its way")
        XCTAssertEqual(c?.gate, .parent)
    }

    /// iOS names only the parent, and then asks none, because this is an adult.
    func testAnAdultWithNoParentToAskIsNotStuck() async {
        (needs, window) = (.success([.parent]), .failure(SignificantChange.NoParentNeeded()))
        for (age, gate) in [(.success(false), .parent), (.failure(No()), .parent), (.success(true), .open)] as [(Result<Bool?, Error>, SignificantChange.Gate)] {
            (isAdult, failedAsks, calls) = (age, 0, [])
            let c = change()
            await look(c)
            Store.setBanners(false, "a", by: .gateway)
            c?.askParent { self.failedAsks += 1 }
            await look(c)
            XCTAssertEqual(calls, ["needs", "listen", "ask", "age"])
            XCTAssertEqual(c?.gate, gate)
            XCTAssertEqual(failedAsks, gate == .open ? 0 : 1)
        }
        XCTAssertNil(Store.banners("a", by: .gateway), "the question about the service comes again")
        Store.setBanners(true, "a", by: .gateway)
        calls = []
        let next = change()
        await look(next)
        XCTAssertEqual(calls, ["needs", "listen", "age"], "another person can have the iPhone now")
        XCTAssertEqual(next?.gate, .open)
        XCTAssertEqual(Store.banners("a", by: .gateway), true)
        isAdult = .success(false)
        let child = change()
        await look(child)
        XCTAssertEqual(child?.gate, .parent)
        XCTAssertNil(Store.banners("a", by: .gateway))
    }

    /// An adult can be here, so a no and a yes do not open the gate.
    func testANoAndAYesDoNotSkipTheAge() async {
        needs = .success([.parent, .adultNotice])
        let c = change()
        await look(c)
        await answer(false)
        await answer(true)
        XCTAssertEqual(c?.gate, .wait)
        await look(c)
        XCTAssertEqual(calls, ["needs", "listen", "age", "notice"])
        XCTAssertEqual(c?.gate, .open)
        // The age is clear now, so the answers for a child change nothing.
        Store.setBanners(true, "a", by: .gateway)
        await answer(false)
        XCTAssertEqual(c?.gate, .open)
        XCTAssertEqual(Store.banners("a", by: .gateway), true)
    }

    /// A no before the needs, and then iOS wants only the notice.
    func testAnEarlyNoDoesNotSkipTheNotice() async {
        needs = .success([.adultNotice])
        Store.setDone(.parent, true)
        let c = change()
        c?.listen()
        await answer(false)
        XCTAssertEqual(c?.gate, .parent)
        var ready: [Bool] = []
        c?.prepare { ready.append($0) }
        XCTAssertEqual(ready, [], "the needs come first")
        await look(c, isFree: false)
        XCTAssertEqual(c?.gate, .wait)
        await answer(true)
        XCTAssertEqual(c?.gate, .wait)
        c?.askParent { self.failedAsks += 1 }
        XCTAssertEqual(failedAsks, 1, "an old page is not silent")
        await look(c)
        XCTAssertEqual(calls, ["listen", "needs", "notice"])
        XCTAssertEqual(ready, [true])
        XCTAssertEqual(c?.gate, .open)
    }

    /// iOS can give old answers again at each start.
    func testOldAnswersTakeNothing() async {
        Store.setDone(.parent, true)
        for (answers, stays) in [([false, true], true), ([true, false], false)] {
            Store.setBanners(true, "a", by: .gateway)
            let c = change()
            c?.listen()
            for a in answers { parent?.yield(.init(question: PhoneText.changeDescription, isYes: a)) }
            await turns()
            XCTAssertEqual(Store.banners("a", by: .gateway), stays ? true : nil, "only the newest one counts")
            await look(c)
            XCTAssertEqual(c?.gate, .open, "iOS wants nothing")
        }
    }

    /// iOS starts the app for the answer, and ends it before the app did what the answer says.
    func testAnAnswerCountsWhenTheAppEndsAtOnce() async {
        needs = .success([.parent])
        for isYes in [false, true] {
            Store.setDone(.parent, !isYes)
            Store.setBanners(!isYes, "a", by: .gateway)
            isEnded = true
            let first = change()
            first?.listen()
            await answer(isYes)
            XCTAssertEqual(Store.banners("a", by: .gateway), !isYes, "it ended before")
            isEnded = false
            let next = change()
            next?.listen()
            // iOS can give it again, or not.
            if isYes { await answer(isYes) } else { await turns() }
            if !isYes { XCTAssertNil(Store.banners("a", by: .gateway), "the tickets go before the needs") }
            await look(next)
            XCTAssertEqual(next?.gate, isYes ? .open : .parent)
            XCTAssertNil(Store.banners("a", by: .gateway), "a yes brings the question again")
            XCTAssertNil(Store.hadParent)
        }
    }

    func testAYesDuringTheQuestionCounts() async {
        (needs, isAdult) = (.success([.parent, .adultNotice]), .success(false))
        Store.setDone(.parent, true)
        let c = change()
        await look(c)
        await answer(false)
        XCTAssertEqual(c?.gate, .parent)
        isStuck = true
        c?.askParent { self.failedAsks += 1 }
        await start(c)
        await answer(true)
        isStuck = false
        await turns()
        await look(c)
        XCTAssertEqual(calls.last, "age")
        XCTAssertEqual(c?.gate, .open)
        XCTAssertEqual(failedAsks, 0)
    }

    /// The answers are about a child. This person needs no parent, or is an adult.
    func testAnswersForAChildChangeNothingForAnAdult() async {
        Store.setBanners(false, "a", by: .gateway)
        let c = change()
        c?.listen()
        await answer(true)
        await look(c)
        XCTAssertEqual(c?.gate, .open)
        XCTAssertEqual(Store.banners("a", by: .gateway), false, "the question does not come again")
        // iOS names only the parent, but this iPhone had an adult.
        Store.setDone(.parent, false)
        Store.setDone(.adult, true)
        Store.setBanners(true, "a", by: .gateway)
        needs = .success([.parent])
        let next = change()
        await look(next, isFree: false)
        await answer(false)
        XCTAssertEqual(Store.banners("a", by: .gateway), true, "the age range decides")
        await look(next)
        XCTAssertEqual(next?.gate, .open)
    }

    func testANoTakesBackTheQuestionForTheAge() async {
        needs = .success([.parent, .adultNotice])
        let c = change()
        await look(c)
        await answer(true)
        await answer(false)
        calls = []
        await look(change())
        XCTAssertEqual(calls, ["needs", "listen"])
    }

    /// The age range said adult, the notice failed, and then iOS asks a parent after all.
    func testAQuestionThatIOSTakesIsAboutAChild() async {
        (needs, isAdult) = (.success([.parent, .adultNotice]), .success(nil))
        let c = change()
        c?.prepare { _ in }
        await look(c)
        (isAdult, window) = (.success(true), .failure(SignificantChange.NoParentNeeded()))
        c?.askParent {}
        await look(c)
        XCTAssertEqual(c?.gate, .parent, "the notice did not open")
        (isAdult, window) = (.success(false), .success(()))
        c?.askParent {}
        await look(c)
        await answer(true)
        await look(c)
        XCTAssertEqual(c?.gate, .open)
    }

    /// The gate is open only after the step for this person.
    private func checkGate(_ c: SignificantChange?, _ all: Set<Need>, adult: Bool?, _ story: String) {
        guard c?.gate == .open else { return }
        let isRight: Bool
        if all.contains(.parent), adult != true { isRight = Store.isDone(.parent) }
        else if all.contains(.adultNotice) { isRight = Store.isDone(.notice) }
        else { isRight = all.isEmpty || Store.isDone(.parent) || calls.contains("age") }
        if !isRight { XCTFail("open too early: \(all), adult: \(String(describing: adult)), \(story)") }
    }

    /// Every order of three events, for each person, with and without the yes of a parent from before.
    func testNoOrderOfThreeOpensTheGateTooEarly() async {
        let names = ["look", "yes", "no", "want"]
        (window, noticeWorks) = (.success(()), true)
        for all in [[.adultNotice], [.parent], [.parent, .adultNotice]] as [Set<Need>] {
            for age in [true, false, nil] as [Bool?] {
                for before in [[], [.parent], [.adult]] as [[SignificantChange.Step]] {
                    for order in 0..<64 {
                        Store.testDefaults?.removePersistentDomain(forName: suite)
                        for s in before { Store.setDone(s, true) }
                        (needs, isAdult, calls) = (.success(all), .success(age), [])
                        let c = change(), events = [order / 16, order / 4 % 4, order % 4]
                        c?.listen()
                        for e in events {
                            switch e {
                            case 0: c?.look(hold: { _ in true }, release: {})
                            case 3: c?.prepare { _ in }
                            default: parent?.yield(.init(question: PhoneText.changeDescription, isYes: e == 1))
                            }
                            for _ in 0..<25 { await Task.yield() }
                            checkGate(c, all, adult: age, "done before: \(before), then \(events.map { names[$0] })")
                        }
                    }
                }
            }
        }
    }

    /// Longer random orders over three starts. No button is silent.
    func testNoButtonIsSilentInAnyOrder() async {
        var seed: UInt64 = 1
        func pick(_ n: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(seed >> 33) % n
        }
        func few() async { for _ in 0..<60 { await Task.yield() } }
        for round in 0..<25 {
            Store.testDefaults?.removePersistentDomain(forName: suite)
            var story = "round \(round):"
            // Three starts. Each one can have another person.
            for _ in 0..<3 {
                let all = [[], [.adultNotice], [.parent], [.parent, .adultNotice]][pick(4)] as Set<Need>, age = [true, false, nil][pick(3)]
                (needs, isAdult) = (.success(all), .success(age))
                (window, noticeWorks) = (age == true ? .failure(SignificantChange.NoParentNeeded()) : .success(()), true)
                story += " [\(all), adult: \(String(describing: age))]"
                let c = change()
                c?.listen()
                func step() async {
                    c?.look(hold: { _ in true }, release: {})
                    await few()
                }
                for _ in 0..<8 {
                    let n = pick(7)
                    story += " " + ["look", "look", "yes", "no", "want", "ask", "banner"][n]
                    switch n {
                    case 0, 1: await step()
                    case 2, 3:
                        parent?.yield(.init(question: PhoneText.changeDescription, isYes: n == 2))
                        if pick(2) == 0 { await few() }
                    case 4: c?.prepare { _ in }
                    case 5: c?.askParent {}
                    default: if c?.gate == .open { Store.setBanners(true, "a", by: .gateway) }
                    }
                    checkGate(c, all, adult: age, story)
                }
                for _ in 0..<4 { await step() }
                checkGate(c, all, adult: age, story)
                // The owner wants banners now.
                var ready: Bool?
                c?.prepare { ready = $0 }
                for _ in 0..<3 { await step() }
                XCTAssertNotNil(ready, story)
                if c?.gate == .parent {
                    let before = calls.filter { $0 == "ask" }.count
                    var failed = false
                    c?.askParent { failed = true }
                    await step()
                    XCTAssertTrue(failed || calls.filter { $0 == "ask" }.count > before, "a silent button, \(story)")
                }
                checkGate(c, all, adult: age, story)
            }
        }
    }

    // MARK: Both needs

    func testTheAgeRangeWaitsUntilSomebodyWantsBanners() async {
        (needs, isAdult) = (.success([.parent, .adultNotice]), .success(false))
        for _ in 0..<2 {
            calls = []
            let c = change()
            await look(c)
            XCTAssertEqual(calls, ["needs", "listen"], "no start asks for the age")
            XCTAssertEqual(c?.gate, .wait)
        }
        var ready: [Bool] = []
        let minor = change()
        await look(minor)
        minor?.prepare { ready.append($0) }
        await look(minor)
        XCTAssertEqual(calls.last, "age")
        XCTAssertEqual(minor?.gate, .parent)
        XCTAssertEqual(ready, [true])
        let other = change()
        await look(other)
        await answer(true)
        XCTAssertEqual(other?.gate, .wait, "an adult can have the iPhone now")
        await look(other)
        XCTAssertEqual(calls.last, "age", "somebody waits for the service")
        XCTAssertEqual(other?.gate, .open)
        // Only once for each answer, also when no relay has a choice.
        calls = []
        await look(change())
        XCTAssertEqual(calls, ["needs", "listen"])
    }

    // MARK: No step stands for another one

    /// The first age was wrong. The owner corrects it, and iOS then asks no parent.
    func testAnAdultAfterAQuestionSeesTheNotice() async {
        (needs, isAdult) = (.success([.parent, .adultNotice]), .success(nil))
        let c = change()
        c?.prepare { _ in }
        await look(c)
        XCTAssertEqual(c?.gate, .parent)
        (isAdult, window, calls) = (.success(true), .failure(SignificantChange.NoParentNeeded()), [])
        c?.askParent { self.failedAsks += 1 }
        await look(c)
        XCTAssertEqual(calls, ["ask", "age", "notice"])
        XCTAssertEqual(c?.gate, .parent, "the notice did not open")
        XCTAssertEqual(failedAsks, 1)
        XCTAssertFalse(Store.isDone(.notice))
        noticeWorks = true
        c?.askParent { self.failedAsks += 1 }
        await look(c)
        XCTAssertEqual(c?.gate, .open)
        XCTAssertTrue(Store.isDone(.notice))
        XCTAssertEqual(failedAsks, 1)
    }

    /// A parent agreed for a child. Now an adult has the iPhone.
    func testAnAdultAfterAChildSeesTheNotice() async {
        needs = .success([.parent])
        let child = change()
        await look(child)
        await answer(true)
        XCTAssertEqual(child?.gate, .open)
        Store.setBanners(true, "a", by: .gateway)
        (needs, calls) = (.success([.parent, .adultNotice]), [])
        let c = change()
        await look(c, times: 1)
        XCTAssertEqual(c?.gate, .wait)
        await look(c)
        XCTAssertEqual(calls, ["needs", "listen", "age", "notice"])
        XCTAssertEqual(c?.gate, .open)
        // The child is back. The yes of the parent still counts.
        isAdult = .success(false)
        let back = change()
        await look(back)
        XCTAssertEqual(back?.gate, .open)
        XCTAssertEqual(Store.banners("a", by: .gateway), true)
    }

    /// iOS wants only a parent, so this is no adult. Declining the age range does not help.
    func testAChildWhoDeclinesDoesNotKeepTheTicketsOfAnAdult() async {
        (needs, isAdult) = (.success([.parent]), .success(nil))
        Store.setDone(.adult, true)
        Store.setBanners(true, "a", by: .gateway)
        let c = change()
        await look(c)
        XCTAssertEqual(c?.gate, .parent)
        XCTAssertNil(Store.banners("a", by: .gateway))
    }

    // MARK: An answer in the background

    /// iOS starts the app only for the answer, so nothing calls `look`.
    func testAnAnswerBeforeTheNeedsIsKept() async {
        let c = change()
        c?.listen()
        await answer(true)
        XCTAssertEqual(calls, ["listen"])
        XCTAssertEqual(c?.gate, .wait, "a yes alone opens nothing")
        XCTAssertTrue(Store.isDone(.parent))
        needs = .success([.parent])
        await look(c)
        XCTAssertEqual(c?.gate, .open)
        XCTAssertEqual(calls, ["listen", "needs"], "it listens once")
        Store.setBanners(true, "a", by: .gateway)
        // The parent takes it back, again in the background.
        let next = change()
        next?.listen()
        await answer(false)
        XCTAssertEqual(next?.gate, .parent, "the tickets go at once")
        XCTAssertNil(Store.banners("a", by: .gateway))
        next?.askParent { self.failedAsks += 1 }
        XCTAssertEqual(failedAsks, 1, "not before the needs")
        await look(next)
        XCTAssertEqual(next?.gate, .parent)
    }

    /// iOS can give an old answer again. It says nothing about an adult.
    func testANoForAnotherPersonTakesNothing() async {
        Store.setBanners(true, "a", by: .gateway)
        let c = change()
        c?.listen()
        await answer(false)
        XCTAssertEqual(c?.gate, .wait)
        await look(c)
        XCTAssertEqual(c?.gate, .open, "iOS wants nothing")
        await answer(false)
        XCTAssertEqual(c?.gate, .open)
        XCTAssertEqual(Store.banners("a", by: .gateway), true)
    }

    /// A no and then a yes before the needs. With both needs, an adult can be here.
    func testAnEarlyNoAndYesDoNotSkipTheAge() async {
        needs = .success([.parent, .adultNotice])
        Store.setDone(.parent, true)
        let c = change()
        c?.listen()
        await answer(false)
        XCTAssertEqual(c?.gate, .parent)
        await look(c, times: 1)
        XCTAssertEqual(c?.gate, .wait)
        await answer(true)
        XCTAssertEqual(c?.gate, .wait)
        await look(c)
        XCTAssertEqual(calls, ["listen", "needs", "age", "notice"])
        XCTAssertEqual(c?.gate, .open)
    }

    func testAnAdultWithBothNeeds() async {
        needs = .success([.parent, .adultNotice])
        let c = change()
        c?.prepare { _ in }
        await look(c)
        XCTAssertEqual(calls, ["needs", "listen", "age", "notice"])
        XCTAssertEqual(c?.gate, .open)
        Store.setBanners(true, "a", by: .gateway)
        calls = []
        isAdult = .failure(No())
        let next = change()
        await look(next)
        XCTAssertEqual(calls, ["needs", "listen", "age"])
        XCTAssertEqual(next?.gate, .wait)
        XCTAssertEqual(Store.banners("a", by: .gateway), true, "an error takes nothing away")
    }

    /// A person can decline the window for the age range. That says nothing about who this is.
    func testNoClearAgeTakesNothingFromAnAdult() async {
        (needs, isAdult) = (.success([.parent, .adultNotice]), .success(nil))
        let new = change()
        new?.prepare { _ in }
        await look(new)
        XCTAssertEqual(new?.gate, .parent, "nobody was an adult here")
        isAdult = .success(true)
        let adult = change()
        adult?.prepare { _ in }
        await look(adult)
        XCTAssertEqual(adult?.gate, .open)
        Store.setBanners(true, "a", by: .gateway)
        isAdult = .success(nil)
        let next = change()
        await look(next)
        XCTAssertEqual(next?.gate, .wait)
        XCTAssertEqual(Store.banners("a", by: .gateway), true)
        isAdult = .success(false)
        let child = change()
        await look(child)
        XCTAssertEqual(child?.gate, .parent)
        XCTAssertNil(Store.banners("a", by: .gateway))
    }

    func testTheAgeRange() {
        for (from, to, isAdult) in [(18, nil, true), (nil, 17, false), (13, 17, false), (nil, nil, nil), (16, nil, nil)] as [(Int?, Int?, Bool?)] {
            XCTAssertEqual(SignificantChange.isAdult(from: from, to: to), isAdult, "\(String(describing: from)) to \(String(describing: to))")
        }
    }

    // MARK: The texts

    /// A parent reads the description on another device, and iOS can say what a notice means.
    func testTheTexts() {
        XCTAssertFalse(PhoneText.changeDescription.contains("this iPhone"))
        for w in [PhoneText.changeNotReady, PhoneText.parentNotAsked] {
            let text = "\(w.fact) \(w.sentence ?? "")"
            for place in ["home screen", "page of the relay"] { XCTAssertFalse(text.contains(place), "the setup has no such place: \(text)") }
        }
    }
}
