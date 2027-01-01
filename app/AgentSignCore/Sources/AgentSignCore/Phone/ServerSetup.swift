import Foundation

/// `Set up a server`: short pages with the commands of the guides (docs/operations.md, docs/agents.md,
/// contrib/README.md). A test finds each command there, so the two cannot drift apart.
public struct ServerSetup {
    public enum Topic: String, CaseIterable, Hashable, Identifiable, Sendable {
        /// The keys have pages of their own (`KeyInstall`). `access` is the one of the SSH access key.
        case relay, agent, access
        public var id: String { rawValue }
    }

    public struct Page: Identifiable {
        public var topic: Topic
        public var title: String
        public var steps: [HelpStep]
        /// The whole guide, with the other ways.
        public var guide: URL?
        public var id: Topic { topic }
        /// All steps as one text for the computer.
        public var script: String { HelpStep.script(steps) }
    }

    /// Installs the relay, pairs, and connects the agents.
    public static let install = "curl -fsSL https://github.com/evanmroche/agent-sign/releases/latest/download/get.sh | sudo sh"
    /// For a relay that is there.
    public static let pair = "sudo agent-sign pair"
    public static let connect = "agent-sign connect"

    public let pages: [Page]
    /// What stands over each command in the setup.
    public let installLead: String
    public static let pairLead = "Is the relay installed already? Run this:"
    public static let connectLead = "The install command connects your agent. To do it again, run this as the user that runs your agent:"
    public func page(_ t: Topic) -> Page { pages.first { $0.topic == t }! }

    /// `relay`: the name of a paired relay. `accessKey`: the public key line of the SSH access key. Nil: the
    /// examples of the guides. `words`: the device that shows it.
    public init(relay: String? = nil, accessKey: String? = nil, words w: DeviceWords = .iPhone) {
        let user = "the user that your agent runs as"
        installLead = "Run this on your Linux server. It installs the relay, a small program. Then \(w.isMac ? "paste the link" : "scan the code") that it shows:"
        pages = [
            Page(topic: .relay, title: "Install the relay", steps: [
                HelpStep("Run this on your Linux server", "The server and this \(w.name) need Tailscale. For your own https proxy, or an agent with a user of its own, see the full guide.",
                         .init(Self.install, w.isMac ? "Then paste the link that this shows:" : "Then scan the code that this shows:")),
            ], guide: URL(string: "https://github.com/evanmroche/agent-sign/blob/main/docs/operations.md#install-with-one-command")),
            Page(topic: .agent, title: "Connect your agent", steps: [
                HelpStep("Run this on your server", "Log in as the user that runs your agent. Do not use sudo. Then start your agent again from a new login.", .init(Self.connect)),
            ], guide: URL(string: "https://github.com/evanmroche/agent-sign/blob/main/docs/agents.md#connect")),
            Page(topic: .access, title: "SSH access", steps: [
                HelpStep("Find the address of the relay", "Run this there. Take the first address.", .init("hostname -I")),
                HelpStep("On the other server, trust the key", "Add this line to ~/.ssh/authorized_keys of the user that the agent logs in as. A session can add its own key there, and log in after the time ends. The full guide has a safer file, which needs root.",
                         .init(Self.trustLine(relay: relay, key: accessKey)), values: ["10.0.0.30": "the address of step 1"]),
                HelpStep("On the relay, install the helper", "As root, in the folder contrib of the source. Then set HostName in 50-agent-sign.conf to the other server.",
                         .init("install -m 0755 vm/agent-sign-unlock vm/agent-sign-lock /usr/local/bin/"),
                         .init("install -m 0644 vm/50-agent-sign.conf /etc/ssh/ssh_config.d/"),
                         .init("ssh-keyscan -t ed25519 10.0.0.1 > /etc/ssh/agent-sign_known_hosts"),
                         // Another machine could have answered the scan.
                         .init("ssh-keygen -lf /etc/ssh/agent-sign_known_hosts",
                               "Compare what this prints with ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub on the other server. Go on only when they are the same:"),
                         .init("loginctl enable-linger agent"),
                         values: ["10.0.0.1": "the address of the other server", "agent": user]),
                HelpStep("On the other server, limit open sessions", "The time that you pick stops only new logins. The full guide has the steps, under On the server."),
                HelpStep("Try it", "As the user of the agent. Approve on this \(w.name), then log in.", .init("agent-sign-unlock"), .init("ssh server")),
            ], guide: URL(string: "https://github.com/evanmroche/agent-sign/blob/main/contrib/README.md")),
        ]
    }

    /// The line that lets a server accept the certificates of a relay. Its address is an example.
    static func trustLine(relay: String?, key: String?) -> String {
        "cert-authority,principals=\"agent-sign-\(relay ?? "build-vm")\",from=\"10.0.0.30\",no-agent-forwarding,no-port-forwarding,no-X11-forwarding "
            + (key ?? "ecdsa-sha2-nistp256 AAAA... iphone-agent-sign-ca")
    }
}

extension HelpStep {
    /// The steps as text that a shell can read: all words are comments.
    static func script(_ steps: [HelpStep]) -> String {
        steps.enumerated().map { i, s in
            var lines = ["# \(steps.count > 1 ? "\(i + 1). " : "")\(s.title)"]
            if let t = s.text { lines.append("# \(t)") }
            for c in s.commands { lines += (c.lead.map { ["# \($0)"] } ?? []) + [c.line] }
            lines += s.values.map { "# \($0.example): \($0.meaning)" }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n") + "\n"
    }
}
