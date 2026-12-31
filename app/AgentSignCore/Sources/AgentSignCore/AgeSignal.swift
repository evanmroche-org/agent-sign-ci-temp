import Foundation

/// The question for the age range of a person, which some places want from each app of a store
/// (design: "The age question"). The app is the same for every age, so it drops the answer at once. It
/// keeps only the build that asked.
@MainActor
public final class AgeSignal {
    public struct Asks {
        /// If a law wants the question from this person. It can wait for the network.
        var isNeeded: () async throws -> Bool
        /// Gets the range from iOS, and drops it.
        var request: () async throws -> Void
        /// A window of iOS is over the app.
        var isShowing: () -> Bool
        var wait: () async -> Void

        public init(isNeeded: @escaping () async throws -> Bool, request: @escaping () async throws -> Void, isShowing: @escaping () -> Bool,
                    wait: @escaping () async -> Void = { try? await Task.sleep(for: .seconds(10)) }) {
            (self.isNeeded, self.request, self.isShowing, self.wait) = (isNeeded, request, isShowing, wait)
        }
    }

    private enum State { case new, busy, needed, done }
    private var state: State
    private let build: String?
    private let asks: Asks

    /// Nil: this build is not for the App Store, so it has no right to ask.
    public convenience init?(asks: Asks) { self.init(info: Bundle.main.infoDictionary ?? [:], asks: asks) }

    init?(info: [String: Any], asks: Asks) {
        guard info["AgentSignAsksAge"] as? String == "YES" else { return nil }
        build = info["CFBundleVersion"] as? String
        state = build == nil || Store.ageAsked == build ? .done : .new
        self.asks = asks
    }

    /// Does the next step. The app calls it again and again while it is in front. A place, an account, or a law can
    /// change, so a "no" and an error count only until the next start of the app.
    /// `hold`: keeps the screen for iOS, and is false when something else has it. `release` gives it back.
    public func look(hold: () -> Bool, release: @escaping () -> Void) {
        switch state {
        case .new:
            // Nothing waits for this. A request can come and get its card.
            state = .busy
            Task { state = (try? await asks.isNeeded()) == true ? .needed : .done }
        case .needed:
            guard hold() else { return }
            state = .busy
            var isOver = false, isHeld = true
            // Only once: later, the screen can be held for another window of iOS.
            func giveBack() {
                if isHeld { release() }
                isHeld = false
            }
            let question = Task {
                if (try? await asks.request()) != nil { Store.ageAsked = build }
                state = .done
                isOver = true
                giveBack()
            }
            Task {
                // When iOS shows nothing and never answers, a request must still get its card.
                repeat { await asks.wait() } while !isOver && asks.isShowing()
                guard !isOver else { return }
                question.cancel()
                giveBack()
            }
        case .busy, .done: return
        }
    }
}
