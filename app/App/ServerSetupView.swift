import AgentSignCore
import SwiftUI

struct ServerPageView: View {
    @EnvironmentObject private var model: AppModel
    let topic: ServerSetup.Topic

    var body: some View {
        let setup = ServerSetup(relay: model.engine.relays.last?.name, accessKey: Keys.sshLine(.sshCA))
        ServerTopicPage(page: setup.page(topic), agent: topic == .agent ? model.home().agentLine : nil)
    }
}

/// `Set up a server`: every page with steps, in their order.
struct ServerSetupPage: View {
    var body: some View {
        PageList(title: "Set up a server") {
            Section {
                let setup = ServerSetup()
                row(1, setup.page(.relay).title, .serverPage(.relay))
                row(2, setup.page(.agent).title, .serverPage(.agent))
                row(3, "Install the keys", .installKeys)
            }
        }
    }

    private func row(_ n: Int, _ title: String, _ route: Route) -> some View {
        NavigationLink(value: route) { ListRow(lead: .none, title: "\(n). \(title)") }
    }
}

/// One of the pages.
struct ServerTopicPage: View {
    let page: ServerSetup.Page
    /// On the page that connects the agent: did a request come?
    var agent: StateLine?

    var body: some View {
        PageList(title: page.title) {
            if let agent { Section { StateRow(line: agent) } }
            StepSections(steps: page.steps, script: page.script, guide: page.guide)
        }
    }
}

/// Commands are for a computer, so each page can send them there.
struct SendRow: View {
    let text: String

    var body: some View { ShareLink(item: text) { ListRow(lead: .action(.share), title: "Send to your computer").multilineTextAlignment(.leading) } }
}

struct StepSections: View {
    let steps: [HelpStep]
    let script: String
    let guide: URL?

    var body: some View {
        Section { SendRow(text: script) }
        Section { ForEach(Array(steps.enumerated()), id: \.offset) { StepRow(number: steps.count > 1 ? $0.offset + 1 : nil, step: $0.element) } }
        if let guide { Section { GuideRow(url: guide) } }
    }
}

struct GuideRow: View {
    let url: URL

    var body: some View {
        Link(destination: url) {
            HStack {
                Text("Full guide").textRole(.row, color: Theme.Ink.link)
                Spacer(minLength: Theme.Space.s)
                Icon(.opensSafari, .accessory, color: Theme.Ink.secondary).accessibilityHidden(false).accessibilityLabel("Opens in Safari")
            }
        }
    }
}
