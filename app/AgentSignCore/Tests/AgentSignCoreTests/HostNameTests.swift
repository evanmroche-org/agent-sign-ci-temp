import XCTest
@testable import AgentSignCore

final class HostNameTests: XCTestCase {
    func testNamesThatLookAlike() {
        for (a, b) in [("web-01", "web-0l"), ("prod", "pr0d"), ("PROD.", "pr0d"), ("corn", "com"), ("vvork", "work"), ("host-i", "host-1"),
                       ("server", "servers"), ("server", "sever"), ("server", "servar"), ("server", "sevrer"), ("db-01", "db-1"),
                       ("prod", "pr0dd"), ("db-01", "db-10"), ("prod", "prad"),
                       ("node12", "node21"), ("node1", "nodel"), ("node1", "node1l"), ("node", "node1"),
                       ("db-01", "db-012"), ("db-0", "db-00"), ("node01", "node010"),
                       ("node0", "nodeo"), ("node10", "node1o")] {
            XCTAssertTrue(HostName.looksLike(a, b), "\(a) \(b)")
            XCTAssertTrue(HostName.looksLike(b, a), "\(b) \(a)")
        }
        for (a, b) in [("db-01", "db-02"), ("db-10", "db-11"), ("web", "wed"), ("server", "Server"), ("server", "server."), ("prod", "staging"),
                       ("prod", "prodxy"), ("", "a"), ("web-01", "web-22"),
                       ("node1", "node12"), ("node1", "node10"), ("node1.example.com", "node12.example.com"),
                       ("node1.example.com", "node10.example.com"), ("node99", "node100"), ("NODE1.", "node12"),
                       ("node0", "node10"), ("db-0", "db-10")] {
            XCTAssertFalse(HostName.looksLike(a, b), "\(a) \(b)")
            XCTAssertFalse(HostName.looksLike(b, a), "\(b) \(a)")
        }
    }

    func testValidNames() {
        for ok in ["a", "web-01.example.com", "a_b", String(repeating: "a", count: 253)] { XCTAssertTrue(HostName.isValid(ok), ok) }
        for bad in ["", "a b", "a@b", "s\u{435}rver", "a\u{301}", "1\u{FE0F}\u{20E3}", "a:22", String(repeating: "a", count: 254)] {
            XCTAssertFalse(HostName.isValid(bad), bad.debugDescription)
        }
    }

    func testPlainUserNames() {
        for ok in ["root", "a.b-c_d", "HOST$", String(repeating: "a", count: 32)] { XCTAssertTrue(HostName.isPlainUser(ok), ok) }
        for bad in ["", "$", "a$b", "a b", "root@web-01", "DOMAIN\\ada", "r\u{F6}t", "a\u{301}", String(repeating: "a", count: 33)] {
            XCTAssertFalse(HostName.isPlainUser(bad), bad.debugDescription)
        }
    }

    func testChoice() {
        let pins = ["a": "web-01", "b": "web-01", "c": "db"]
        XCTAssertEqual(HostName.choice(" ", pins: pins), .empty)
        XCTAssertEqual(HostName.choice("WEB-01", pins: pins), .second("web-01"))
        XCTAssertEqual(HostName.choice("web-0l", pins: pins), .near("web-01"))
        XCTAssertEqual(HostName.choice("web-02", pins: pins), .ok)
        XCTAssertEqual(HostName.choice("node12", pins: ["a": "node1"]), .ok)
        XCTAssertEqual(HostName.choice("node1.example.com", pins: ["a": "node10.example.com"]), .ok)
        XCTAssertFalse(HostName.choice("a/b", pins: pins).mayTrust)
        XCTAssertTrue(HostName.choice("web-0l", pins: pins).mayTrust)
    }
}
