import CryptoKit
import Foundation
import LocalAuthentication

/// The faces or fingers that are set up on this device now. A key with a biometry rule stops working
/// for good when they change.
public enum Biometry {
    /// For tests.
    static var read: () -> String? = { state(of: LAContext()) }

    /// iOS gives each process its own value for the same faces, so a value of the notification card
    /// says nothing in the app. Only the app keeps values and compares them.
    static var isExtension = Bundle.main.bundleURL.pathExtension == "appex"

    /// For tests.
    static var systemVersion = ProcessInfo.processInfo.operatingSystemVersion.majorVersion

    /// Names the set without telling it, after the major version of the system: "27.<hash>". Nil: not known, for
    /// example while Touch ID is locked, or in an extension.
    public static var state: String? { isExtension ? nil : read().map { "\(systemVersion).\($0)" } }

    static func state(of context: LAContext) -> String? {
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil), let d = context.evaluatedPolicyDomainState else { return nil }
        return Data(SHA256.hash(data: d)).base64URL
    }

    /// Something unknown is not a change. A new major version of the system can give another value for the same
    /// faces, so a value of another version, or an old one with no version, says nothing.
    public static func changed(_ kept: String?, now: String?) -> Bool {
        guard let kept, let now, let version = now.firstIndex(of: "."), kept.hasPrefix(now[...version]) else { return false }
        return kept != now
    }

    /// Why iOS makes no key with Face ID now. Nil: another reason, which the creation then gives.
    public static func obstacle(_ e: LAError.Code?, _ w: DeviceWords = .iPhone) -> Words? {
        switch e {
        case .passcodeNotSet?: return Words(.notice, "Set a passcode on this iPhone first.", "In Settings, open \(w.bio) & Passcode.")
        case .biometryNotEnrolled?: return Words(.notice, "Set up \(w.bio) first.", "In Settings, open \(w.bio) & Passcode.")
        case .biometryNotAvailable?:
            let off = CardText.faceIDIsOff(w)
            return Words(.notice, off.fact + ".", off.sentence)
        default: return nil
        }
    }

    /// False: the owner does not let the app use it. No signature works then.
    public static var isAllowed: Bool { isAllowed(Keys.biometryProblem()) }
    static func isAllowed(_ e: LAError.Code?) -> Bool { e != .biometryNotAvailable }
}
