import Foundation

/// How the banners of a relay reach this iPhone.
public enum BannerPath: CaseIterable, Sendable {
    /// The relay has the push address, and sends them to Apple itself.
    case direct
    /// The relay has a ticket, and sends them through the push service of the app's publisher.
    case gateway

    /// The path that counts for a relay. `offer`: nil when the relay gave no answer since the start. Then
    /// the last choice says it.
    static func of(_ offer: BannerOffer?, gatewayChoice: Bool?, sent: PushSent?, gateway: PushGateway?) -> BannerPath {
        if let offer { return offer.path }
        return gateway != nil && gatewayChoice != nil && sent?.token.isEmpty != false ? .gateway : .direct
    }
}

/// The banners of one relay on this iPhone.
public enum BannerState: Equatable, Sendable {
    /// The owner was not asked yet.
    case notAsked
    case on
    case off
    /// The relay cannot send any to this copy of the app.
    case notPossible
    /// They are on, and the relay does not have the push address or the ticket.
    case noAddress
    /// The relay says that the last one did not go out.
    case failing
    /// The owner wants them, but the most relays that can send some to this iPhone have a key already.
    case tooMany

    /// The owner wants them, and the relay can send them.
    public var isWanted: Bool { self == .on || self == .noAddress || self == .failing }

    /// `offer`, `status`: what the relay said last, and when. `choice`: the one for `path`. `sent`: what it took last.
    /// `ticketTo`: the push key and the service that a ticket must be for now. Nil: the relay did not say its push key yet.
    static func of(_ offer: BannerOffer?, path: BannerPath, choice: Bool?, status: RelayStatus?, at: Date?, sent: PushSent?, token: String?, env: String, ticketTo: String? = nil, now: Date) -> BannerState {
        if offer == .notPossible { return .notPossible }
        guard let choice else { return .notAsked }
        guard choice else { return .off }
        guard let token, let sent, sent.env == env else { return .noAddress }
        guard path == .gateway ? sent.ticket?.address == TicketSent.name(token) : sent.token == token else { return .noAddress }
        // The app or the relay has another key since that ticket. The service can refuse the old one.
        if path == .gateway, let ticketTo, sent.ticket?.to != ticketTo { return .noAddress }
        // The relay drops a ticket at its end. It may not have said so yet.
        if path == .gateway, let t = sent.ticket, TimeInterval(t.ends) <= now.timeIntervalSince1970 { return .noAddress }
        // What the relay said before the last send is old.
        guard let push = status?.push, let at, at > sent.at else { return .on }
        switch push.state {
        case "no_address": return .noAddress
        case "failing": return .failing
        default: return .on
        }
    }
}

/// What the app can offer for a relay.
public enum BannerOffer: Equatable, Sendable {
    /// The relay sends them itself, through Apple.
    case direct
    /// The relay sends them through the push service that this app was built with.
    case gateway
    case notPossible
    /// An older relay, which does not seal its pushes. They work, and Apple can read the relay's name.
    case olderRelay

    var path: BannerPath { self == .gateway ? .gateway : .direct }

    /// `gateway`: the push service of this build. It sends only to production.
    static func of(_ push: RelayStatus.Push?, topic: String, gateway: PushGateway? = nil, env: String = Store.apnsEnv) -> BannerOffer {
        guard let push else { return .olderRelay }
        if push.direct(to: topic) { return .direct }
        guard let gateway, push.mode == "gateway", push.host == gateway.host, push.pushKey?.count == 32, env == "production" else { return .notPossible }
        return .gateway
    }

    /// True when a yes gives the relay the push address, in a build whose relays need only a ticket. Then only
    /// the publisher's own relays have a use for it. Any relay can claim to be one, also with no push state.
    public func needsSwitch(hasGateway: Bool) -> Bool { hasGateway && (self == .direct || self == .olderRelay) }

    /// True when `Turn on banners` works. `isOwnRelay`: the switch is on.
    public func mayTurnOn(hasGateway: Bool, isOwnRelay: Bool) -> Bool { self != .notPossible && (isOwnRelay || !needsSwitch(hasGateway: hasGateway)) }
}
