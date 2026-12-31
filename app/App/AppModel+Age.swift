import AgentSignCore
import DeclaredAgeRange
import UIKit

extension AppModel {
    static func newAgeSignal() -> AgeSignal? {
        guard #available(iOS 26.2, *) else { return nil }
        return AgeSignal(asks: .init(isNeeded: {
            if #available(iOS 26.4, *) {
                return try await AgeRangeService.shared.requiredRegulatoryFeatures.contains(.declaredAgeRangeRequired)
            }
            return try await AgeRangeService.shared.isEligibleForAgeFeatures
        }, request: {
            guard let front else { throw CancellationError() }
            _ = try await AgeRangeService.shared.requestAgeRange(ageGates: 18, in: front)
        // With no scene in front, a window of iOS can be over the app.
        }, isShowing: { front.map { $0.presentedViewController != nil } ?? true }))
    }

    /// Asks iOS for the age range when a law wants it. Never over a request, a sheet, or the demo. A page over the
    /// home screen can show an alert, so the question waits for the home screen.
    func askAge() {
        age?.look(hold: { !showsDemo && path.isEmpty && engine.waiting.open.isEmpty && screens.hold() }, release: { [weak self] in self?.screens.release() })
    }

    /// The view controller of the window in front.
    static var front: UIViewController? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.keyWindow?.rootViewController
    }
}
