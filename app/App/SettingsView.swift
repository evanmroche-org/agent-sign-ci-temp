import AgentSignCore
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var removal = SettingsPage.Removal.none

    var body: some View {
        SettingsPage(page: SettingsModel(model.home()), hasDemo: model.openDemo != nil, links: .ofThisBuild, removal: removal) { a in
            switch a {
            case .openSettings: model.perform(.openSettings)
            case .setUpAgain: model.setUpAgain()
            case .tryDemo: model.openDemo?()
            case .replaceKeys: model.screens.show(.replaceKeys(nil))
            case .removeAll:
                removal = .runs
                Task {
                    let all = await model.engine.removeAll()
                    removal = .done(all.map { .init(relay: $0.relay.name, left: RelayPageModel.result($0.result, relay: $0.relay.name)) })
                }
            }
        }
    }
}

struct SettingsPage: View {
    enum Action { case openSettings, setUpAgain, tryDemo, replaceKeys, removeAll }

    /// The pages of the publisher. A build with no address has no row.
    struct Links {
        var privacy: URL?
        var support: URL?

        static var ofThisBuild: Links {
            func url(_ key: String) -> URL? {
                (Bundle.main.object(forInfoDictionaryKey: key) as? String).flatMap(URL.init).flatMap { $0.scheme == "https" ? $0 : nil }
            }
            return Links(privacy: url("AgentSignPrivacyURL"), support: url("AgentSignSupportURL"))
        }
    }

    enum Removal {
        struct Line: Identifiable {
            var relay: String
            /// What is left to do. Nil: nothing.
            var left: Words?
            var id: String { relay }
        }
        case none, runs, done([Line])
    }

    @AppStorage(Theme.showDetailsKey, store: UserDefaults.appGroup) private var showDetails = false
    let page: SettingsModel
    var hasDemo = false
    var links = Links()
    var removal = Removal.none
    @State var asks = false
    let act: (Action) -> Void

    var body: some View {
        PageList(title: "Settings") {
            Section {
                notice("Notifications", page.notifications)
                // Both open the same page of iOS, so this one shows only when it is the one that is off.
                if page.notifications == true, page.timeSensitive == false { notice("Time Sensitive", false) }
                Toggle(isOn: $showDetails) { Text("Always show details").textRole(.row) }.tint(Theme.Switch.on)
                NavigationLink(value: Route.deviceName) { ListRow(lead: .none, title: "Name for relays", trailing: page.deviceName) }
                if page.connectionKey.tone == .danger { FactLineRow(FactLine(page.connectionKey.title, page.connectionKey.text ?? "", isBad: true)) }
            }
            Section {
                NavigationLink(value: Route.serverSetup) { ListRow(lead: .none, title: "Set up a server") }
                ActionRow("Set up again") { act(.setUpAgain) }
                if hasDemo { ActionRow("Try the demo") { act(.tryDemo) } }
            }
            Section {
                NavigationLink(value: Route.versions) { ListRow(lead: .none, title: "Versions", trailing: page.version) }
                if let u = links.privacy { OutsideLink("Privacy policy", u, inList: true) }
                if let u = links.support { OutsideLink("Support", u, inList: true) }
            }
            last
        }
        .modifier(RemoveQuestion(words: RelayPageModel.removeAllQuestion, isAsking: $asks) { act(.removeAll) })
    }

    /// iOS keeps it, so it opens the page of iOS.
    private func notice(_ title: String, _ isOn: Bool?) -> some View {
        Button { act(.openSettings) } label: {
            ListRow(lead: .none, title: title, trailing: isOn.map { $0 ? "On" : "Off" }, opens: true)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var last: some View {
        if case .done(let lines) = removal {
            Section {
                ForEach(lines) { l in
                    VStack(alignment: .leading, spacing: Theme.Space.s) {
                        ListRow(lead: .mark(l.left?.tone ?? .ok), title: l.relay, second: l.left.map { $0.sentence ?? $0.fact } ?? "Removed")
                        if let c = l.left?.command { CommandRow(c) }
                    }
                }
            }
        }
        Section {
            if page.canReplaceKeys { ActionRow("Replace all keys…", isDestructive: true) { act(.replaceKeys) } }
            if case .runs = removal {
                ActionRow("Removing", isDestructive: true) {}.disabled(true)
            } else if page.hasRelays {
                ActionRow("Remove this iPhone from all relays…", isDestructive: true) { asks = true }
            }
        }
    }
}

struct DeviceNameView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        DeviceNamePage(name: model.home().deviceName) { name in
            do { try Store.setDeviceName(name) } catch { return "\(error)" }
            model.objectWillChange.send()
            model.path.removeAll { $0 == .deviceName }
            return nil
        }
    }
}

struct DeviceNamePage: View {
    let name: String
    @State private var typed: String
    @State private var problem: String?
    /// Returns what is wrong, or nil.
    let save: (String) -> String?

    init(name: String, save: @escaping (String) -> String?) {
        self.name = name
        self.save = save
        _typed = State(initialValue: name)
    }

    var body: some View {
        FormPage(title: "Name for relays") {
            FormField("Name for relays", showsLabel: false, text: $typed)
            FieldNote(problem ?? SettingsModel.nameFooter, isError: problem != nil)
            SheetButton("Save", isReady: DeviceName.typed(typed).map { $0 != name } ?? false) { problem = save(typed) }
        }
    }
}

/// A page of the publisher, which opens in Safari.
struct OutsideLink: View {
    private let title: String
    private let url: URL
    private let inList: Bool

    /// `inList`: the row of the list is high enough for a finger.
    init(_ title: String, _ url: URL, inList: Bool = false) {
        self.inList = inList
        self.title = title
        self.url = url
    }

    var body: some View {
        Link(destination: url) {
            HStack {
                Text(verbatim: title).textRole(.row).multilineTextAlignment(.leading)
                Spacer(minLength: Theme.Space.s)
                Icon(.opensSafari, .accessory, color: Theme.Ink.secondary).accessibilityHidden(false).accessibilityLabel("Opens in Safari")
            }
            .frame(minHeight: inList ? nil : Theme.Size.hitArea)
            .contentShape(Rectangle())
        }
    }
}
