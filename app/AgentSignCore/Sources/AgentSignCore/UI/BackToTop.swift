#if canImport(SwiftUI)
import SwiftUI

/// A small button over the upper edge of the rows that goes back to the first row.
///
/// Only a notification needs it. iOS moves the whole notification with a drag down, and closes it when the drag
/// ends more than 60 points under the start. This is a scroll view of SpringBoard, in another process
/// (`PLExpandedPlatterPresentationView`, read on iOS 26.5). It moves together with the rows, and no gesture and no
/// setting of the extension stops it. So the rows scroll up with a finger, and back with this button.
struct BackToTop: ViewModifier {
    @Environment(\.cardIsInNotification) private var isOn
    @Environment(\.lessMotion) private var lessMotion
    /// The first row is not fully on the screen.
    let isScrolled: Bool
    let go: () -> Void

    func body(content: Content) -> some View {
        content.overlay(alignment: .topTrailing) {
            if isOn, isScrolled {
                Button { withAnimation(lessMotion ? nil : .snappy(duration: 0.25)) { go() } } label: {
                    Icon(.backToTop, .control)
                        .textRole(.note, color: Theme.Ink.link)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .frame(width: 32, height: 32)
                        .background(Theme.surface, in: Circle())
                        .overlay { Circle().strokeBorder(Theme.controlBorder, lineWidth: 1) }
                        .frame(width: Theme.Size.hitArea, height: Theme.Size.hitArea)
                }
                .buttonStyle(PressStyle())
                // Voice Control uses this name too.
                .accessibilityLabel(Text(verbatim: CardText.backToTop))
                .accessibilityIdentifier("card.top")
                .padding(.trailing, Theme.Space.s)
                .transition(.opacity.animation(.easeOut(duration: 0.12)))
            }
        }
    }
}

private struct CardIsInNotificationKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// iOS takes each drag down for itself, so the card shows `BackToTop`.
    public var cardIsInNotification: Bool {
        get { self[CardIsInNotificationKey.self] }
        set { self[CardIsInNotificationKey.self] = newValue }
    }
}
#endif
