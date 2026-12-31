import AgentSignCore
import SwiftUI
import UIKit
import UserNotifications
import UserNotificationsUI

/// The long-press view: the checked request, then Approve (Face ID, signs here) or Deny.
/// The notification has no actions, because the Face ID keys cannot sign in the background.
final class NotificationViewController: UIViewController, UNNotificationContentExtension {
    private var host: UIHostingController<AnyView>?
    private lazy var cards = NotificationCards(
        make: { [weak self] i in
            let c = Self.controller(i)
            c.onAction = { if $0 == .openApp { self?.openApp() } }
            return c
        },
        removeBanner: { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [$0]) },
        close: { [weak self] in self?.extensionContext?.dismissNotificationContentExtension() })

    override func viewDidLoad() {
        super.viewDidLoad()
        RelayClient.appVersion = ReleaseVersion.app.text
    }

    /// Apple says that iOS calls this again for a new push while the card is open. iOS 26 does not, so
    /// `watchBanners` looks for it.
    func didReceive(_ notification: UNNotification) {
        if let i = Self.item(notification) { return add(i) }
        if notification.request.content.categoryIdentifier == DemoBanner.category {
            // A push with this category shows no card.
            return DemoBanner.isOwn(notification.request) ? showDemo() : showNoRequest(isLocked: false)
        }
        showNoRequest(isLocked: PushWire.open(notification.request.content.userInfo) == .unreadable)
    }

    /// Nil: the notification names no request of a paired relay.
    private static func item(_ n: UNNotification) -> NotificationCards.Item? {
        let info = n.request.content.userInfo, id = n.request.identifier
        guard n.request.content.categoryIdentifier == Banners.category else { return nil }
        #if DEBUG && targetEnvironment(simulator)
        if let sample = info["sample"] as? String { return .init(notification: id, relay: SampleController.relay, rid: sample) }
        #endif
        guard case .request(let relay, let rid, let exp) = PushWire.open(info) else { return nil }
        return .init(notification: id, relay: relay, rid: rid, exp: exp, cached: info["signed"] as? Data)
    }

    /// Finds the requests whose banners came before or after the card opened.
    private func watchBanners() {
        Task { [weak self] in
            while self != nil {
                let all = await UNUserNotificationCenter.current().deliveredNotifications()
                self?.cards.sync(all.sorted { $0.date < $1.date }.compactMap(Self.item))
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func showNoRequest(isLocked: Bool) {
        // It must not take the place of a request.
        guard cards.current == nil else { return }
        let card = NoRequestCard(isLocked: isLocked) { [weak self] in self?.openApp() }
        mount(card.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [weak self] in self?.setHeight($0) }
            .fixedSize(horizontal: false, vertical: true))
    }

    /// The card of the demo. A real request takes its place.
    private func showDemo() {
        guard cards.current == nil else { return }
        let run = DemoRun(showDetails: UserDefaults.appGroup.bool(forKey: Theme.showDetailsKey))
        mount(DemoCard(run, space: space, end: { [weak self] in
            DemoBanner.remove()
            self?.extensionContext?.dismissNotificationContentExtension()
        }, onHeight: { [weak self] in self?.setHeight($0) }))
    }

    private func add(_ i: NotificationCards.Item) {
        let isFirst = cards.current == nil
        cards.add(i)
        guard isFirst else { return }
        watchBanners()
        mount(NotificationCard(cards, space: space, open: { [weak self] in self?.openApp($0) }, onHeight: { [weak self] in self?.setHeight($0) }))
    }

    private static func controller(_ i: NotificationCards.Item) -> RequestController {
        #if DEBUG && targetEnvironment(simulator)
        if let kind = SampleController.Kind(rawValue: i.rid) {
            Sample.fixProcess() // The time zone of the samples, so that a time on the card fits the clock of the pictures.
            return SampleController.make(kind)
        }
        #endif
        let cached = i.cached.flatMap { try? JSONDecoder().decode(SignedResponse.self, from: $0) }
        return RequestController(relay: i.relay, requestID: i.rid, cached: cached)
    }

    /// iOS does not tell the app which link was used, so the card writes it down first.
    private func openApp(_ page: Store.Page = .request) {
        if let c = cards.current { Store.setTarget(page, rid: c.requestID, rk: c.relay.rk) }
        extensionContext?.performNotificationDefaultAction()
    }

    /// iOS cuts off the rest of a higher card, with the buttons, and gives no value that says so:
    /// see `NotificationSpace`.
    private var space: CGFloat {
        let screen = view.window?.windowScene?.screen ?? UIScreen.main
        return NotificationSpace.height(screen: screen.bounds.height)
    }

    private func mount(_ v: some View) {
        host?.view.removeFromSuperview()
        host?.removeFromParent()
        let h = UIHostingController(rootView: AnyView(v.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)))
        h.view.backgroundColor = UIColor(Theme.cardPage)
        h.safeAreaRegions = []
        // With no size, the first layout would find that nothing fits.
        h.view.frame = view.bounds
        addChild(h)
        h.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(h.view)
        NSLayoutConstraint.activate([
            h.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            h.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            h.view.topAnchor.constraint(equalTo: view.topAnchor),
            h.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        h.didMove(toParent: self)
        host = h
    }

    /// The card says how high it wants to be. The extension takes that height.
    private func setHeight(_ h: CGFloat) {
        guard h > 0, abs(preferredContentSize.height - ceil(h)) > 0.5 else { return }
        preferredContentSize = CGSize(width: view.bounds.width, height: ceil(h))
    }
}
