#if os(macOS)
import AgentSignCore
import SwiftUI

/// The words for a relay in the list and in its open row. Plain values in and out.
extension DeskSnapshot.RelayInfo {
    /// The mark and the second line of the row. Both nil: it is connected, and all is well.
    /// `behind`: its version, when a newer release is out.
    func state(_ time: ListTime, behind: String? = nil) -> (level: StatusMark.Level?, text: String?) {
        // The button of the row is the next step.
        if unpaired { return (.danger, "Does not know this Mac") }
        switch reachable {
        case nil: return (.checking, "Checking")
        case true?:
            if keysStale { return (.notice, "Has an old key list") }
            return (nil, behind.map { "Version \($0) is behind" })
        case false?:
            switch trouble {
            case .wrongSigner?: return (.danger, "The answer is not from \(name).")
            case .relayIsNewer?: return (.notice, "Runs a newer Agent Sign. Update this Mac.")
            case .relayIsOlder?: return (.notice, "Needs an update")
            default: return (.notice, "Cannot reach. " + (lastAnswer.map { "Last answer \(time.moment($0))" } ?? "Never answered"))
            }
        }
    }

    /// For VoiceOver, which does not see that a mark is missing.
    func spoken(_ state: (level: StatusMark.Level?, text: String?)) -> String {
        [name, state.level == nil ? "Connected" : nil, state.text].compactMap { $0 }.joined(separator: ", ")
    }

    /// Our own words for the last error, and the text as it came. nil also when the row says it.
    var reason: (text: String, raw: String?)? {
        guard reachable == false, !unpaired, let trouble else { return nil }
        // The text as it came only where we have no words: two reasons would seem to disagree.
        if case .other = trouble { return (CardText.trouble(trouble, relay: name, .mac).fact, problem) }
        return (CardText.trouble(trouble, relay: name, .mac).fact, nil)
    }

    /// nil: it has the newest one.
    var keyList: String? {
        guard keysStale else { return nil }
        if let k = heldKey { return CardText.trouble(.keyHeld(k), relay: name, .mac).fact + " Agent Sign tries again every 5 minutes." }
        return "Not sent. Agent Sign tries again every 30 seconds."
    }

    /// "2 s ago". Never "0 s".
    static func ago(_ d: Date, _ now: Date) -> String {
        let s = max(1, Int(now.timeIntervalSince(d)))
        return s < 60 ? "\(s) s ago" : s < 3600 ? "\(s / 60) min ago" : "\(s / 3600) h ago"
    }
}

/// What is left to do after a relay was removed here. nil: nothing.
func removalRest(_ r: DeskKeyManager.Removal) -> Words? {
    let name = r.relay.name
    guard r.staysThere else {
        return r.trouble == .removedNotSaved ? Words(.notice, "Removed \(name)", "\(name) could not save it yet. Check its disk.") : nil
    }
    if r.trouble == .unpaired {
        // So it is after an earlier removal. But a call that lost its signature on the way gets the same answer.
        let says = "\(name) says that this Mac is not on its list. To be sure,"
        guard let command = r.command else {
            return Words(.notice, "Check on the server", "\(says) look for this Mac with this command on \(name):", command: "sudo agent-sign devices")
        }
        return Words(.notice, "Check on the server", "\(says) run this on \(name). If it finds no such device, all is done:", command: command)
    }
    let why = r.trouble?.isNoAnswer == false ? "\(name) did not remove this Mac, so it is still on its list." : "\(name) did not answer, so it still has this Mac on its list."
    guard let command = r.command else {
        // Paired before the desk stored its name there.
        return Words(.notice, "Finish on the server", "\(why) Find this Mac with this command on \(name), then remove it there:", command: "sudo agent-sign devices")
    }
    return Words(.notice, "Finish on the server", "\(why) Run this on \(name):", command: command)
}

/// The paired relays.
struct RelaysPage: View {
    @EnvironmentObject private var navigation: DeskNavigation
    @State private var removing: DeskSnapshot.RelayInfo?
    let desk: DeskSnapshot
    let actions: DeskActions

    var body: some View {
        DeskPage("Relays", rows: desk.relays.map { DeskNavigation.relayRow($0.rk) }) {
            if desk.relays.isEmpty {
                EmptyPage(title: "No relays yet", button: "Pair a relay…", action: pair)
            } else {
                DeskGroup {
                    DeskRows(desk.relays) { DeskNavigation.relayRow($0.rk) } row: { r in
                        RelayRow(relay: r, version: RelayVersion(r.rk, desk.fleet), isBusy: desk.keyBusy, actions: actions, pair: pair) { removing = r }
                    }
                }
            }
        } action: {
            if !desk.relays.isEmpty { Button(action: pair) { Label("Pair a relay…", symbol: .add) } }
        }
        .sheet(item: $removing) { r in RemoveRelaySheet(relay: r, actions: actions) { removing = nil } }
    }

    private func pair() { navigation.wantsPairing = true }
}

/// What the page of the updates knows about the version of a relay.
struct RelayVersion {
    /// "1.3.2". It is the relay's own report, so it stands only here and in the row.
    var text: String
    var isBehind: Bool
    private var part: PartSnapshot
    private var fleet: FleetSnapshot

    /// nil: the relay never said it.
    init?(_ rk: String, _ fleet: FleetSnapshot) {
        guard let part = fleet.parts.first(where: { $0.id == rk }), !part.version.isEmpty else { return nil }
        (self.part, self.fleet) = (part, fleet)
        text = FleetText.version(part.version)
        isBehind = !FleetText.isDone(part) && fleet.target != nil && ReleaseVersion(part.version)?.commit != nil
    }

    /// nil: it has what the release has.
    func state(_ time: ListTime) -> String? {
        if part.state == .current { return nil }
        if part.phase == .behind, let new = fleet.target?.release { return "The newest release is \(new)." }
        return FleetText.row(part, in: fleet, time).state
    }
}

private struct RelayRow: View {
    @EnvironmentObject private var navigation: DeskNavigation
    @Environment(\.now) private var now
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    /// For a moment after "Try again", so that a click shows something also when nothing changes.
    @State private var asking = false
    @State private var isSending = false
    @State private var sent: String?
    @State private var problem: String?
    let relay: DeskSnapshot.RelayInfo
    let version: RelayVersion?
    let isBusy: Bool
    let actions: DeskActions
    let pair: () -> Void
    let remove: () -> Void

    var body: some View {
        let time = ListTime(now: now(), locale: locale, timeZone: timeZone)
        let state: (level: StatusMark.Level?, text: String?) = asking ? (.checking, "Checking") : relay.state(time, behind: version.flatMap { $0.isBehind ? $0.text : nil })
        OpenRow(DeskNavigation.relayRow(relay.rk), copies: address) { _ in
            RowLabel(relay.name, state.text) {
                if let level = state.level { StatusMark(level) } else { RowSymbol(.relay) }
            } trailing: {
                if relay.unpaired { RowButton.Room(title: pairAgain) }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: relay.spoken(state)))
        } facts: {
            if let why = relay.reason { OpenFact("Reason", why.text, second: why.raw.map { CutText($0).shown }) }
            OpenFact("Address", address, second: relay.viaLocal && relay.reachable == true ? "Reached on this Mac, without the internet" : nil, copies: true)
            OpenFact("Relay ID", relay.rk, mono: true, copies: true)
            // Often the row says it already.
            if state.text?.contains("Last answer") != true { lastAnswer }
            if let keys = relay.keyList { OpenFact("Key list", keys) }
            // For a relay that is away, the last one that it told.
            if let version { OpenFact("Version", version.text, second: version.state(time)) }
            OpenButtons {
                action
                if let sent { Text(verbatim: sent).textRole(.note) }
            } destructive: {
                DangerButton("Remove…", action: remove).disabled(isBusy)
            }
            if let problem { FieldNote(problem, isError: true).padding(.bottom, Theme.Space.m).padding(.trailing, Theme.rowPadding.trailing) }
        }
        .rowButton(relay.unpaired ? pairAgain : nil, action: pair)
        // An old answer says nothing about the list of now.
        .onChange(of: relay) { problem = nil }
    }

    private var pairAgain: String { "Pair again…" }
    private var address: String { URL(string: relay.url).map(PairProblem.address) ?? relay.url }

    @ViewBuilder private var lastAnswer: some View {
        if relay.reachable == true {
            // Only this line changes each second.
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                if let d = actions.lastAnswer(relay.rk) { OpenFact("Last answer", DeskSnapshot.RelayInfo.ago(d, now())) }
            }
        } else if let d = relay.lastAnswer {
            OpenFact("Last answer", ListTime(now: now(), locale: locale, timeZone: timeZone).moment(d))
        }
    }

    @ViewBuilder private var action: some View {
        if relay.reachable == true, version?.isBehind == true, !relay.keysStale {
            Button("Show updates") { navigation.go(.part(relay.rk)) }
        } else if relay.reachable == true {
            Button("Send keys again", action: send).disabled(isBusy || isSending)
            if isSending { ProgressView().controlSize(.small) }
        } else if !relay.unpaired {
            Button("Try again") {
                actions.tryAgain()
                asking = true
                Task {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    asking = false
                }
            }
            .disabled(asking)
        }
    }

    private func send() {
        isSending = true
        problem = nil
        Task { @MainActor in
            let why = await actions.sendKeys(relay.rk)
            isSending = false
            // After the change of the row, which takes an old problem away.
            await Task.yield()
            problem = why
            guard why == nil else { return }
            sent = "Sent"
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            sent = nil
        }
    }
}

/// Asks, removes, and says what is left to do on the server.
struct RemoveRelaySheet: View {
    @State private var isRunning = false
    @State private var rest: Words?
    @State private var problem: String?
    private let relay: DeskSnapshot.RelayInfo
    private let actions: DeskActions
    private let close: () -> Void

    /// `rest`: how it starts, for a sample.
    init(relay: DeskSnapshot.RelayInfo, actions: DeskActions, rest: Words? = nil, close: @escaping () -> Void) {
        self.relay = relay
        self.actions = actions
        self.close = close
        _rest = State(initialValue: rest)
    }

    var body: some View {
        if let rest {
            DeskSheet("Remove \(relay.name)") { SheetEnd(rest, close: close) }
        } else {
            DeskSheet("Remove \(relay.name)?", "It can no longer ask this Mac for signatures. To use it again, pair it again.") {
                if let problem { FieldNote(problem, isError: true) }
                SheetButtons("Remove", isDestructive: true, running: isRunning ? "Removing" : nil, run: run, cancel: close)
            }
        }
    }

    private func run() {
        isRunning = true
        problem = nil
        Task { @MainActor in
            let r = await actions.removeRelay(relay.rk)
            isRunning = false
            switch r {
            case .success(let r):
                rest = removalRest(r)
                if rest == nil { close() }
            case .failure(let e): problem = KeyEnd("", failed: e).words.sentence
            }
        }
    }
}
#endif
