import AgentSignCore
import SwiftUI

/// The keys that no server knows yet, with the steps for each one.
struct InstallKeysView: View {
    @EnvironmentObject private var model: AppModel
    var body: some View { InstallKeysPage(keys: model.keyInstalls) }
}

struct InstallKeysPage: View {
    let keys: [KeyInstall]

    var body: some View {
        PageList(title: "Install the keys", isInline: true) {
            Section { ForEach(keys) { k in NavigationLink(value: Route.installKey(k.id)) { InstallRow(install: k) } } }
        }
    }
}

struct InstallRow: View {
    let install: KeyInstall
    var opens = false

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            StepCircle(mark: install.isDone ? .done : .open)
            ListRow(lead: .none, title: install.key.label, second: install.isDone ? nil : install.place, opens: opens)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(install.isDone ? "Done" : "")
    }
}

/// The steps for one key.
struct InstallKeyView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let name: String

    var body: some View {
        if let k = model.keyInstalls.first(where: { $0.id == name }) {
            InstallKeyPage(install: k) { done in
                model.setInstalled([name], done)
                if done { dismiss() }
            }
        } else {
            EmptyPage(symbol: .key, words: PhoneText.keyIsGone)
        }
    }
}

struct InstallKeyPage: View {
    @Environment(\.openURL) private var openURL
    let install: KeyInstall
    let mark: (Bool) -> Void

    var body: some View {
        PageList(title: install.key.label) {
            BareSection(insets: EdgeInsets(top: 0, leading: Theme.Space.xs, bottom: Theme.Space.s, trailing: Theme.Space.xs)) { NameText(install.why).textRole(.value, color: Theme.Ink.secondary) }
            Section { SendRow(text: install.share) }
            Section { ForEach(Array(install.steps.enumerated()), id: \.offset) { step($0.element, $0.offset + 1) } }
            if install.isOptional, let guide = ServerSetup().page(.access).guide { Section { GuideRow(url: guide) } }
            BareSection { buttons }
        }
    }

    private func step(_ s: HelpStep, _ number: Int) -> some View {
        let url = number == 1 ? install.gitHub : nil
        return StepRow(number: number, step: s, button: url == nil ? nil : "Open GitHub here", look: .neutral) { if let url { openURL(url) } }
    }

    private var buttons: some View {
        VStack(spacing: Theme.Space.s) {
            if install.isDone {
                SheetButton("Not done", .neutral) { mark(false) }
            } else {
                SheetButton("Done") { mark(true) }
                if install.isOptional { SheetButton("Not needed", .neutral) { mark(true) } }
            }
        }
    }
}
