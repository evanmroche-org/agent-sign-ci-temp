#if DEBUG && targetEnvironment(simulator)
@testable import AgentSignCore
import Foundation

/// The request on the sheet of `card.sheet`, for the pictures of the App Store:
///   -gallery card.sheet -gallery-request <name>
/// The checks and the card are the real ones, so a name shows what the app says about that request. It signs and
/// sends nothing. The clock stands still.
@MainActor
final class StoreRequest: RequestRelay, RequestStore, SigningAttempt {
    enum Name: String { case login, commit, unknownHost, access, changedText }

    /// Nil: no such argument.
    static let asked = Gallery.argument("-gallery-request").flatMap(Name.init).map(StoreRequest.init)

    var controller: RequestController {
        RequestController(relay: SampleRequest.relay, requestID: request.id, cached: request, services: RequestServices(
            relay: self, newAttempt: { self }, store: self, now: { self.clock }, sleep: { try await self.sleep($0) }), words: .iPhone)
    }

    /// The same request on the home screen under the sheet, with the time that the sheet shows.
    var row: WaitingRequest {
        var r = request
        (r.created, r.expires) = (r.created - 1, r.expires - 1)
        return WaitingRequest(relay: SampleRequest.relay, request: r, review: Checks.review(request, relay: SampleRequest.relay, context: checkContext()))
    }

    private let request: SignRequest
    private let pins: [String: String]
    private var clock = Sample.now
    private let end = Sample.now + 1.2

    private init(_ name: Name) {
        let commit = SampleRequest.gitRequest(SampleRequest.commitText(GitCardSamples.message))
        pins = name == .login ? [SampleRequest.fingerprint(5): "web-01"] : [:]
        switch name {
        case .login: request = SampleRequest.loginRequest()
        case .commit: request = commit
        case .unknownHost: request = SampleRequest.loginRequest(user: "root", command: "ssh root@db-02")
        case .access:
            var r = SampleRequest.request("ssh-ca", SampleRequest.hostKey(6))
            r.caller = .init(user: "ops", cmdline: "agent-sign-unlock", cwd: "/home/ops", chain: ["agent-sign-unlo", "bash", "claude", "zsh"])
            request = r
        case .changedText:
            var r = commit
            r.payload = Data("tree other".utf8).base64EncodedString()
            request = r
        }
    }

    /// The buttons work one second after the card is there. Then the time stops.
    private func sleep(_ s: TimeInterval) async throws {
        try await Task.sleep(for: .seconds(s / 20))
        clock = min(clock + s, end)
    }

    var clockAhead: TimeInterval? { nil }
    func fetch(_ id: String) async throws -> SignRequest { request }
    func answer(_ id: String, approve: Bool, signature: Data?) async throws -> SignRequest { request }
    func checkContext() -> CheckContext {
        SampleRequest.context(request, pins: pins, info: pins.mapValues { _ in PinInfo(trusted: Sample.now - 3 * 86400, relay: SampleRequest.relay.name, namedHostKey: true) })
    }
    func requestNumber(rk: String, id: String, now: Date) -> Int { 1 }
    func deniedMinutesAgo(_ review: Review, now: Date) -> Int? { nil }
    func denied(_ review: Review, at now: Date) {}
    func signatureLeft(_ r: SignRequest, _ sent: SentSignature, relay: Relay, accessUntil: Date?) {}
    func signatureSent(_ r: SignRequest, relay: Relay) -> SentSignature? { nil }
    func approved(_ r: SignRequest, _ review: Review, relay: Relay, accessUntil: Date?) {}
    func log(_ entry: HistoryEntry) {}
    let waiting = RequestPhase.Waiting.biometry
    func sign(_ r: SignRequest, review: Review, relay: Relay, duration: Int?) async throws -> Data { throw KeyError("This is a sample.") }
    nonisolated func invalidate() {}
}
#endif
