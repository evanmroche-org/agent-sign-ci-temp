import AgentSignCore
import Combine
import DeclaredAgeRange
import PermissionKit
import UIKit

extension AppModel {
    /// Outside of the model, because iOS can start the app in the background only to give it the answer of a parent.
    static let significantChange = newChange()
    private static var noWatch: AnyCancellable?

    /// Each start of the app calls it. A no takes the tickets off the relays, also in the background.
    static func listenToParent() {
        noWatch = significantChange?.$gate.filter { $0 == .parent }.sink { _ in Task { await shared.engine.syncPush() } }
        significantChange?.listen()
    }

    /// Nil before iOS 26.4, which is the first one that says what a significant change needs.
    static func newChange() -> SignificantChange? {
        guard #available(iOS 26.4, *) else { return nil }
        return SignificantChange(asks: .init(needs: {
            let all = try await AgeRangeService.shared.requiredRegulatoryFeatures
            var needs: Set<SignificantChange.Need> = []
            if all.contains(.significantAppChangeRequiresParentalConsent) { needs.insert(.parent) }
            if all.contains(.significantAppChangeRequiresAdultNotification) { needs.insert(.adultNotice) }
            return needs
        }, isAdult: {
            guard let front else { throw CancellationError() }
            guard case .sharing(let range) = try await AgeRangeService.shared.requestAgeRange(ageGates: 18, in: front) else { return nil }
            return SignificantChange.isAdult(from: range.lowerBound, to: range.upperBound)
        }, showNotice: {
            guard let scene = front?.view.window?.windowScene else { throw CancellationError() }
            try await AgeRangeService.shared.showSignificantUpdateAcknowledgment(in: scene, updateDescription: PhoneText.changeDescription)
        }, askParent: {
            guard let front else { throw CancellationError() }
            let topic = SignificantAppUpdateTopic(description: PhoneText.changeDescription)
            do {
                try await AskCenter.shared.ask(PermissionQuestion(significantAppUpdateTopic: topic), in: front)
            } catch AskError.notAvailable {
                throw SignificantChange.NoParentNeeded()
            }
        }, answers: {
            AsyncStream { out in
                let task = Task {
                    for await r in AskCenter.shared.responses(for: SignificantAppUpdateTopic.self) {
                        out.yield(.init(question: r.question.topic.description, isYes: r.choice.answer == .approval))
                    }
                    out.finish()
                }
                out.onTermination = { _ in task.cancel() }
            }
        // With no scene in front, a window of iOS can be over the app.
        }, isShowing: { front.map { $0.presentedViewController != nil } ?? true }))
    }

    /// The next step of the significant change. Never over a request, a sheet, or the demo. A window that
    /// comes by itself opens only over the home screen. One that the owner asked for also opens over a page.
    func lookAtChange() {
        change?.look(hold: { byOwner in !showsDemo && (byOwner || path.isEmpty) && engine.waiting.open.isEmpty && screens.hold() },
                     release: { [weak self] in self?.screens.release() })
    }

    /// `Ask a parent or guardian`. The question about banners is over: it comes again after a yes.
    func askParent() {
        change?.askParent { [weak self] in self?.say(PhoneText.parentNotAsked) }
        closeSheet()
    }

    /// The last sheet or notice is gone from the screen.
    func sheetIsGone() {
        screens.closed()
        lookAtChange()
    }
}
