import CryptoKit
import Foundation

/// The push service that this app was built with (design: "The push service"). A relay of another
/// person has no Apple key, so it sends its banners through this service.
public struct PushGateway: Equatable, Sendable {
    /// The host name, in small letters.
    public var host: String
    var keyID: UInt8
    /// The X25519 key that seals the tickets.
    var key: Data

    /// Both settings or none. Nil: this build has no push service, and offers none. app/build.sh and app/check-app.sh have the same rules.
    init?(info: [String: Any]) {
        guard let host = info["AgentSignPushGateway"] as? String, let text = info["AgentSignPushGatewayKey"] as? String,
              host.utf8.count <= 253, host.range(of: #"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*\z"#, options: .regularExpression) != nil,
              text.range(of: #"^(0|[1-9][0-9]{0,2}):[A-Za-z0-9+/]{43}=\z"#, options: .regularExpression) != nil,
              let colon = text.firstIndex(of: ":"), let id = UInt8(text[..<colon]),
              let key = Data(base64Encoded: String(text[text.index(after: colon)...])), key.count == 32 else { return nil }
        (self.host, keyID, self.key) = (host, id, key)
    }
}

/// A sealed push address. It lets one relay send banners to this iPhone through the push service. The
/// relay cannot read it. `relay/internal/pushwire/ticket.go` opens it.
struct PushTicket {
    static let suite = HPKE.Ciphersuite(kem: .Curve25519_HKDF_SHA256, kdf: .HKDF_SHA256, aead: .chaChaPoly)
    static let textSize = 512
    /// How long a ticket works, and when the app makes a new one.
    static let life: TimeInterval = 90 * 86400
    static let renewal: TimeInterval = 30 * 86400

    /// The push address, in small hex.
    var token: String
    /// The key that this relay signs its pushes with. Another relay cannot use the ticket.
    var pushKey: Data
    var owner: TicketOwner
    /// Unix time.
    var ends: Int

    static func info(host: String) -> Data { Data("agent-sign-push-ticket-v1\n\(host)".utf8) }

    /// Written by hand, so that the service gets exactly the fields that it takes. No value here needs an escape.
    func text() throws -> Data {
        guard token.range(of: #"^[0-9a-f]{64,200}\z"#, options: .regularExpression) != nil, pushKey.count == 32 else {
            throw KeyError("The push address or the push key has another form.")
        }
        let end = Data(SHA256.hash(data: owner.secret)).base64EncodedString()
        let json = #"{"v":1,"tok":"\#(token)","pk":"\#(pushKey.base64EncodedString())","id":"\#(owner.id.base64URL)","exp":\#(ends),"rev":"\#(end)"}"#
        // Every ticket has the same length.
        return Data(json.utf8) + Data(repeating: 0x20, count: Self.textSize - json.utf8.count)
    }

    func sealed(to g: PushGateway) throws -> Data {
        var s = try HPKE.Sender(recipientKey: Curve25519.KeyAgreement.PublicKey(rawRepresentation: g.key), ciphersuite: Self.suite, info: Self.info(host: g.host))
        let box = try s.seal(text())
        return Data([g.keyID]) + s.encapsulatedKey + box
    }
}

/// What stays the same in every ticket for one relay. The secret can end them all, in a later version
/// of the service.
struct TicketOwner: Equatable {
    var id: Data
    var secret: Data

    private static let items = PushItems(name: "ticket")

    /// Makes the first one.
    static func current(_ rk: String) throws -> TicketOwner {
        if let d = try items.data(rk), d.count == 48 { return TicketOwner(id: Data(d.prefix(16)), secret: Data(d.suffix(32))) }
        let new = SymmetricKey(size: .init(bitCount: 48 * 8)).withUnsafeBytes { Data($0) }
        try items.write(new, rk)
        return TicketOwner(id: Data(new.prefix(16)), secret: Data(new.suffix(32)))
    }

    static func keepOnly(_ rks: [String]) throws { try items.keepOnly(rks) }
}

/// The ticket that a relay took last, without the ticket.
struct TicketSent: Codable, Equatable {
    /// Names the push address without telling it: here a push address means a yes to direct banners.
    var address: String
    /// Names the push key and the service.
    var to: String
    var made: Date
    var ends: Int

    init(token: String, pushKey: Data, gateway g: PushGateway, made: Date) {
        address = Self.name(token)
        to = Self.name(pushKey: pushKey, gateway: g)
        self.made = made
        ends = Int(made.addingTimeInterval(PushTicket.life).timeIntervalSince1970)
    }

    static func name(pushKey: Data, gateway g: PushGateway) -> String {
        Data(SHA256.hash(data: pushKey + Data([g.keyID]) + g.key + Data(g.host.utf8))).hex
    }
    static func name(_ token: String) -> String { Data(SHA256.hash(data: Data(token.utf8))).hex }

    /// True when the relay needs no new ticket. A clock that was wrong gives a new one.
    func isGood(for new: TicketSent) -> Bool {
        address == new.address && to == new.to && (0..<PushTicket.renewal).contains(new.made.timeIntervalSince(made))
    }
}
