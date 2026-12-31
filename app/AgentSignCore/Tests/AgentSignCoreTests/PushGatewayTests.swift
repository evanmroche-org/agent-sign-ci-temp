import CryptoKit
import Foundation
import UserNotifications
import XCTest
@testable import AgentSignCore

/// The push service: the ticket, what a relay gets in place of the push address, and the question about it.
@MainActor
final class PushGatewayTests: XCTestCase {
    /// Its keychain and its relays. Its own tests do not run here.
    private let push = PushTests()
    private let address = String(repeating: "0a", count: 32)
    private let other = String(repeating: "0b", count: 32)
    private let rawKey = Curve25519.KeyAgreement.PrivateKey()
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private let pushKey = Data(repeating: 5, count: 32)

    private var gateway: PushGateway { Self.gateway("push.example.com", 7, rawKey.publicKey.rawRepresentation)! }

    private static func gateway(_ host: Any, _ id: Any, _ key: Data) -> PushGateway? {
        PushGateway(info: ["AgentSignPushGateway": host, "AgentSignPushGatewayKey": "\(id):\(key.base64EncodedString())"])
    }

    override func setUp() async throws {
        try push.setUpWithError()
        Store.testAPNSEnv = "production"
    }

    override func tearDown() async throws {
        // In an async function, the plain name means the async one.
        let end: () -> Void = push.tearDown
        end()
        Store.testAPNSEnv = nil
    }

    // MARK: The ticket

    private struct Vectors: Decodable {
        struct Want: Decodable { var tok, id: String; var pk: Data; var exp: Int }
        var host: String
        var key_id: UInt8
        var `private`, `public`, secret, sealed: Data
        var want: Want
    }

    /// The text in a ticket, as the service reads it.
    private func opened(_ ticket: Data, _ key: Curve25519.KeyAgreement.PrivateKey, host: String) throws -> Data {
        XCTAssertEqual(ticket.count, 1 + 32 + 512 + 16)
        var r = try HPKE.Recipient(privateKey: key, ciphersuite: PushTicket.suite, info: PushTicket.info(host: host), encapsulatedKey: Data(ticket.dropFirst().prefix(32)))
        return try r.open(Data(ticket.dropFirst(33)))
    }

    /// The same file as the Go tests. The service made this ticket, and the app makes the same text byte for byte.
    func testTheTicketOfTheGoCode() throws {
        let v = try JSONDecoder().decode(Vectors.self, from: PushTests.vectors("ticket.json"))
        let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: v.private)
        let id = try XCTUnwrap(Data(base64URL: v.want.id))
        let mine = PushTicket(token: v.want.tok, pushKey: v.want.pk, owner: TicketOwner(id: id, secret: v.secret), ends: v.want.exp)
        XCTAssertEqual(v.sealed.first, v.key_id)
        XCTAssertEqual(try opened(v.sealed, key, host: v.host), try mine.text())
        let g = try XCTUnwrap(Self.gateway(v.host, v.key_id, v.public)), sealed = try mine.sealed(to: g)
        XCTAssertEqual(sealed.first, 7)
        XCTAssertEqual(try opened(sealed, key, host: v.host), try mine.text())
        XCTAssertNotEqual(sealed, try mine.sealed(to: g), "each one has a key of its own")
        XCTAssertThrowsError(try opened(sealed, key, host: "other.example.com"), "a ticket is for one host")
    }

    func testTheTextOfATicket() throws {
        func text(_ token: String, _ key: Data? = nil) throws -> Data {
            try PushTicket(token: token, pushKey: key ?? pushKey, owner: TicketOwner(id: Data(count: 16), secret: Data(count: 32)), ends: 1_800_000_000).text()
        }
        XCTAssertEqual(try text(address).count, 512)
        XCTAssertEqual(try text(String(repeating: "f", count: 200)).count, 512, "the longest push address")
        // The service puts the address into the path of its call to Apple.
        for bad in ["", "aa", address.uppercased(), address.dropLast() + "/", address + "\n", String(repeating: "f", count: 201)] {
            XCTAssertThrowsError(try text(String(bad)), String(bad))
        }
        XCTAssertThrowsError(try text(address, Data(count: 31)))
    }

    func testTheSettingsOfTheBuild() {
        let key = Data(repeating: 1, count: 32)
        XCTAssertEqual(Self.gateway("push.example.com", 255, key)?.keyID, 255)
        for host in ["", "Push.example.com", "https://push.example.com", "push.example.com:443", "push.example.com/", "-a.com", "a..com", "a.com\n", String(repeating: "a.", count: 127) + "a"] {
            XCTAssertNil(Self.gateway(host, 1, key), host)
        }
        for id in ["256", "-1", "+1", "01", "", "a"] { XCTAssertNil(Self.gateway("a.com", id, key), id) }
        XCTAssertNil(Self.gateway("a.com", 1, Data(count: 31)))
        XCTAssertNil(PushGateway(info: ["AgentSignPushGateway": "a.com"]))
        XCTAssertNil(PushGateway(info: ["AgentSignPushGateway": "", "AgentSignPushGatewayKey": ""]))
    }

    // MARK: What the relay gets

    private func status(host: String = "push.example.com", key: Data? = nil, state: String = "ok") -> String {
        #"{"mode":"gateway","host":"\#(host)","push_key":"\#((key ?? pushKey).base64EncodedString())","state":"\#(state)","ends":0,"error":""}"#
    }

    private func sync(_ r: PushTests.PushRelay, app: AppBuild? = nil, gateway g: PushGateway?? = .none, force: Bool = false, after: TimeInterval = 0) async throws {
        let c = RelayClient(relay: r.fake.relay, signer: push.signer)
        try await c.syncPush(c.status().push, app: app, topic: push.topic, gateway: g ?? gateway, force: force, now: clock + after)
    }

    private struct Text: Decodable { var tok, pk, id, rev: String; var exp: Int }

    /// The text in the ticket of a token call.
    private func ticket(_ body: [String: Any]) throws -> Text {
        let raw = try XCTUnwrap((body["ticket"] as? String).flatMap { Data(base64Encoded: $0) })
        return try JSONDecoder().decode(Text.self, from: opened(raw, rawKey, host: "push.example.com"))
    }

    func testARelayWithThePushServiceGetsATicket() async throws {
        let r = try push.pushRelay(status()), rk = r.fake.relay.rk
        Store.apnsToken = address
        Store.setBanners(true, rk, by: .gateway)
        try await sync(r, app: push.app)
        try await sync(r, app: push.app, after: 86400)
        XCTAssertEqual(r.sent.count, 1)
        let b = r.sent[0], t = try ticket(b)
        XCTAssertEqual(Set(b.keys), ["apns_token", "apns_env", "ticket", "ticket_ends", "notify_key", "app"])
        XCTAssertEqual(b["apns_token"] as? String, "")
        XCTAssertEqual(b["apns_env"] as? String, "production")
        XCTAssertEqual(b["notify_key"] as? String, try NotifyKeys.current(rk)?.base64EncodedString())
        XCTAssertEqual(b["ticket_ends"] as? Int, 1_800_000_000 + 90 * 86400)
        XCTAssertEqual(t.exp, 1_800_000_000 + 90 * 86400)
        XCTAssertEqual(t.tok, address)
        XCTAssertEqual(t.pk, pushKey.base64EncodedString())
        let owner = try TicketOwner.current(rk)
        XCTAssertEqual(t.rev, Data(SHA256.hash(data: owner.secret)).base64EncodedString())
        // The address is in no body, and the stored record cannot count as a yes to direct banners.
        for c in r.fake.calls { XCTAssertFalse(String(decoding: c.body, as: UTF8.self).contains(address)) }
        XCTAssertEqual(Store.pushSent(rk)?.token, "")
        XCTAssertNil(Store.banners(rk))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(Store.pushSent(rk)), as: UTF8.self).contains(address))
    }

    func testWhenThePhoneMakesANewTicket() async throws {
        let r = try push.pushRelay(status()), rk = r.fake.relay.rk
        Store.apnsToken = address
        Store.setBanners(true, rk, by: .gateway)
        try await sync(r)
        try await sync(r, after: 30 * 86400 - 1)
        XCTAssertEqual(r.sent.count, 1)
        try await sync(r, after: 30 * 86400)
        XCTAssertEqual(r.sent.count, 2, "after 30 days")
        clock += 30 * 86400
        Store.apnsToken = other
        try await sync(r, after: 1)
        XCTAssertEqual(r.sent.count, 3, "another push address")
        let second = Data(repeating: 6, count: 32)
        r.push = status(key: second)
        try await sync(r, after: 2)
        XCTAssertEqual(r.sent.count, 4, "another push key")
        var next = gateway
        next.keyID = 8
        try await sync(r, gateway: next, after: 3)
        XCTAssertEqual(r.sent.count, 5, "another key of the service")
        try await sync(r, gateway: next, after: -5)
        XCTAssertEqual(r.sent.count, 6, "the clock was set back")
        let all = try r.sent.map(ticket)
        XCTAssertEqual(all.map(\.tok), [address, address, other, other, other, other])
        XCTAssertEqual(all[3].pk, second.base64EncodedString())
        XCTAssertEqual(Set(all.map { $0.id + $0.rev }).count, 1, "one relay, one ID and one secret")
        XCTAssertEqual(all[1].exp - all[0].exp, 30 * 86400)
    }

    /// The same 10 minutes as for a direct relay. The owner does not wait.
    func testADroppedTicketReturns() async throws {
        let r = try push.pushRelay(status()), rk = r.fake.relay.rk
        Store.apnsToken = address
        Store.setBanners(true, rk, by: .gateway)
        try await sync(r)
        r.push = status(state: "no_address")
        try await sync(r, after: 599)
        XCTAssertEqual(r.sent.count, 1)
        try await sync(r, after: 600)
        try await sync(r, after: 700)
        XCTAssertEqual(r.sent.count, 2)
        // `Send now`, also when the last push failed.
        r.push = status(state: "failing")
        try await sync(r, after: 701)
        XCTAssertEqual(r.sent.count, 2)
        try await sync(r, force: true, after: 702)
        XCTAssertEqual(r.sent.count, 3)
        XCTAssertNotEqual(r.sent[2]["ticket"] as? String, r.sent[1]["ticket"] as? String)
    }

    /// No ticket for another service, for a build from Xcode, or for a build with no push service.
    func testNoTicketForAnotherService() async throws {
        Store.apnsToken = address
        func sent(_ p: String, _ g: PushGateway?? = .none) async throws -> [String: Any] {
            let r = try push.pushRelay(p)
            for path in BannerPath.allCases { Store.setBanners(true, r.fake.relay.rk, by: path) }
            try await sync(r, gateway: g)
            return try XCTUnwrap(r.sent.first)
        }
        for p in [status(host: "push.example.org"), status(host: ""), status(key: Data(count: 31)), status(key: Data())] {
            let b = try await sent(p)
            XCTAssertEqual(b["apns_token"] as? String, "", p)
            XCTAssertNil(b["ticket"], p)
        }
        var b = try await sent(status(), .some(nil))
        XCTAssertEqual(b["apns_token"] as? String, "")
        XCTAssertNil(b["ticket"])
        Store.testAPNSEnv = "development"
        Store.apnsToken = address
        b = try await sent(status())
        XCTAssertEqual(b["apns_token"] as? String, "")
        XCTAssertNil(b["ticket"])
    }

    /// A yes to the push service is no yes to give the relay the push address, and the other way round.
    func testAYesCountsForOnePathOnly() async throws {
        Store.apnsToken = address
        let r = try push.pushRelay(status()), rk = r.fake.relay.rk
        Store.setBanners(true, rk, by: .gateway)
        try await sync(r)
        for p in [push.direct("no_address"), nil] {
            r.push = p
            try await sync(r, after: 3600)
            XCTAssertEqual(r.sent.last?["apns_token"] as? String, "", p ?? "no push state")
            XCTAssertNil(r.sent.last?["ticket"])
        }
        let d = try push.pushRelay(push.direct())
        Store.setBanners(true, d.fake.relay.rk)
        try await sync(d)
        XCTAssertEqual(d.sent.last?["apns_token"] as? String, address)
        d.push = status()
        try await sync(d)
        XCTAssertEqual(d.sent.last?["apns_token"] as? String, "")
        XCTAssertNil(d.sent.last?["ticket"])
    }

    func testARelayPastTheKeyLimitGetsNoTicket() async throws {
        for i in 0..<NotifyKeys.limit { _ = try NotifyKeys.current("r\(i)") }
        let r = try push.pushRelay(status())
        Store.apnsToken = address
        Store.setBanners(true, r.fake.relay.rk, by: .gateway)
        do { try await sync(r); XCTFail("a ticket with no notification key") } catch {}
        XCTAssertTrue(r.sent.isEmpty)
        // The page says why, and the owner can turn them off.
        let e = engine(), rk = r.fake.relay.rk
        await e.syncPush()
        XCTAssertEqual(e.banners(rk), .tooMany)
        // Another relay went away.
        push.items["r0"] = nil
        await e.syncPush()
        XCTAssertNotNil(r.sent.last?["ticket"])
        XCTAssertEqual(e.banners(rk), .on)
    }

    /// The relay still says `ok` from before the end, or gives no answer.
    func testAnEndedTicketIsNotOn() async throws {
        let r = try push.pushRelay(status()), rk = r.fake.relay.rk
        Store.apnsToken = address
        Store.setBanners(true, rk, by: .gateway)
        try await sync(r)
        clock += 90 * 86400 - 1
        XCTAssertEqual(engine().banners(rk), .on)
        clock += 1
        XCTAssertEqual(engine().banners(rk), .noAddress)
    }

    func testTheSecretGoesWithTheRelay() async throws {
        let a = push.relay("a"), b = push.relay("b")
        Store.relays = [a, b]
        let first = try TicketOwner.current(a.rk), second = try TicketOwner.current(b.rk)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual([first.id.count, first.secret.count], [16, 32])
        XCTAssertEqual(push.items["ticket " + a.rk]?[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        // A new pairing with the same relay keeps it, so that one secret can end every ticket.
        RelayClient.forgetPush(a.rk)
        XCTAssertEqual(try TicketOwner.current(a.rk), first)
        Store.forget(a)
        RelayClient.forgetPush(a.rk)
        XCTAssertNil(push.items["ticket " + a.rk])
        XCTAssertEqual(try TicketOwner.current(b.rk), second)
        push.broken = errSecInteractionNotAllowed
        XCTAssertThrowsError(try TicketOwner.current(b.rk))
    }

    // MARK: The question

    /// The app makes its engine with `ofApp`, so a build with the settings asks about the service.
    func testTheAppUsesThePushServiceOfItsBuild() {
        func engine(_ info: [String: Any]) -> PhoneEngine { PhoneEngine(.ofApp(info: info, app: { nil }, topic: push.topic, deviceName: "phone")) }
        let e = engine(["AgentSignPushGateway": gateway.host, "AgentSignPushGatewayKey": "7:\(gateway.key.base64EncodedString())"])
        XCTAssertEqual(e.services.gateway, gateway)
        XCTAssertTrue(e.hasGateway)
        XCTAssertFalse(engine([:]).hasGateway)
    }

    private func engine(_ g: PushGateway?? = .none) -> PhoneEngine {
        let signer = push.signer, now = clock, core = CoreTests()
        var s = PhoneEngine.Services(client: { RelayClient(relay: $0, signer: signer) }, keyLines: { [:] }, checkContext: { core.context() }, app: { nil }, topic: push.topic,
                                 gateway: g ?? gateway, deviceName: "phone", now: { now })
        s.pause = { try? await Task.sleep(for: .milliseconds(1)) }
        return PhoneEngine(s)
    }

    /// Waits up to 10 seconds.
    private func until(_ what: String, _ isTrue: () -> Bool) async {
        let end = Date() + 10
        while !isTrue() {
            if Date() > end { return XCTFail(what) }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    /// The app comes to the front. The question opens by itself, once, and only when nothing else is on the screen.
    func testTheQuestionComesOnceAfterTheStart() async throws {
        let r = try push.pushRelay(status()), rk = r.fake.relay.rk, e = engine()
        var isFree = false, looks = 0, asked: [String] = []
        let front = Task {
            await e.stayInFront(look: { looks += 1 }, isFree: { isFree }, ask: { asked.append($0.rk); XCTAssertEqual($1, .gateway); isFree = false })
        }
        defer { front.cancel() }
        await until("the relay did not answer") { e.offer(rk) == .gateway }
        var last = looks
        await until("no look") { looks > last + 3 }
        XCTAssertEqual(asked, [], "something else is on the screen")
        isFree = true
        await until("no question") { !asked.isEmpty }
        XCTAssertEqual(asked, [rk])
        // The owner swipes the sheet away.
        await e.closedQuestion(.gateway, rk: rk)
        isFree = true
        last = looks
        await until("no look") { looks > last + 3 }
        XCTAssertEqual(asked, [rk], "a closed question does not come again")
    }

    /// Only the question that comes by itself takes a closed sheet as `Not now`.
    func testAClosedQuestion() async throws {
        Store.apnsToken = address
        let r = try push.pushRelay(status()), rk = r.fake.relay.rk, e = engine()
        await e.syncPush()
        for o in [BannerOffer.direct, .olderRelay, .notPossible] { await e.closedQuestion(o, rk: rk) }
        XCTAssertNil(Store.banners(rk))
        XCTAssertNil(Store.banners(rk, by: .gateway))
        XCTAssertEqual(e.relayToAsk?.rk, rk)
        await e.closedQuestion(.gateway, rk: rk)
        XCTAssertEqual(Store.banners(rk, by: .gateway), false)
        XCTAssertEqual(e.banners(rk), .off)
        XCTAssertNil(e.relayToAsk)
        XCTAssertNil(r.sent.last?["ticket"])
    }

    /// A yes to the service counts only after the step that iOS wants. Banners from the relay's own Apple key never wait for it.
    func testASignificantChangeHoldsBackOnlyTheService() async throws {
        Store.apnsToken = address
        let r = try push.pushRelay(status()), rk = r.fake.relay.rk, e = engine()
        var needs: Set<SignificantChange.Need>?, parent: AsyncStream<SignificantChange.Answer>.Continuation?
        let info: [String: Any] = ["AgentSignAsksAge": "YES", "AgentSignPushGateway": gateway.host, "AgentSignPushGatewayKey": "7:\(gateway.key.base64EncodedString())"]
        let c = try XCTUnwrap(SignificantChange(info: info, asks: .init(needs: {
            guard let needs else { throw CancellationError() }
            return needs
        }, isAdult: { true }, showNotice: {}, askParent: {}, answers: { AsyncStream { parent = $0 } }, isShowing: { false }, wait: {})))
        e.change = c
        await e.syncPush()
        XCTAssertNil(e.relayToAsk, "iOS did not answer yet")
        await e.setBanners(true, rk: rk, asked: .gateway)
        await e.setBanners(true, rk: rk)
        XCTAssertNil(Store.banners(rk, by: .gateway))
        await e.setBanners(true, rk: rk, asked: .direct)
        XCTAssertEqual(Store.banners(rk), true)

        needs = [.parent]
        await until("no parent") {
            c.prepare { _ in }
            c.look(hold: { _ in true }, release: {})
            return e.gate == .parent
        }
        XCTAssertEqual(e.relayToAsk?.rk, rk, "the page says who must agree")
        await e.setBanners(true, rk: rk, asked: .gateway)
        XCTAssertNil(Store.banners(rk, by: .gateway))
        XCTAssertNil(r.sent.last?["ticket"])
        await e.closedQuestion(.gateway, rk: rk)
        XCTAssertNil(e.relayToAsk)

        parent?.yield(.init(question: PhoneText.changeDescription, isYes: true))
        await until("the parent agreed") { e.gate == .open }
        XCTAssertEqual(e.relayToAsk?.rk, rk)
        await e.setBanners(true, rk: rk, asked: .gateway)
        XCTAssertEqual(Store.banners(rk, by: .gateway), true)
        XCTAssertNotNil(r.sent.last?["ticket"])
    }

    /// A test build can have a yes from before iOS says what the change needs.
    func testTicketsWaitForTheGate() async throws {
        Store.apnsToken = address
        let r = try push.pushRelay(status()), rk = r.fake.relay.rk
        Store.setBanners(true, rk, by: .gateway)
        await engine().syncPush()
        XCTAssertEqual(r.sent.count, 1)
        XCTAssertNotNil(r.sent.last?["ticket"])

        // The next start is so late that the ticket is due.
        clock += 60 * 86400
        let e = engine()
        var needs: Set<SignificantChange.Need>?
        let info: [String: Any] = ["AgentSignAsksAge": "YES", "AgentSignPushGateway": gateway.host, "AgentSignPushGatewayKey": "7:\(gateway.key.base64EncodedString())"]
        let c = try XCTUnwrap(SignificantChange(info: info, asks: .init(needs: {
            guard let needs else { throw CancellationError() }
            return needs
        }, isAdult: { true }, showNotice: {}, askParent: {}, answers: { AsyncStream { _ in } }, isShowing: { false }, wait: {})))
        e.change = c
        await e.syncPush()
        await e.sendAddress(rk: rk)
        XCTAssertEqual(r.sent.count, 1, "nothing goes out, and the relay keeps its ticket")
        XCTAssertEqual(Store.banners(rk, by: .gateway), true)

        needs = [.parent]
        await until("the relay kept the ticket") {
            c.prepare { _ in }
            c.look(hold: { _ in true }, release: {})
            return r.sent.count > 1
        }
        XCTAssertEqual(e.gate, .parent)
        XCTAssertNil(r.sent.last?["ticket"])
        XCTAssertNil(Store.banners(rk, by: .gateway))
        // A yes that comes back by another way does not help.
        Store.setBanners(true, rk, by: .gateway)
        await e.syncPush()
        XCTAssertNil(r.sent.last?["ticket"])
    }

    /// Version 1.0 kept the push address that it sent, and no answer to a question.
    private func storeAddressOf10(_ rk: String) {
        Store.testDefaults?.set(Data(#"{"token":"\#(address)","env":"production","at":0}"#.utf8), forKey: "pushSent.\(rk)")
    }

    /// The relay had the address before the question. It tries the push service, and then goes back.
    func testAStoredAddressStaysAYes() async throws {
        Store.apnsToken = address
        let r = try push.pushRelay(status()), rk = r.fake.relay.rk
        storeAddressOf10(rk)
        try await sync(r)
        XCTAssertEqual(r.sent.last?["apns_token"] as? String, "")
        XCTAssertNil(r.sent.last?["ticket"], "this yes is not one to the push service")
        XCTAssertEqual(Store.banners(rk), true)
        r.push = push.direct("no_address")
        try await sync(r, after: 3600)
        XCTAssertEqual(r.sent.last?["apns_token"] as? String, address)
        // A no from after that counts, and a new pairing asks again.
        await engine().setBanners(false, rk: rk)
        XCTAssertEqual(Store.banners(rk), false)
        RelayClient.forgetPush(rk)
        XCTAssertNil(Store.banners(rk))
    }

    /// The record of a push address comes from another thread. It must not undo a no that comes at the same time.
    func testANoIsNotLost() {
        let rk = "a", no = PushSent(token: "", env: "production", at: clock)
        for n in 0..<500 {
            for r in [rk, "b"] { Store.setBanners(nil, r) }
            storeAddressOf10(rk)
            storeAddressOf10("b")
            // Both threads start at the same moment.
            let start = DispatchTime.now() + .microseconds(200)
            DispatchQueue.concurrentPerform(iterations: 2) { i in
                while DispatchTime.now() < start {}
                if i == 0 { Store.setBanners(false, rk) } else { for r in [rk, "b"] { Store.setPushSent(no, r) } }
            }
            guard Store.banners(rk) == false else { return XCTFail("round \(n) lost the no") }
        }
    }

    /// An update of the app brings a new key of the service, and the relay does not take the new ticket.
    func testATicketForAnOldKeyIsNotOn() async throws {
        let r = try push.pushRelay(status()), rk = r.fake.relay.rk
        Store.apnsToken = address
        Store.setBanners(true, rk, by: .gateway)
        var e = engine()
        await e.syncPush()
        XCTAssertEqual(e.banners(rk), .on)
        let answers = r.fake.handler
        r.fake.handler = { $0.path == "/v1/token" ? .json(500, #"{"error":"x"}"#) : answers?($0) }
        e = engine(Self.gateway("push.example.com", 8, Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation))
        await e.syncPush()
        XCTAssertEqual(e.banners(rk), .noAddress)
        r.fake.handler = answers
        await e.syncPush()
        XCTAssertEqual(e.banners(rk), .on)
    }

    // MARK: The end of a ticket

    /// The owner who answers only on the notification card must open the app once.
    func testTheBannerSaysWhenTheTicketEndsSoon() async throws {
        let r = try push.pushRelay(status()), relay = r.fake.relay, day: TimeInterval = 86400
        Store.apnsToken = address
        func body(after: TimeInterval, _ b: CardText.Banner = .timeout(relay: "vm")) -> String {
            let c = UNMutableNotificationContent()
            Banners.write(b, from: relay, now: clock + after, into: c)
            return c.body
        }
        let plain = "Press and hold to get the details."
        XCTAssertEqual(body(after: 80 * day), plain, "no ticket")
        Store.setBanners(true, relay.rk, by: .gateway)
        try await sync(r)
        XCTAssertFalse(PushWire.ticketEndsSoon(relay.rk, now: clock + 76 * day))
        XCTAssertTrue(PushWire.ticketEndsSoon(relay.rk, now: clock + 76 * day + 1))
        XCTAssertEqual(body(after: 76 * day), plain)
        XCTAssertEqual(body(after: 77 * day), plain + " Open Agent Sign once to keep banners on.")
        // The owner turned them off, and the relay did not hear of it.
        Store.setBanners(false, relay.rk, by: .gateway)
        XCTAssertEqual(body(after: 77 * day), plain)
        Store.setBanners(true, relay.rk, by: .gateway)
        // The app is open once.
        try await sync(r, after: 77 * day)
        XCTAssertEqual(body(after: 77 * day), plain)
    }

    private func home(_ e: PhoneEngine) -> RelayState? {
        e.snapshot(keys: PhoneKeys(), notices: nil, app: AppLife(version: "1.0.0")).relays.first
    }

    /// Version 1.0 said "cannot send banners", and "Close" was stored as a no. Then the relay gets the push service.
    func testAPairedRelayStartsToOfferTheService() async throws {
        Store.apnsToken = address
        let r = try push.pushRelay(#"{"mode":"off","state":"off"}"#), rk = r.fake.relay.rk
        var e = engine()
        await e.syncPush()
        XCTAssertEqual(e.offer(rk), .notPossible)
        await e.setBanners(false, rk: rk, asked: .notPossible)
        XCTAssertNil(e.relayToAsk)
        r.push = status(state: "no_address")
        e = engine()
        XCTAssertNil(e.relayToAsk, "the relay did not say yet")
        await e.syncPush()
        XCTAssertEqual(e.relayToAsk?.rk, rk)
        XCTAssertEqual(e.banners(rk), .notAsked)
        XCTAssertNil(r.sent.last?["ticket"], "no yes, no ticket")
        // A build with no push service never asks.
        let plain = engine(.some(nil))
        await plain.syncPush()
        XCTAssertNil(plain.relayToAsk)
        XCTAssertEqual(plain.banners(rk), .notPossible)
        // The answer ends the question, also for the next start.
        await e.setBanners(false, rk: rk, asked: .gateway)
        XCTAssertNil(e.relayToAsk)
        XCTAssertEqual(e.banners(rk), .off)
        e = engine()
        await e.syncPush()
        XCTAssertNil(e.relayToAsk)
        // The owner can still turn them on, and off again.
        await e.setBanners(true, rk: rk, asked: .gateway)
        XCTAssertNotNil(r.sent.last?["ticket"])
        XCTAssertEqual(e.banners(rk), .on)
        XCTAssertEqual(home(e)?.bannersByService, true)
        XCTAssertEqual(engine().banners(rk), .on, "a new start knows it before the relay answers")
        await e.setBanners(false, rk: rk)
        XCTAssertNil(r.sent.last?["ticket"])
        XCTAssertEqual(r.sent.last?["apns_token"] as? String, "")
        XCTAssertEqual(e.banners(rk), .off)
        XCTAssertNil(e.relayToAsk)
    }

    /// A request has little time, so the question comes after it.
    func testTheQuestionWaitsForARequest() async throws {
        let r = try push.pushRelay(status()), rk = r.fake.relay.rk, e = engine(), plain = r.fake.handler
        let core = CoreTests()
        var q = core.request(key: "login", data: Data([1]), publicKey: core.loginBlob, expires: Int(Date().timeIntervalSince1970) + 60)
        q.id = push.rid
        var list = [q]
        r.fake.handler = { c in
            guard c.path == "/v1/requests" else { return plain?(c) }
            return .json(200, #"{"requests":\#(String(decoding: try! JSONEncoder().encode(list), as: UTF8.self))}"#)
        }
        await e.syncPush()
        await e.refresh()
        XCTAssertEqual(e.waiting.open.count, 1)
        XCTAssertNil(e.relayToAsk)
        list = []
        await e.refresh()
        XCTAssertEqual(e.relayToAsk?.rk, rk)
    }

    /// The relay offers the service, gets a yes, and then says that it needs the push address.
    func testARelayThatChangesItsClaim() async throws {
        Store.apnsToken = address
        let r = try push.pushRelay(status()), rk = r.fake.relay.rk, e = engine()
        await e.syncPush()
        await e.setBanners(true, rk: rk, asked: .gateway)
        r.push = push.direct("no_address")
        await e.syncPush()
        XCTAssertEqual(e.banners(rk), .notAsked)
        XCTAssertNil(e.relayToAsk, "this question does not come by itself")
        // The question that was open is about the service, so its yes is not one to the new claim.
        await e.setBanners(true, rk: rk, asked: .gateway)
        for c in r.fake.calls { XCTAssertFalse(String(decoding: c.body, as: UTF8.self).contains(address)) }
        // `Not now` to the new claim turns the service off too.
        await e.setBanners(false, rk: rk, asked: .direct)
        XCTAssertEqual(Store.banners(rk, by: .gateway), false)
    }

    /// The relays of the publisher from version 1.0 keep their banners, with no question.
    func testADirectRelayStaysOn() async throws {
        Store.apnsToken = address
        let r = try push.pushRelay(push.direct()), rk = r.fake.relay.rk, e = engine()
        storeAddressOf10(rk)
        XCTAssertEqual(Store.banners(rk), true)
        // The relay lost the address, so the app sends it again.
        r.push = push.direct("no_address")
        await e.syncPush()
        XCTAssertEqual(r.sent.last?["apns_token"] as? String, address)
        r.push = push.direct()
        await e.syncPush()
        XCTAssertEqual(e.banners(rk), .on)
        XCTAssertNil(e.relayToAsk)
        XCTAssertEqual(home(e)?.bannersByService, false)
    }

    func testWhichQuestionNeedsASwitch() {
        for o in [BannerOffer.direct, .olderRelay] {
            XCTAssertTrue(o.needsSwitch(hasGateway: true))
            XCTAssertFalse(o.needsSwitch(hasGateway: false), "version 1.0 has none")
        }
        for o in [BannerOffer.gateway, .notPossible] { XCTAssertFalse(o.needsSwitch(hasGateway: true)) }
        // `Turn on banners` is locked until the switch is on.
        for o in [BannerOffer.direct, .olderRelay] {
            XCTAssertFalse(o.mayTurnOn(hasGateway: true, isOwnRelay: false))
            XCTAssertTrue(o.mayTurnOn(hasGateway: true, isOwnRelay: true))
            XCTAssertTrue(o.mayTurnOn(hasGateway: false, isOwnRelay: false))
        }
        XCTAssertTrue(BannerOffer.gateway.mayTurnOn(hasGateway: true, isOwnRelay: false))
        XCTAssertFalse(BannerOffer.notPossible.mayTurnOn(hasGateway: true, isOwnRelay: true))
    }

    func testTheWordsAboutTheService() throws {
        let words = try XCTUnwrap(PhoneText.bannerOffer(.gateway, relay: "vm").sentence)
        for fact in ["push address", "network address of vm", "when a request comes", "cannot see what the request is"] { XCTAssertTrue(words.contains(fact), fact) }
        // The service does not hear of a no, so no text may say that it does.
        let off = try XCTUnwrap(RelayPageModel.bannersOffQuestion("vm", byService: true).sentence)
        XCTAssertTrue(off.contains("vm forgets its permission") && off.contains("91 days"), off)
        XCTAssertFalse(off.contains("push service"))
        // The notification key stays, so a banner can have every word.
        XCTAssertFalse(off.contains("A request is waiting"))
        let warning = try XCTUnwrap(PhoneText.directWarning(relay: "vm").sentence)
        XCTAssertTrue(warning.contains("Another relay could use it to send false banners."), warning)
        XCTAssertEqual(RelayPageModel.bannersOffQuestion("vm").sentence, "Requests still show while this app is open.")
        func page(_ b: BannerState) -> RelayPageModel {
            let h = HomeSnapshotTests.ready { $0.relays = [HomeSnapshotTests.relay("vm") { ($0.banners, $0.bannersByService) = (b, true) }] }
            return RelayPageModel(h.relays[0], in: h)
        }
        XCTAssertEqual(page(.on).banners.text, "On, through the push service")
        XCTAssertEqual(page(.noAddress).banners.title, "vm cannot reach this iPhone yet")
        XCTAssertEqual(page(.noAddress).bannerAction, .sendAddress)
        XCTAssertEqual(RelayPageModel.failingHelp("vm", byService: true).last?.title, "Send vm a new permission")
    }
}
