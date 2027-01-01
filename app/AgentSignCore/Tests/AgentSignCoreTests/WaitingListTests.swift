import Foundation
import XCTest
@testable import AgentSignCore

/// The open requests of the relays, in the list of the home screen.
final class WaitingListTests: XCTestCase {
    private let core = CoreTests()

    private func request(_ n: Int) -> SignRequest {
        var r = core.request(key: "login", data: Data([1]), publicKey: core.loginBlob, expires: 5_000)
        (r.id, r.created) = ("r\(n)", n)
        return r
    }

    /// The checks run on the main thread, so one relay must not hold it up.
    func testALongListGetsChecksForItsOldestRequestsOnly() {
        var list = WaitingList(), checked = 0
        func look(_ rs: [SignRequest]) -> [WaitingRequest] {
            checked = 0
            return list.took(rs, of: core.relay, context: { core.context() }) { r, relay, context in
                checked += 1
                return Checks.content(r, relay: relay, context: context)
            }
        }
        XCTAssertEqual(look((100..<1_100).reversed().map(request)), [])
        XCTAssertEqual(checked, 64)
        XCTAssertEqual(list.items.map(\.request.created), Array(100..<164))
        // Older ones take the places. The relay still lists the others, so they did not end.
        XCTAssertEqual(look((90..<1_100).map(request)), [])
        XCTAssertEqual(checked, 10)
        XCTAssertEqual(list.items.map(\.request.created), Array(90..<154))
        XCTAssertEqual(look((91..<1_100).map(request)).map(\.request.created), [90], "this one ended")
    }
}
