import Foundation

/// A request in the list of the home screen.
public struct WaitingRequest: Equatable, Identifiable {
    /// How the relay said that it ended. The row then stays for a moment.
    public struct End: Equatable {
        public var result: HistoryEntry.Result
        public var at: Date

        public init(_ result: HistoryEntry.Result, at: Date) {
            self.result = result
            self.at = at
        }
    }

    public var relay: Relay
    public var request: SignRequest
    /// The checks of the content. They do not look at the time.
    public var review: Review
    public var end: End?

    public var id: String { Self.id(rk: relay.rk, request.id) }
    static func id(rk: String, _ rid: String) -> String { "\(rk) \(rid)" }

    public init(relay: Relay, request: SignRequest, review: Review, end: End? = nil) {
        self.relay = relay
        self.request = request
        self.review = review
        self.end = end
    }
}

/// The open requests of all relays, the oldest first, and those that ended a moment ago.
public struct WaitingList: Equatable {
    /// How long an ended row stays with its result.
    static let endStays: TimeInterval = 5
    /// The most requests of one relay. The checks run on the main thread, so one relay must not hold up the others.
    static let mostOfOneRelay = 64

    public private(set) var items: [WaitingRequest] = []
    /// What the last checks compared with, by rk.
    private var contexts: [String: CheckContext] = [:]

    public init(_ items: [WaitingRequest] = []) { self.items = Self.sorted(items) }

    public var open: [WaitingRequest] { items.filter { $0.end == nil } }

    private static func sorted(_ items: [WaitingRequest]) -> [WaitingRequest] {
        items.sorted { ($0.request.created, $0.id) < ($1.request.created, $1.id) }
    }

    /// Takes the whole list of one relay. Returns the requests that are not in it any more: they
    /// ended, and the list does not say how. They leave the rows until `ended` brings them back. The checks of
    /// a long message take time, so a request that did not change keeps its review.
    mutating func took(_ list: [SignRequest], of relay: Relay, context: () -> CheckContext,
                       check: (SignRequest, Relay, CheckContext) -> Review = { Checks.content($0, relay: $1, context: $2) }) -> [WaitingRequest] {
        let old = items.filter { $0.relay.rk == relay.rk }
        // A relay that lists one ID twice gets one row.
        var seen: Set<String> = []
        // `seen` has all of them: one that is only left out did not end.
        let requests = list.filter { seen.insert($0.id).inserted }.sorted { ($0.created, $0.id) < ($1.created, $1.id) }.prefix(Self.mostOfOneRelay)
        var new: [WaitingRequest] = []
        // The context reads the keychain, so not for each empty list.
        if !requests.isEmpty {
            var context = context()
            // The checks of the content do not look at the time.
            context.now = .distantPast
            let known = contexts[relay.rk] == context ? Dictionary(old.map { ($0.request.id, $0) }) { a, _ in a } : [:]
            contexts[relay.rk] = context
            new = requests.map { r in
                if let k = known[r.id], k.request == r, k.relay.name == relay.name { return WaitingRequest(relay: relay, request: r, review: k.review) }
                return WaitingRequest(relay: relay, request: r, review: check(r, relay, context))
            }
        }
        let gone = old.filter { !seen.contains($0.request.id) }
        items = Self.sorted(items.filter { $0.relay.rk != relay.rk } + new + gone.filter { $0.end != nil })
        return gone.filter { $0.end == nil }
    }

    mutating func ended(_ r: WaitingRequest, _ result: HistoryEntry.Result, at now: Date) {
        guard !items.contains(where: { $0.id == r.id }) else { return }
        var r = r
        r.end = .init(result, at: now)
        items = Self.sorted(items + [r])
    }

    /// Takes away the ended rows after their moment, and the requests whose time is over at a relay
    /// that does not answer. `silent`: those relays.
    mutating func sweep(now: Date, silent: Set<String>, clockAhead: (String) -> TimeInterval?) {
        let kept = items.filter { r in
            if let end = r.end { return !(Self.endStays...).contains(now.timeIntervalSince(end.at)) }
            return !silent.contains(r.relay.rk) || TimeLeft.untilExpiry(r.request, now: now, clockAhead: clockAhead(r.relay.rk) ?? 0) > 0
        }
        if kept.count != items.count { items = kept }
    }

    mutating func forget(_ rk: String) {
        items.removeAll { $0.relay.rk == rk }
        contexts[rk] = nil
    }
}
