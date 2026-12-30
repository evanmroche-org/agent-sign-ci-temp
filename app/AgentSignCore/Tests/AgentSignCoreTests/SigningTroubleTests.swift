import Foundation
import LocalAuthentication
import Security
import XCTest
@testable import AgentSignCore

/// The parts under the controller: why a key did not sign, and the relay's clock.
final class SigningTroubleTests: XCTestCase {
    func testTheCauseOfAFailedSignature() {
        func why(_ domain: String, _ code: Int, _ biometry: LAError.Code? = nil) -> SignTrouble? {
            Keys.signTrouble(NSError(domain: domain, code: code), biometry: biometry)
        }
        XCTAssertEqual(why(LAErrorDomain, LAError.biometryLockout.rawValue), .lockout)
        XCTAssertEqual(why(LAErrorDomain, LAError.passcodeNotSet.rawValue), .notSetUp)
        XCTAssertEqual(why("CryptoTokenKit", -3), .keyDead)
        XCTAssertEqual(why(NSOSStatusErrorDomain, Int(errSecAuthFailed)), .keyDead)
        // "This key no longer works" only when Face ID itself works.
        XCTAssertEqual(why("CryptoTokenKit", -3, .biometryLockout), .lockout)
        XCTAssertEqual(why("CryptoTokenKit", -3, .biometryNotEnrolled), .notSetUp)
        // iOS gives this when the owner did not allow Face ID for the app.
        XCTAssertEqual(why(LAErrorDomain, LAError.biometryNotAvailable.rawValue), .notAllowed)
        XCTAssertEqual(why("CryptoTokenKit", -3, .biometryNotAvailable), .notAllowed)
        XCTAssertFalse(Biometry.isAllowed(.biometryNotAvailable))
        XCTAssertTrue(Biometry.isAllowed(.biometryNotEnrolled) && Biometry.isAllowed(nil))
        XCTAssertNil(why("CryptoTokenKit", -3, .systemCancel))
        // The key can give this error after the prompt took the face. Only the prompt knows about the face.
        XCTAssertNil(why(LAErrorDomain, LAError.authenticationFailed.rawValue))
        XCTAssertEqual(Keys.promptTrouble(LAError(.authenticationFailed), nil), .notRecognized)
        XCTAssertEqual(Keys.promptTrouble(LAError(.authenticationFailed), .lockout), .lockout)
        XCTAssertNil(Keys.promptTrouble(LAError(.invalidContext), nil))
        XCTAssertNil(why(NSOSStatusErrorDomain, Int(errSecParam)))
    }

    /// The Mac asks for the finger before it signs, with the same words as the iPhone.
    func testAWrongFingerOnTheMac() {
        let evaluate = Keys.evaluate
        defer { Keys.evaluate = evaluate }
        Keys.evaluate = { _, _ in throw LAError(.authenticationFailed) }
        XCTAssertThrowsError(try DeskStore.askTouchID(LAContext(), reason: "x")) {
            // A Mac with no Touch ID says more than that.
            if Keys.biometryProblem() == nil { XCTAssertEqual(($0 as? KeyError)?.trouble, .notRecognized) } else { XCTAssertNotNil(($0 as? KeyError)?.trouble) }
        }
    }

    /// The prompt belongs to the context, so the context must reach the key.
    func testTheKeyGetsTheContext() throws {
        let copy = Keys.copyMatching
        defer { Keys.copyMatching = copy }
        let key = try XCTUnwrap(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256] as CFDictionary, nil))
        var contexts: [LAContext?] = []
        Keys.copyMatching = { q, out in
            contexts.append((q as! [String: Any])[kSecUseAuthenticationContext as String] as? LAContext)
            out?.pointee = key
            return errSecSuccess
        }
        let context = LAContext(), data = Data("x".utf8)
        let der = try Keys.signDER(.login, data, reason: "sign a commit", context: context)
        XCTAssertEqual(context.localizedReason, "sign a commit")
        XCTAssertTrue(contexts.last! === context)
        XCTAssertTrue(SecKeyVerifySignature(SecKeyCopyPublicKey(key)!, .ecdsaSignatureMessageX962SHA256, data as CFData, der as CFData, nil))
        _ = try Keys.sshSign(.login, data, context: context)
        XCTAssertTrue(contexts.last! === context)

        Keys.copyMatching = { _, _ in errSecItemNotFound }
        XCTAssertThrowsError(try Keys.signDER(.login, data)) { XCTAssertEqual(($0 as? KeyError)?.trouble, .keyMissing("login")) }
        // A keychain that cannot be read does not make the key look missing.
        Keys.copyMatching = { _, _ in errSecInteractionNotAllowed }
        XCTAssertThrowsError(try Keys.signDER(.login, data)) { XCTAssertNil(($0 as? KeyError)?.trouble) }
    }

    /// Face ID comes before the signature, with the same context, so that `invalidate` can close it. Without a yes,
    /// nothing uses the key.
    func testTheIPhoneAsksForTheFaceBeforeItSigns() async throws {
        let copy = Keys.copyMatching, evaluate = Keys.evaluate
        defer { (Keys.copyMatching, Keys.evaluate) = (copy, evaluate) }
        let key = try XCTUnwrap(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256] as CFDictionary, nil))
        nonisolated(unsafe) var steps: [String] = [], contexts: [LAContext] = [], failure: Error?
        Keys.copyMatching = { q, out in
            if let c = (q as! [String: Any])[kSecUseAuthenticationContext as String] as? LAContext { steps.append("key"); contexts.append(c) }
            out?.pointee = key
            return errSecSuccess
        }
        Keys.evaluate = { c, reason in
            steps.append("face, \(reason)"); contexts.append(c)
            if let failure { throw failure }
        }
        let core = CoreTests(), r = core.request(key: "git", data: Data("x".utf8), publicKey: Data())
        let review = Checks.content(r, relay: core.relay, context: CheckContext(keyBlobs: [:], hostPins: [:]))
        let sign = { try await KeychainAttempt().sign(r, review: review, relay: core.relay, duration: nil) }
        _ = try await sign()
        XCTAssertEqual(steps.count, 2, "\(steps)")
        XCTAssertTrue(steps[0].hasPrefix("face, "))
        XCTAssertEqual(steps.last, "key")
        XCTAssertTrue(contexts[0] === contexts[1])

        for (error, isCancel) in [(LAError(.userCancel), true), (LAError(.appCancel), true), (LAError(.authenticationFailed), false)] {
            (steps, failure) = ([], error)
            do {
                _ = try await sign()
                XCTFail("signed after \(error)")
            } catch let e as KeyError {
                XCTAssertEqual(e.canceled, isCancel)
                // A Mac with no Touch ID says more than that.
                if isCancel || Keys.biometryProblem() == nil { XCTAssertEqual(e.trouble, isCancel ? nil : .notRecognized) }
            }
            XCTAssertFalse(steps.contains("key"), "\(steps)")
        }
        // A missing key says so, and asks for no face.
        (steps, failure) = ([], nil)
        Keys.copyMatching = { _, _ in errSecItemNotFound }
        do {
            _ = try await sign()
            XCTFail("signed with no key")
        } catch let e as KeyError { XCTAssertEqual(e.trouble, .keyMissing("git")) }
        XCTAssertEqual(steps, [])
    }

    func testTheRelaysClockAndTheReasonOfNoAnswer() async throws {
        let device = FallbackTests.SoftSigner()
        let fake = try FakeRelay(device: device.key.publicKey)
        defer { fake.stop(); RelayClient.resetRoutes() }
        RelayClient.resetRoutes()
        let body = #"{"requests":[]}"#
        func reply(_ signature: String?, _ date: String) { fake.handler = { _ in .raw(200, body, signature: signature, headers: ["Date": date]) } }
        let client = RelayClient(relay: fake.relay, signer: device)
        reply(nil, "Thu, 01 Jan 1970 00:00:00 GMT")
        _ = try? await client.pending()
        XCTAssertNil(RelayClient.clockAhead(fake.relay.rk), "the relay did not sign this answer")
        reply(fake.signature("/v1/requests", body), "Thu, 01 Jan 1970 00:00:00 GMT")
        _ = try await client.pending()
        XCTAssertEqual(try XCTUnwrap(RelayClient.clockAhead(fake.relay.rk)), Date().timeIntervalSince1970, accuracy: 5)

        fake.handler = { _ in .silent }
        do {
            _ = try await client.fetch("abc", within: 1)
            XCTFail("no error")
        } catch let e as RelayError {
            XCTAssertEqual(RelayTrouble(e, relay: "vm"), .noAnswer(after: 1))
        }
    }
}
