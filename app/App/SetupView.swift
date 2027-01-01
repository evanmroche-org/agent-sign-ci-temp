import AgentSignCore
import SwiftUI

/// The first start, with the state of the app.
struct SetupView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    @State private var keyStep = SetupPage.KeyStep.ready
    @State private var isAsking = false
    let home: HomeSnapshot
    let setup: SetupModel

    var body: some View {
        Group {
            if setup.current == nil {
                SetupDonePage(relay: home.relays.last?.relay.name ?? "", isConnected: setup.steps.contains { $0.step == .agent && $0.state == .done }, keys: model.keyInstalls, open: { model.path = [$0] }, done: { model.finishSetup() })
            } else {
                SetupPage(setup: setup, relays: home.relays, keyStep: keyStep, isAsking: isAsking,
                          hasDemo: model.openDemo != nil, act: act)
            }
        }
        // The owner can come back from Settings with a passcode or Face ID.
        .onChange(of: phase, initial: true) {
            guard phase == .active, keyStep != .making else { return }
            if let why = model.keyObstacle() { keyStep = .blocked(why) } else if case .blocked = keyStep { keyStep = .ready }
        }
    }

    private func act(_ a: SetupPage.Action) {
        switch a {
        case .makeKeys:
            keyStep = .making
            Task { keyStep = await model.makeMissingKeys(quiet: true).map { .failed($0) } ?? .ready }
        case .openSettings: if let u = URL(string: UIApplication.openSettingsURLString) { openURL(u) }
        case .openNotices: model.perform(.openSettings)
        case .scan: model.screens.show(.scan)
        case .paste: model.screens.show(.paste)
        case .banners:
            guard let r = home.relays.last(where: { $0.banners == .notAsked }) ?? home.relays.last else { return }
            isAsking = true
            Task {
                await model.askBanners(rk: r.id)
                isAsking = false
            }
        case .demo: model.perform(.tryDemo)
        case .skip(let step): model.skip(step)
        }
    }
}

/// Four steps on one screen: keys, relay, banners, agent. Only the step that comes now is open.
struct SetupPage: View {
    enum KeyStep: Equatable {
        case ready, making
        case failed(Words)
        /// iOS makes no key now. Its settings can change that.
        case blocked(Words)
    }

    enum Action { case makeKeys, openSettings, openNotices, scan, paste, banners, demo, skip(SetupStep) }

    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.lessMotion) private var lessMotion
    let setup: SetupModel
    let relays: [RelayState]
    var keyStep = KeyStep.ready
    /// The relay is asked now if it can send banners.
    var isAsking = false
    var hasDemo = false
    var act: (Action) -> Void = { _ in }

    var body: some View {
        ScrollViewReader { scroll in
            // In large text the next step can be under the screen.
            steps.onChange(of: setup.current) { _, now in withAnimation(lessMotion ? nil : .default) { scroll.scrollTo(now) } }
        }
        .background(Theme.background)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let now = setup.current {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Skip") { act(.skip(now)) }.disabled(keyStep == .making)
                }
            }
        }
    }

    private var steps: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    NameText("Set up Agent Sign").textRole(.pageTitle).accessibilityAddTraits(.isHeader)
                    // In large text, the step that comes now needs the room.
                    if setup.current == .keys || !size.isAccessibilitySize {
                        NameText("Your coding agent asks to log in or to sign a commit. You approve here.").textRole(.row, color: Theme.Ink.secondary)
                    }
                }
                .padding(.horizontal, Theme.Space.xs)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(setup.steps.indices, id: \.self) { i in
                        if i > 0 { Hairline() }
                        step(setup.steps[i], number: i + 1).padding(Theme.Space.l).id(Optional(setup.steps[i].step))
                    }
                }
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                if hasDemo, setup.steps.contains(where: { $0.step == .pair && $0.state != .done }) {
                    TextButton("Try the demo") { act(.demo) }.frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.bottom, Theme.Space.xl)
        }
    }

    // MARK: Steps

    @ViewBuilder private func step(_ s: SetupModel.Step, number: Int) -> some View {
        let isNow = s.state == .now
        switch s.step {
        case .keys: SetupStepRow(number, s.state, "Make your keys") { if isNow { keysNow } }
        case .pair: SetupStepRow(number, s.state, "Connect your server") { if isNow { pairNow } }
        case .banners: banners(s.state, number)
        // The step ends by itself with the first request.
        case .agent:
            SetupStepRow(number, s.state, "Connect your agent") {
                if isNow {
                    HStack(spacing: Theme.Space.s) {
                        ProgressView()
                        NameText("Waiting for the first request").textRole(.value, color: Theme.Ink.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    command(ServerSetup.connect, ServerSetup.connectLead)
                }
            }
        }
    }

    @ViewBuilder private func banners(_ state: SetupModel.StepState, _ number: Int) -> some View {
        if state == .done, relays.allSatisfy({ $0.banners == .notPossible }) {
            SetupStepRow(number, state, "\(relays.count == 1 ? relays[0].relay.name : "\(relays.count) relays") cannot send banners", mark: .off) {}
        } else if state == .now, setup.noticesDenied {
            SetupStepRow(number, state, "Notifications are off", mark: .notice) {
                line("Requests show only while this app is open.")
                SheetButton(CardText.turnOnInSettings) { act(.openNotices) }
            }
        } else {
            SetupStepRow(number, state, "Choose banners") {
                if state == .now {
                    line("A request waits for 60 seconds only. A banner tells you at once.")
                    SheetButton("Choose…", isRunning: isAsking) { act(.banners) }
                }
            }
        }
    }

    @ViewBuilder private var keysNow: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            ForEach(PhoneKey.defaults, id: \.raw) { k in
                KeyLine(symbol: HomeSnapshot.symbol(k.kind), name: k.label, use: SetupModel.use(k.kind))
            }
        }
        switch keyStep {
        case .ready: SheetButton("Make keys") { act(.makeKeys) }
        case .making: SheetButton("Making keys", isRunning: true) {}
        case .failed(let why):
            FieldNote(Self.text(why), isError: true)
            SheetButton("Try again") { act(.makeKeys) }
        case .blocked(let why):
            StatusNote(Self.text(why))
            SheetButton("Open Settings") { act(.openSettings) }
        }
    }

    @ViewBuilder private var pairNow: some View {
        let setup = ServerSetup()
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            command(ServerSetup.install, setup.installLead)
            SendRow(text: setup.page(.relay).script).frame(minHeight: Theme.Size.hitArea)
        }
        command(ServerSetup.pair, ServerSetup.pairLead)
        VStack(spacing: 0) {
            SheetButton(PairProblem.scanTitle) { act(.scan) }.padding(.bottom, Theme.Space.xs)
            TextButton("Paste a link") { act(.paste) }
        }
        .frame(maxWidth: .infinity)
        // The last link has room of its own under its text.
        .padding(.bottom, -Theme.Space.m)
    }

    private func command(_ command: String, _ lead: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            line(lead)
            CommandRow(command)
        }
    }

    private func line(_ text: String) -> some View { NameText(text).textRole(.value, color: Theme.Ink.secondary) }

    static func text(_ w: Words) -> String {
        guard let s = w.sentence else { return w.fact }
        return w.fact + (w.fact.hasSuffix(".") ? " " : ". ") + s
    }
}

/// The mark of a step: an empty circle, and a check when it is done.
struct StepCircle: View {
    enum Mark { case open, done, off, notice }

    @ScaledMetric(relativeTo: .headline) private var side: CGFloat = 22
    let mark: Mark

    var body: some View {
        Group {
            switch mark {
            case .open: Circle().strokeBorder(Theme.controlBorder, lineWidth: 1.5)
            case .done: Icon(.approved, .fit(side), color: Theme.Dot.ok)
            case .off: Icon(.denied, .fit(side), color: Theme.Dot.idle)
            case .notice: Icon(.notice, .fit(side), color: Theme.Dot.warning)
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}

/// A step: its mark, its title, and what to do now.
private struct SetupStepRow<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var size
    let number: Int
    let state: SetupModel.StepState
    let title: String
    let mark: StepCircle.Mark
    let content: Content

    /// `mark`: nil for the one of the state.
    init(_ number: Int, _ state: SetupModel.StepState, _ title: String, mark: StepCircle.Mark? = nil, @ViewBuilder content: () -> Content) {
        (self.number, self.state, self.title, self.mark) = (number, state, title, mark ?? (state == .done ? .done : .open))
        self.content = content()
    }

    var body: some View {
        // In large text the words and the buttons need the whole width.
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Space.s))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Theme.Space.m))
        layout {
            StepCircle(mark: mark)
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                NameText(title).textRole(state == .now ? .button : .row, color: state == .now || state == .done ? nil : Theme.Ink.secondary)
                    .accessibilityLabel(Text(verbatim: spoken))
                    .accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if state == .skipped { Text("Skipped").textRole(.note).padding(.top, -Theme.Space.s).accessibilityHidden(true) }
                content
            }
        }
    }

    private var spoken: String {
        switch state {
        case .done: return "Step \(number), done. \(title)"
        case .skipped: return "Step \(number), skipped. \(title)"
        case .now, .later: return "Step \(number). \(title)"
        }
    }
}

/// A key, and what it is for when its name does not say it.
private struct KeyLine: View {
    let symbol: Symbols
    let name: String
    let use: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.m) {
            Icon(symbol, .row, color: Theme.Ink.secondary)
            VStack(alignment: .leading, spacing: 0) {
                NameText(name).textRole(.value)
                if let use { NameText(use).textRole(.note) }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Something that the owner must do first. It is no fault, so it is not red.
private struct StatusNote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            Icon(.notice, .text, color: Theme.Dot.warning)
            NameText(text).textRole(.value)
        }
    }
}

/// A quiet button that is only text.
private struct TextButton: View {
    let title: String
    let action: () -> Void
    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(verbatim: title).textRole(.value, color: Theme.Ink.link).fontWeight(.medium).frame(minHeight: Theme.Size.hitArea)
        }
        .buttonStyle(PressStyle())
    }
}

// MARK: - The end

struct PairedHeader: View {
    let relay: String

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Space.s) {
            StepCircle(mark: .done)
            NameText("\(relay) is paired").textRole(.status).accessibilityAddTraits(.isHeader)
        }
    }
}

/// The last screen of the setup: what is left on the servers. The main button opens the first step that is left.
struct SetupDonePage: View {
    let relay: String
    /// A request came.
    let isConnected: Bool
    let keys: [KeyInstall]
    var open: (Route) -> Void = { _ in }
    let done: () -> Void

    var body: some View {
        let next: Route? = isConnected ? keys.next.map { .installKey($0.id) } : .serverPage(.agent)
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.xl) {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    PairedHeader(relay: relay)
                    if let text = isConnected ? keys.left : "No request comes before you connect your agent." { NameText(text).textRole(.value, color: Theme.Ink.secondary) }
                }
                .padding(.horizontal, Theme.Space.xs)
                VStack(spacing: 0) {
                    if !isConnected {
                        row(.serverPage(.agent)) {
                            HStack(spacing: Theme.Space.m) {
                                StepCircle(mark: .open)
                                ListRow(lead: .none, title: "Connect your agent", second: "Waiting for the first request", opens: true)
                            }
                        }
                    }
                    ForEach(keys) { k in
                        if !isConnected || k.id != keys.first?.id { Hairline(inset: Theme.Space.l) }
                        row(.installKey(k.id)) { InstallRow(install: k, opens: true) }
                    }
                }
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                VStack(spacing: Theme.Space.s) {
                    if let next {
                        SheetButton("Continue") { open(next) }
                        TextButton("Later", action: done)
                    } else {
                        SheetButton("Done", action: done)
                    }
                }
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.vertical, Theme.Space.xl)
        }
        .background(Theme.background)
    }

    private func row<V: View>(_ route: Route, @ViewBuilder _ label: () -> V) -> some View {
        Button { open(route) } label: {
            label().padding(EdgeInsets(top: Theme.Space.m, leading: Theme.Space.l, bottom: Theme.Space.m, trailing: Theme.Space.l))
        }
        .buttonStyle(PressStyle())
    }
}
