import Combine
import Foundation

/// The step that some places want before a person uses a large change of an app (design: "A significant change").
/// The change is the push service of version 1.1. Until the step is done, no relay gets a new yes to that service.
/// Nothing else in the app waits for it. The app keeps only that the step for this change is done.
@MainActor
public final class SignificantChange: ObservableObject {
    /// The version that brought the change. A later version with the same change does not ask again.
    static let version = "1.1"

    /// What iOS wants for this person.
    public enum Need: Sendable { case parent, adultNotice }

    /// If the owner can say yes to the push service.
    public enum Gate: Sendable {
        /// iOS did not answer yet, or its notice did not show yet.
        case wait
        /// A parent must agree first.
        case parent
        case open
    }

    public struct Asks {
        /// It can wait for the network.
        var needs: () async throws -> Set<Need>
        /// Only when iOS names both needs. It drops the age range.
        var isAdult: () async throws -> Bool
        var showNotice: () async throws -> Void
        var askParent: () async throws -> Void
        /// The answers of a parent, also to a question from an earlier start.
        var answers: () -> AsyncStream<Bool>
        /// A window of iOS is over the app.
        var isShowing: () -> Bool
        /// One second.
        var wait: () async -> Void

        public init(needs: @escaping () async throws -> Set<Need>, isAdult: @escaping () async throws -> Bool, showNotice: @escaping () async throws -> Void,
                    askParent: @escaping () async throws -> Void, answers: @escaping () -> AsyncStream<Bool>, isShowing: @escaping () -> Bool,
                    wait: @escaping () async -> Void = { try? await Task.sleep(for: .seconds(1)) }) {
            (self.needs, self.isAdult, self.showNotice, self.askParent) = (needs, isAdult, showNotice, askParent)
            (self.answers, self.isShowing, self.wait) = (answers, isShowing, wait)
        }
    }

    private enum Step {
        /// Asks iOS for the needs after this number of looks.
        case new(looks: Int)
        /// The notice must show. `isSure`: the person is an adult.
        case notice(isSure: Bool)
        /// The owner tapped `Ask a parent`.
        case ask
        case busy, idle
        /// The notice did not show. It comes again at the next start, or when the owner wants banners.
        case failed(isSure: Bool)
    }

    /// About one minute, with one look every 4 seconds.
    static let looksAfterError = 15
    /// iOS showed nothing for this number of seconds.
    static let limit = 10

    @Published public private(set) var gate: Gate
    private var step: Step
    private let asks: Asks
    private var onFailedAsk: () -> Void = {}
    private var answers: Task<Void, Never>?

    /// Nil: this build is not for the App Store, or it has no push service. Then nothing changes.
    public convenience init?(asks: Asks) { self.init(info: Bundle.main.infoDictionary ?? [:], asks: asks) }

    init?(info: [String: Any], asks: Asks) {
        guard info["AgentSignAsksAge"] as? String == "YES", PushGateway(info: info) != nil else { return nil }
        let isDone = Store.changeDone == Self.version
        gate = isDone ? .open : .wait
        step = isDone ? .idle : .new(looks: 0)
        self.asks = asks
    }

    deinit { answers?.cancel() }

    /// Does the next step. The app calls it again and again while it is in front.
    /// `hold`: keeps the screen for iOS, and is false when something else has it. Its value is true when the owner
    /// asked for the window. `release` gives the screen back.
    public func look(hold: (Bool) -> Bool, release: @escaping () -> Void) {
        switch step {
        case .new(let looks) where looks > 0: step = .new(looks: looks - 1)
        case .new:
            step = .busy
            Task { await readNeeds() }
        case .notice(let isSure):
            guard hold(false) else { return }
            step = .busy
            run(release) { [asks] in
                if !isSure, !(try await asks.isAdult()) { return self.waitForParent() }
                try await asks.showNotice()
                self.finish()
            } failed: { self.step = .failed(isSure: isSure) }
        case .ask:
            guard hold(true) else { return }
            step = .busy
            run(release) { [asks] in
                try await asks.askParent()
                self.step = .idle
            } failed: {
                self.step = .idle
                // Canceled: iOS gave no answer in time. The question can be on its way.
                if !Task.isCancelled { self.onFailedAsk() }
            }
        case .busy, .idle, .failed: return
        }
    }

    /// The owner wants to send the question to a parent. It opens at the next look with a free screen.
    /// `failed`: iOS did not send it.
    public func askParent(failed: @escaping () -> Void) {
        guard gate == .parent, case .idle = step else { return }
        onFailedAsk = failed
        step = .ask
    }

    /// The owner wants banners, and the last try failed.
    public func tryAgain() {
        switch step {
        case .new: step = .new(looks: 0)
        case .failed(let isSure): step = .notice(isSure: isSure)
        case .notice, .ask, .busy, .idle: return
        }
    }

    private func readNeeds() async {
        // An error is no answer, so the gate stays closed.
        guard let needs = try? await asks.needs() else { return step = .new(looks: Self.looksAfterError) }
        if needs.isEmpty {
            // Not stored: another place or account can change it, so the next start looks again.
            (gate, step) = (.open, .idle)
        } else if needs == [.parent] {
            waitForParent()
        } else {
            step = .notice(isSure: !needs.contains(.parent))
        }
    }

    private func waitForParent() {
        (gate, step) = (.parent, .idle)
        let all = asks.answers()
        answers = Task { [weak self] in
            // A no changes nothing: the service is off, and the owner can ask again.
            for await isYes in all where isYes {
                self?.parentAgreed()
                return
            }
        }
    }

    private func parentAgreed() {
        guard gate == .parent else { return }
        // The parent only allows the service. The owner still answers for each relay.
        Store.askAgainAboutService()
        finish()
    }

    private func finish() {
        Store.changeDone = Self.version
        (gate, step) = (.open, .idle)
    }

    /// Runs `work`, and gives the screen back when the window of iOS is gone. When iOS shows nothing and never answers,
    /// a request must still get its card.
    private func run(_ release: @escaping () -> Void, _ work: @escaping @MainActor () async throws -> Void, failed: @escaping @MainActor () -> Void) {
        var isOver = false
        let question = Task {
            do { try await work() } catch { failed() }
            isOver = true
        }
        Task {
            var seconds = 0
            repeat {
                await asks.wait()
                seconds += 1
            } while asks.isShowing() || (!isOver && seconds < Self.limit)
            if !isOver { question.cancel() }
            release()
        }
    }
}
