#if os(macOS)
import AgentSignCore
import SwiftUI

/// How far the setup is. What is there decides, so a key that was made elsewhere counts too.
struct SetupProgress: Equatable {
    enum Step: Int, CaseIterable, Identifiable {
        case keys = 1, relay, sample, agent
        var id: Self { self }
    }

    enum State: Equatable { case done, now, later, skipped }

    private(set) var states: [Step: State] = [:]
    /// The one step to do. nil: the setup is at its end.
    private(set) var current: Step?

    init(hasKeys: Bool, hasRelay: Bool, tried: Bool, wasAsked: Bool, skipped: Set<Step> = []) {
        let done: [Step: Bool] = [.keys: hasKeys, .relay: hasRelay, .sample: tried, .agent: wasAsked]
        for s in Step.allCases {
            let isDone = done[s] == true
            if isDone {
                states[s] = .done
            } else if skipped.contains(s) {
                states[s] = .skipped
            } else {
                states[s] = current == nil ? .now : .later
                current = current ?? s
            }
        }
    }

    /// This Mac can answer requests. The sample is only a look.
    var isReady: Bool { states[.keys] == .done && states[.relay] == .done }

    /// What the end of the setup says.
    var end: (title: String, text: String?) {
        guard !isReady else { return ("This Mac is ready", states[.agent] == .done ? nil : "No request comes before you connect your agent.") }
        let missing = [states[.keys] == .done ? nil : "a key", states[.relay] == .done ? nil : "a relay"].compactMap { $0 }
        return ("This Mac still needs \(missing.joined(separator: " and "))", nil)
    }
}

extension DeskSnapshot {
    /// A request came, so an agent uses the relay. What the owner did here is no request.
    var wasAsked: Bool {
        !waiting.isEmpty || history.contains { if case .event = $0.content { return false } else { return true } }
    }
}

/// The first start, as a checklist. Only the step of now is open. Nothing is made before a click, and
/// every step can wait.
struct SetupPage: View {
    @EnvironmentObject private var navigation: DeskNavigation
    @AppStorage(DeskSettings.setupKey) private var setsUp = false
    @AppStorage(DeskSettings.setupSkipKey(.keys)) private var skipsKeys = false
    @AppStorage(DeskSettings.setupSkipKey(.relay)) private var skipsRelay = false
    @AppStorage(DeskSettings.setupSkipKey(.sample)) private var skipsSample = false
    @AppStorage(DeskSettings.setupSkipKey(.agent)) private var skipsAgent = false
    @AppStorage(DeskSettings.setupTriedKey) private var tried = false
    @State private var asksForPassword = false
    @State private var sheet: KeyAction?
    let desk: DeskSnapshot
    let actions: DeskActions

    private var progress: SetupProgress {
        let skipped = [(SetupProgress.Step.keys, skipsKeys), (.relay, skipsRelay), (.sample, skipsSample), (.agent, skipsAgent)].filter(\.1).map(\.0)
        return SetupProgress(hasKeys: !desk.keys.isEmpty, hasRelay: !desk.relays.isEmpty, tried: tried, wasAsked: desk.wasAsked, skipped: Set(skipped))
    }

    var body: some View {
        let p = progress
        DeskPage("Set up Agent Sign Desk") {
            if p.current == nil {
                DeskGroup { end(p) }
            } else {
                NameText("Your coding agent asks to log in or to sign a commit. You approve here.")
                    .textRole(.value, color: Theme.Ink.secondary)
                    .padding(.bottom, -Theme.Space.s)
            }
            // At the end only what was skipped is worth a look.
            if p.current != nil || p.states.values.contains(.skipped) {
                DeskGroup {
                    step(.keys, p) { keys }
                    RowLine()
                    step(.relay, p) { relay }
                    RowLine()
                    step(.sample, p) { sample }
                    RowLine()
                    step(.agent, p) { agent }
                }
            }
        }
        .alert("Use the login password?", isPresented: $asksForPassword) {
            Button("Make keys") { make(allowPassword: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Anyone who knows the password can use the keys, for their whole life.")
        }
        .sheet(item: $sheet) { a in KeySheet(action: a, desk: desk, actions: actions) { sheet = nil } }
    }

    private func end(_ p: SetupProgress) -> some View {
        let close = { setsUp = false }
        return StatusHeader(p.isReady ? .ok : .off, p.end.title, text: p.end.text, steps: p.isReady ? [.init("Done", isMain: true, run: close)] : [
            .init("Continue", isMain: true) { (skipsKeys, skipsRelay) = (false, false) }, .init("Later", run: close),
        ])
            .padding(Theme.Space.m)
    }

    // MARK: The steps

    private func step<More: View>(_ s: SetupProgress.Step, _ p: SetupProgress, @ViewBuilder more: () -> More) -> some View {
        let state = p.states[s]!
        return SetupStep(state: state, title: title(s), skip: { skip(s) }) {
            // The command stays here at the end: no other page has it.
            if state == .now || s == .agent && state == .skipped && p.isReady { more() }
        }
    }

    private func title(_ s: SetupProgress.Step) -> String {
        switch s {
        case .keys: return "Make or add keys"
        case .relay: return "Connect your server"
        case .sample: return "Try it"
        case .agent: return "Connect your agent"
        }
    }

    private func line(_ text: String) -> some View { NameText(text).textRole(.value, color: Theme.Ink.secondary) }

    private func skip(_ s: SetupProgress.Step) {
        switch s {
        case .keys: skipsKeys = true
        case .relay: skipsRelay = true
        case .sample: skipsSample = true
        case .agent: skipsAgent = true
        }
    }

    @ViewBuilder private var relay: some View {
        if desk.keys.isEmpty {
            line("A relay needs a key first.")
            Button("Make a key") { skipsKeys = false }.prominent()
        } else {
            line(ServerSetup(words: .mac).installLead)
            CommandRow(ServerSetup.install)
            line(ServerSetup.pairLead)
            CommandRow(ServerSetup.pair)
            Button("Paste the link…") { navigation.wantsPairing = true }.prominent()
        }
    }

    @ViewBuilder private var sample: some View {
        line("The sample signs nothing.")
        Button("Show a sample request") {
            actions.showSample()
            tried = true
        }
        .prominent()
    }

    /// The relay is there, but no program uses it yet. The step ends by itself with the first request.
    @ViewBuilder private var agent: some View {
        HStack(spacing: Theme.Space.s) {
            ProgressView().controlSize(.small)
            NameText("Waiting for the first request").textRole(.value, color: Theme.Ink.secondary)
        }
        .accessibilityElement(children: .combine)
        line(ServerSetup.connectLead)
        CommandRow(ServerSetup.connect)
    }

    // MARK: The keys

    @ViewBuilder private var keys: some View {
        let offer = SetupKeys(desk)
        if let text = offer.text { NameText(text).textRole(.value) } else { line("They sign SSH logins and git commits.") }
        if let c = offer.command { CommandRow(c) }
        let buttons = ForEach(Array(offer.acts.enumerated()), id: \.element) { i, act in
            if i == 0 { Button(act.title) { run(act) }.prominent() } else { Button(act.title) { run(act) } }
        }
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Space.s) { buttons }
            VStack(alignment: .leading, spacing: Theme.Space.s) { buttons }
        }
        .disabled(desk.keyBusy)
        if desk.keyBusy, let work = desk.keyWork {
            HStack(spacing: Theme.Space.s) {
                ProgressView().controlSize(.small)
                Text(verbatim: work.text).textRole(.note)
            }
        } else if let message = desk.keyMessage, message.tone != .ok {
            NoticeNote(text: message.oneText)
        }
    }

    private func run(_ act: SetupKeys.Act) {
        switch act {
        case .makeMac, .tryAgain: make(allowPassword: false)
        case .password: asksForPassword = true
        case .add(let names): Task { @MainActor in for n in names { await actions.addFromYubiKey(n) } }
        case .load: sheet = .loadYubiKey
        case .makeYubiKey(let name): sheet = .createOnYubiKey(name)
        case .look: actions.readYubiKey()
        }
    }

    private func make(allowPassword: Bool) { Task { @MainActor in await actions.makeMacKeys(allowPassword) } }
}

/// What this Mac and its YubiKey can do for the first step. The first act is the main button.
struct SetupKeys: Equatable {
    enum Act: Hashable {
        case makeMac, tryAgain, password
        case add([String]), load, makeYubiKey(String)
        case look

        var title: String {
            switch self {
            case .makeMac: return "Make Mac keys"
            case .tryAgain: return "Try again"
            case .password: return "Use the login password…"
            case .add: return "Add the keys on this YubiKey"
            case .load: return "Load the YubiKey…"
            case .makeYubiKey: return "Make keys on the YubiKey…"
            case .look: return "Look for the YubiKey"
            }
        }
    }

    /// Only what the owner must do first.
    var text: String?
    var command: String?
    var acts: [Act]

    init(_ desk: DeskSnapshot) {
        let yk = desk.yubiKey, slots = desk.freeSlots.filter { $0.name != "yk-ca" }, loaded = slots.filter(\.inAgent).map(\.name)
        var yubiKey: Act?
        if yk.count == 1, let first = slots.first(where: { !$0.inAgent }) ?? slots.first {
            if !loaded.isEmpty {
                yubiKey = .add(loaded)
            } else if yk.loaded.isEmpty, !yk.isEmpty {
                yubiKey = .load
            } else {
                yubiKey = .makeYubiKey(first.name)
            }
        }
        if case .makeYubiKey? = yubiKey, yk.hasYkman == false { yubiKey = nil }
        // Only where a YubiKey is the one way: without ykman, nobody can make a key on it.
        let needsYkman = yk.count == 1 && yk.hasYkman == false && yubiKey == nil
        // Said before the click: the button leads to a command.
        let isEmpty = yk.isEmpty && yubiKey != nil ? "This YubiKey is empty. Its first key needs one command in Terminal." : nil
        let another = isEmpty != nil ? isEmpty : yk.count > 1 ? "Two YubiKeys are plugged in. Leave only one in to use it." : yk.count == 0 ? "To use a YubiKey, plug it in." : nil
        switch desk.macKeyTrouble {
        case nil:
            text = another
            acts = [.makeMac] + (yubiKey.map { [$0] } ?? [])
        case .touchID(let why)?:
            text = [why, another].compactMap { $0 }.joined(separator: " ")
            // A YubiKey that is there works now.
            acts = (yubiKey.map { [$0] } ?? []) + [.tryAgain, .password]
        case .other(let why)?:
            text = [why, another].compactMap { $0 }.joined(separator: " ")
            acts = [.tryAgain] + (yubiKey.map { [$0] } ?? [])
        case .noEnclave?:
            text = yk.count > 1 ? "This Mac has no Secure Enclave, so it needs a YubiKey. Two are plugged in: leave only one in."
                : yk.count == 0 ? "This Mac has no Secure Enclave, so it needs a YubiKey. Plug it in."
                : needsYkman ? "This Mac has no Secure Enclave, so it uses the YubiKey. To make keys on it, install ykman:"
                : ["This Mac has no Secure Enclave, so it uses the YubiKey.", isEmpty].compactMap { $0 }.joined(separator: " ")
            if needsYkman { command = "brew install ykman" }
            acts = yubiKey.map { [$0] } ?? [.look]
        }
    }
}

private extension View {
    /// The one blue button of the current step.
    func prominent() -> some View { buttonStyle(.borderedProminent).tint(Theme.Fill.accent) }
}

private struct SetupStep<More: View>: View {
    let state: SetupProgress.State
    let title: String
    let skip: () -> Void
    @ViewBuilder let more: More

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Size.leadGap) {
            mark.frame(width: Theme.Size.leadColumn, height: Theme.Space.xl).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                HStack(spacing: Theme.Space.s) {
                    Text(verbatim: title).textRole(state == .now ? .resultTitle : .row)
                    if state == .skipped { Text("Skipped").textRole(.note) }
                }
                .frame(maxWidth: .infinity, minHeight: Theme.Space.xl, alignment: .leading)
                .speaks(spoken)
                // Beside the title, so that it does not look like one more way to do the step.
                .overlay(alignment: .trailing) {
                    if state == .now { Button("Skip", action: skip).accessibilityLabel("Skip this step") }
                }
                more
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(Theme.rowPadding)
        .padding(.bottom, state == .now ? Theme.Space.xs : 0)
    }

    private var spoken: String { title + (state == .done ? ", done" : state == .skipped ? ", skipped" : "") }

    @ViewBuilder private var mark: some View {
        if state == .done {
            Icon(.approved, .fit(Theme.Space.l), color: Theme.Dot.ok)
        } else {
            Icon(.off, .fit(Theme.Space.l), color: Theme.Dot.idle)
        }
    }
}
#endif
