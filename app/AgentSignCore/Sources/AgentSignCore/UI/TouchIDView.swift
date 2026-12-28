#if os(macOS)
import AppKit
import LocalAuthentication
import LocalAuthenticationEmbeddedUI
import SwiftUI

/// The fingerprint of macOS on our own panel. While it is there, `evaluatePolicy` with its context opens no window of
/// macOS. It has no text, so the panel around it must say what the finger is for.
struct TouchIDView: NSViewRepresentable {
    /// The size that macOS gives this view.
    static let side: CGFloat = 32

    private let mark: Mark

    /// `onScreen` runs one time, when the view is in a window.
    @MainActor init(_ context: LAContext, onScreen: @escaping () -> Void) { mark = Mark(context, onScreen) }

    func makeNSView(context: Context) -> NSView { Holder(mark) }
    func updateNSView(_ v: NSView, context: Context) {}

    /// The one view of the context, for as long as the finger is needed.
    @MainActor
    private final class Mark {
        let view: LAAuthenticationView
        var onScreen: (() -> Void)?

        init(_ context: LAContext, _ onScreen: @escaping () -> Void) {
            view = LAAuthenticationView(context: context, controlSize: .small)
            self.onScreen = onScreen
        }
    }

    /// SwiftUI makes some of these only to measure them. The one in the window takes the view.
    private final class Holder: NSView {
        private let mark: Mark

        init(_ mark: Mark) {
            self.mark = mark
            super.init(frame: NSRect(x: 0, y: 0, width: TouchIDView.side, height: TouchIDView.side))
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            // Never the size of this view: macOS ends Touch ID when it is empty for a moment.
            mark.view.frame = NSRect(x: 0, y: 0, width: TouchIDView.side, height: TouchIDView.side)
            addSubview(mark.view)
            mark.onScreen?()
            mark.onScreen = nil
        }
    }
}

private struct TouchIDKey: EnvironmentKey { static let defaultValue: TouchIDView? = nil }

extension EnvironmentValues {
    /// Stands in place of the symbol of `Use Touch ID`.
    var touchIDView: TouchIDView? {
        get { self[TouchIDKey.self] }
        set { self[TouchIDKey.self] = newValue }
    }
}
#endif
