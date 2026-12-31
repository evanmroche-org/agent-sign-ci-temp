import AgentSignCore
import SwiftUI

/// Asks once after a pairing if the relay may send banners, and shows who handles one on its way. Until a
/// yes, the relay has no push address and no ticket.
struct PushPathPage: View {
    let relay: String
    let offer: BannerOffer
    /// This build has a push service. A relay that wants the push address itself then needs a switch first.
    var hasGateway = false
    var privacy: URL?
    var showsWay = false
    @State var isOwnRelay = false
    let answer: (Bool) -> Void

    var body: some View {
        let words = PhoneText.bannerOffer(offer, relay: relay)
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            NameText(words.fact).textRole(.act).accessibilityAddTraits(.isHeader)
            if needsSwitch {
                VStack(alignment: .leading, spacing: Theme.Space.s) {
                    NoticeBlock([PhoneText.directWarning(relay: relay)]) { _, _ in }
                    Toggle(isOn: $isOwnRelay) { NameText(PhoneText.ownRelay).textRole(.value) }
                        .toggleStyle(CardSwitch())
                        .accessibilityIdentifier("banners.switch.own")
                }
            }
            if let s = words.sentence { NameText(s).textRole(.value, color: Theme.Ink.secondary) }
            // An older relay does not seal its pushes, so the picture would be wrong.
            if offer == .direct || offer == .gateway {
                FoldRow("Who can read a banner", isOpen: showsWay) { BannerWay(relay: relay, byService: offer == .gateway) }
            }
            if offer == .gateway, let privacy { OutsideLink("Privacy policy", privacy) }
            VStack(spacing: Theme.Space.s) {
                if offer == .notPossible {
                    SheetButton("Close", .neutral) { answer(false) }
                } else if offer == .gateway || needsSwitch {
                    // Somebody else handles the banner or gets the address, so a no is the main button.
                    SheetButton("Not now") { answer(false) }
                    SheetButton("Turn on banners", .neutral, isReady: offer.mayTurnOn(hasGateway: hasGateway, isOwnRelay: isOwnRelay)) { answer(true) }
                } else {
                    SheetButton("Turn on banners") { answer(true) }
                    SheetButton("Not now", .neutral) { answer(false) }
                }
            }
        }
    }

    private var needsSwitch: Bool { offer.needsSwitch(hasGateway: hasGateway) }
}

/// In place of the question about the push service, while a parent or guardian must agree first.
struct ParentFirstPage: View {
    let relay: String
    let ask: () -> Void
    let close: () -> Void

    var body: some View {
        let words = PhoneText.parentFirst(relay: relay)
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            NameText(words.fact).textRole(.act).accessibilityAddTraits(.isHeader)
            if let s = words.sentence { NameText(s).textRole(.value, color: Theme.Ink.secondary) }
            VStack(spacing: Theme.Space.s) {
                SheetButton("Ask a parent or guardian", action: ask)
                SheetButton("Not now", .neutral, action: close)
            }
        }
    }
}

/// Every relay and its banners: why the app must stay open.
struct BannersPage: View {
    let home: HomeSnapshot

    var body: some View {
        List {
            Section {
                ForEach(home.relays) { r in
                    let page = RelayPageModel(r, in: home)
                    NavigationLink(value: Route.relay(r.id)) {
                        ListRow(lead: .mark(page.banners.tone), title: page.name, second: Self.text(page.banners))
                    }
                }
            } header: {
                ListHeader("Banners")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Relays")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// The title of a line in trouble says what is wrong. The others are only "Banners".
    private static func text(_ l: StateLine) -> String { l.title == "Banners" ? l.text ?? "" : l.title }
}
