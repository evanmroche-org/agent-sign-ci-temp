import Foundation

/// Texts of the iPhone app that no other type holds.
public enum PhoneText {
    /// "a", "a and b", "a, b and c".
    static func list(_ names: [String]) -> String {
        guard names.count > 1, let last = names.last else { return names.first ?? "" }
        return "\(names.dropLast().joined(separator: ", ")) and \(last)"
    }

    /// The text with a full stop.
    static func sentence(_ s: String) -> String { s.hasSuffix(".") ? s : s + "." }

    /// After a tap on the banner of a relay that is not paired.
    public static let notPaired = Words(.notice, CardText.Banner.unpairedTap)
    /// The relays know only the connection key from before.
    public static let pairAgain = Words(.notice, "Pair each relay again", "This iPhone has a new connection key.")

    public static let keyIsGone = Words(.plain, "This key is gone")
    /// The owner made the missing keys.
    public static let newKeys = Words(.ok, "New keys made", "Install them on your servers and GitHub. Until then, logins fail.")

    /// Why a pasted or opened link is no good. `error`: from `PairingLink`.
    public static func badLink(_ error: Error) -> Words {
        switch "\(error)" {
        case "not an Agent Sign pairing link": return Words(.danger, "This is not an Agent Sign pairing link.", "It starts with agentsign://pair.")
        case "unsupported pairing link version": return Words(.notice, "This link needs a newer Agent Sign.", "Update the app.")
        default: return Words(.danger, "The link is not complete.", "Copy all of it.")
        }
    }

    public static let whyBanners = "A request waits for 60 seconds only. A banner tells you at once."

    /// Under the title of the question about banners.
    public static func bannerOffer(_ o: BannerOffer, relay: String) -> Words {
        switch o {
        case .direct: return Words(.plain, "Banners from \(relay)")
        case .gateway:
            return Words(.plain, "Banners from \(relay)",
                         "They go through the Agent Sign push service. It sees this iPhone’s push address, the network address of \(relay), and when a request comes. It cannot see what the request is, and it cannot approve.")
        case .olderRelay:
            return Words(.notice, "Banners from \(relay)",
                         "Until you update \(relay), Apple can read its name and the ID of each request.")
        case .notPossible:
            return Words(.gray, "\(relay) cannot send banners", "Keep this app open while your agent works.")
        }
    }

    /// A parent or guardian must agree before the owner can say yes to the push service.
    public static func parentFirst(relay: String) -> Words {
        Words(.plain, "A parent or guardian must agree first", "Banners from \(relay) go through the Agent Sign push service. Everything else works without them.")
    }
    /// iOS gave an error, or the owner closed its window.
    public static let parentNotAsked = Words(.notice, "The question was not sent", "Banners stay off. To ask again, turn them on.")
    /// The owner wants banners. iOS did not say what a significant change needs, or its notice did not show.
    public static let changeNotReady = Words(.notice, "iOS did not finish the check", "Try again in a minute. Everything else works.")
    /// Apple shows it in its own window, to an adult here, or to a parent on another device. An answer counts only for this
    /// text.
    public static let changeDescription = "This update of Agent Sign can send banners through a push service that its publisher runs. The service sees the push address of the iPhone with the app, the network address of the server that asks, and the time. It cannot read the requests. It stays off until somebody turns it on in the app."

    /// Before a yes that gives the relay the push address, in a build with a push service.
    public static func directWarning(relay: String) -> CardModel.NoticeItem {
        .init(level: .notice, fact: "\(relay) asks for this iPhone’s push address",
              sentence: "Only the publisher’s own relays need it. Another relay could use it to send false banners. If you did not expect this, choose Not now.")
    }
    public static let ownRelay = "This is my own relay and my own app"
}
