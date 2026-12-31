import Combine
import Foundation

/// The step that iOS can want before a person uses a large change of an app (design: "A significant change").
/// The change is the push service of version 1.1. Until the step is done, no relay gets a ticket for that service.
/// Nothing else in the app waits for it. The app keeps only which step for this change is done.
@MainActor
public final class SignificantChange: ObservableObject {
    /// The version that brought the change. A later version with the same change does not ask again.
    static let version = "1.1"

    /// What iOS wants for this person.
    public enum Need: Sendable { case parent, adultNotice }

    /// If a relay can get a ticket for the push service.
    public enum Gate: Sendable {
        /// Not known yet. No new ticket goes out, and the relays keep what they have.
        case wait
        /// A parent must agree first.
        case parent
        case open
    }

    /// What happened on this iPhone. Another person can use it later, so no step stands for another one.
    enum Step: String { case notice, parent, adult }

    /// An answer of a parent. `question`: the description that the parent saw.
    public struct Answer: Sendable {
        var question: String
        var isYes: Bool
        public init(question: String, isYes: Bool) { (self.question, self.isYes) = (question, isYes) }
    }

    /// iOS asks no parent for this person.
    public struct NoParentNeeded: Error { public init() {} }

    public struct Asks {
        /// It can wait for the network.
        var needs: () async throws -> Set<Need>
        /// It drops the age range. Nil: no clear answer, for example when the person declined.
        var isAdult: () async throws -> Bool?
        var showNotice: () async throws -> Void
        /// Throws `NoParentNeeded` when iOS says so.
        var askParent: () async throws -> Void
        /// The answers of a parent, also to a question from an earlier start. The newest comes last.
        var answers: () -> AsyncStream<Answer>
        /// A window of iOS is over the app. The app does not see each one.
        var isShowing: () -> Bool
        /// One second.
        var wait: () async -> Void

        public init(needs: @escaping () async throws -> Set<Need>, isAdult: @escaping () async throws -> Bool?, showNotice: @escaping () async throws -> Void,
                    askParent: @escaping () async throws -> Void, answers: @escaping () -> AsyncStream<Answer>, isShowing: @escaping () -> Bool,
                    wait: @escaping () async -> Void = { try? await Task.sleep(for: .seconds(1)) }) {
            (self.needs, self.isAdult, self.showNotice, self.askParent) = (needs, isAdult, showNotice, askParent)
            (self.answers, self.isShowing, self.wait) = (answers, isShowing, wait)
        }
    }

    private enum Work {
        /// Asks iOS for the needs after this number of looks.
        case new(looks: Int)
        /// The age range, when it must choose, and the notice.
        case window
        /// The owner tapped `Ask a parent`.
        case ask
        case busy, idle
    }

    /// About one minute, with one look every 4 seconds.
    static let looksAfterError = 15
    /// Seconds for iOS to say the needs.
    static let needsLimit = 10
    /// Seconds with no window that the app sees, before it takes the screen back from a call that does not return.
    static let limit = 60

    @Published public private(set) var gate = Gate.wait
    private var work = Work.new(looks: 0)
    /// Nil: iOS did not say them since the start.
    private var needs: Set<Need>?
    /// What the age range said since the start. Nil: not asked, or no clear answer from a person who can be an adult.
    private var isAdultHere: Bool?
    /// An answer came before the needs, and a newer one can follow at once.
    private var waitsForNewest = false
    private let asks: Asks
    /// The owner wants banners, and waits for the gate.
    private var onReady: ((Bool) -> Void)?
    private var onFailedAsk: () -> Void = {}
    private var answers: Task<Void, Never>?
    /// The owner opened a request, so no other window of iOS may open.
    private var givesWay = false
    /// A call is past the limit and did not return.
    private var isStuck = false

    /// Nil: this build is not for the App Store, or it has no push service. Then nothing changes.
    public convenience init?(asks: Asks) { self.init(info: Bundle.main.infoDictionary ?? [:], asks: asks) }

    init?(info: [String: Any], asks: Asks) {
        guard info["AgentSignAsksAge"] as? String == "YES", PushGateway(info: info) != nil else { return nil }
        self.asks = asks
    }

    deinit { answers?.cancel() }

    // MARK: What the app calls

    /// Does the next step. The app calls it again and again while it is in front.
    /// `hold`: keeps the screen for iOS, and is false when something else has it. Its value is true when the owner
    /// asked for the window. `release` gives the screen back.
    public func look(hold: (Bool) -> Bool, release: @escaping () -> Void) {
        switch work {
        case .new(let looks) where looks > 0: work = .new(looks: looks - 1)
        case .new: readNeeds()
        case .window:
            guard hold(onReady != nil) else { return }
            run(release) { try await self.openWindows() } failed: { self.end(.idle) }
        case .ask:
            guard hold(true) else { return }
            run(release) { try await self.sendQuestion() } failed: {
                self.asked()
                // Canceled: iOS gave no answer in time. The question can be on its way.
                if !Task.isCancelled, self.gate == .parent { self.onFailedAsk() }
            }
        case .busy, .idle: return
        }
    }

    /// The owner wants banners while the gate waits. `then`: true when the gate does not wait any more.
    public func prepare(then: @escaping (Bool) -> Void) {
        guard gate == .wait || needs == nil else { return then(true) }
        guard !isStuck else { return then(false) }
        onReady = then
        switch work {
        case .new: work = .new(looks: 0)
        case .idle: work = .window
        case .window, .ask, .busy: return
        }
    }

    /// The owner wants to send the question to a parent. It opens at the next look with a free screen.
    /// `failed`: iOS did not send it.
    public func askParent(failed: @escaping () -> Void) {
        guard gate != .open else { return }
        // The page can be older than the gate.
        guard gate == .parent, needs != nil, !isStuck else { return failed() }
        guard case .idle = work else { return }
        onFailedAsk = failed
        work = .ask
    }

    /// The owner opened a request. It gets the screen as soon as the app sees no window of iOS.
    public func giveWay() { givesWay = true }

    /// If a range says that a person is an adult. Nil: it does not say it clearly.
    public nonisolated static func isAdult(from lowest: Int?, to highest: Int?) -> Bool? {
        if let lowest, lowest >= 18 { return true }
        return highest == nil ? nil : false
    }

    // MARK: The needs

    private func readNeeds() {
        work = .busy
        var isOver = false
        func took(_ new: Set<Need>?) {
            guard !isOver else { return }
            isOver = true
            // An error is no answer, so the gate stays as it is.
            guard let new else { return end(.new(looks: Self.looksAfterError)) }
            needs = new
            settle()
        }
        Task { took(try? await asks.needs()) }
        Task {
            for _ in 0..<Self.needsLimit { await asks.wait() }
            took(nil)
        }
    }

    private func settle() {
        guard let needs else { return }
        tookEarly()
        guard needs.contains(.parent) else {
            if needs.isEmpty || Store.isDone(.notice) { return open() }
            return (gate, work) = (.wait, .window)
        }
        listen()
        // With both needs, the person here can be an adult, who must see the notice.
        if Store.isDone(.parent), !needs.contains(.adultNotice) { return open() }
        // iOS named both, or it said before that a person here needs no parent. Only the age range says who this is, and
        // the app asks for it only when somebody wants the service.
        guard needs.contains(.adultNotice) || Store.isDone(.adult) else { return parentFirst() }
        // An answer from before the needs does not say who is here now.
        gate = .wait
        // After a new yes of a parent, somebody waits for the question about the service.
        work = onReady != nil || Store.wantsService || Store.parentAnswered ? .window : .idle
    }

    private func openWindows() async throws {
        if needs?.contains(.parent) == true {
            try mayOpenWindow()
            let isAdult = try await asks.isAdult()
            // Once for each answer of a parent, not at each start.
            Store.parentAnswered = false
            // This iPhone had an adult, and iOS says that it can be one now. The relays keep their tickets until the age is clear.
            if isAdult == nil, Store.isDone(.adult), needsNotice { throw CancellationError() }
            isAdultHere = isAdult == true
            guard isAdult == true else { return Store.isDone(.parent) ? open() : parentFirst() }
            Store.setDone(.adult, true)
        }
        try await showNotice()
        open()
    }

    private var needsNotice: Bool { needs?.contains(.adultNotice) == true }

    /// The notice for an adult, when iOS wants one and it did not open before.
    private func showNotice() async throws {
        guard needsNotice, !Store.isDone(.notice) else { return }
        try mayOpenWindow()
        try await asks.showNotice()
        Store.setDone(.notice, true)
    }

    /// A card can be on the screen after the call before. Then the step comes again later.
    private func mayOpenWindow() throws {
        if givesWay || Task.isCancelled { throw CancellationError() }
    }

    // MARK: A parent

    private func sendQuestion() async throws {
        do {
            try mayOpenWindow()
            // iOS says now if it asks a parent for this person.
            if isAdultHere == true { isAdultHere = nil }
            try await asks.askParent()
            asked()
        } catch is NoParentNeeded {
            try mayOpenWindow()
            guard try await asks.isAdult() == true else { throw NoParentNeeded() }
            isAdultHere = true
            Store.setDone(.adult, true)
            try await showNotice()
            Store.askAgainAboutService()
            open()
        }
    }

    /// The call is over. The yes can have come before that.
    private func asked() {
        work = .idle
        if gate == .parent, Store.isDone(.parent) { settle() }
    }

    /// The newest answer wins, so this never stops. The app calls it at each start: for an answer, iOS starts the app in
    /// the background, where nothing calls `look`.
    public func listen() {
        guard answers == nil else { return }
        // The app ended before it did what an answer says.
        if needs == nil, Store.hadParent != nil { waitForNewest() }
        let all = asks.answers()
        answers = Task { [weak self] in
            for await a in all where a.question == PhoneText.changeDescription { self?.took(a.isYes) }
        }
    }

    private func took(_ isYes: Bool) {
        let had = Store.isDone(.parent)
        guard let needs else {
            // First, because iOS can end the app at any time in the background.
            if Store.hadParent == nil { Store.hadParent = had }
            Store.setDone(.parent, isYes)
            return waitForNewest()
        }
        Store.setDone(.parent, isYes)
        if !isYes { Store.parentAnswered = false }
        // The answer is about a child. It changes nothing for a person who needs no parent.
        guard needs.contains(.parent), isAdultHere != true else { return }
        let isChild = isAdultHere == false || !needsNotice && !Store.isDone(.adult)
        if isYes {
            if !had { askAgain() }
            // An adult can be here, who must see the notice. Then the age range decides.
            if isChild { open() } else if case .idle = work { settle() }
        } else if isChild || had {
            parentFirst()
        }
    }

    /// iOS can give more than one answer at the start. Only the newest one counts.
    private func waitForNewest() {
        guard !waitsForNewest else { return }
        waitsForNewest = true
        Task {
            await asks.wait()
            waitsForNewest = false
            tookEarly()
        }
    }

    /// The answers from before the needs. A yes waits for the needs. After a no, the tickets go at once, because the needs can
    /// come much later: iOS can start the app in the background for the answer.
    private func tookEarly() {
        guard let had = Store.hadParent else { return }
        if Store.isDone(.parent) {
            guard let needs else { return }
            if !had, needs.contains(.parent) { askAgain() }
        } else {
            Store.parentAnswered = false
            if had, needs?.contains(.parent) != false {
                Store.forgetYesToService()
                gate = .parent
            }
        }
        // Last, so that the next start does it again when the app ends before this.
        Store.hadParent = nil
    }

    /// The parent only allows the service. The owner still answers for each relay.
    private func askAgain() {
        Store.askAgainAboutService()
        Store.parentAnswered = true
    }

    private func parentFirst() {
        Store.forgetYesToService()
        gate = .parent
        end(.idle)
    }

    private func open() {
        gate = .open
        end(.idle)
    }

    private func end(_ next: Work) {
        work = next
        tellOwner()
    }

    private func tellOwner() {
        let then = onReady
        onReady = nil
        then?(gate != .wait && needs != nil)
    }

    // MARK: The screen

    /// Runs `body`, and gives the screen back when it returned and the app sees no window of iOS. A call can open more than
    /// one window, and the app does not see each one, so only the return says that all are gone. When iOS never returns,
    /// a request must still get its card.
    private func run(_ release: @escaping () -> Void, _ body: @escaping @MainActor () async throws -> Void, failed: @escaping @MainActor () -> Void) {
        (work, givesWay) = (.busy, false)
        var isOver = false
        let call = Task {
            do { try await body() } catch { failed() }
            (isOver, isStuck) = (true, false)
        }
        Task {
            var quiet = 0, isHeld = true
            while isHeld || !isOver {
                await asks.wait()
                quiet = isHeld && asks.isShowing() ? 0 : quiet + 1
                if isHeld, quiet > 0, isOver || givesWay || quiet >= Self.limit {
                    isHeld = false
                    release()
                }
                if !isOver, quiet >= Self.limit {
                    isStuck = true
                    call.cancel()
                    return tellOwner()
                }
            }
        }
    }
}
