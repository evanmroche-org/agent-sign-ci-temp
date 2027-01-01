#if canImport(SwiftUI)
import SwiftUI

/// The switch on a notice. The switch of the system has no fixed contrast on a tinted block. The
/// whole line can be tapped. For VoiceOver it is still a switch.
public struct CardSwitch: ToggleStyle {
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.isEnabled) private var isEnabled

    public init() {}
    nonisolated(unsafe) public static var actions = 0 // only for a measurement

    public func makeBody(configuration: Configuration) -> some View {
        Button {
            Self.actions += 1
            configuration.isOn.toggle()
        } label: {
            let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Space.s))
                : AnyLayout(HStackLayout(spacing: Theme.Space.m))
            layout {
                configuration.label.frame(maxWidth: .infinity, alignment: .leading)
                track(configuration.isOn)
                    .frame(maxWidth: size.isAccessibilitySize ? .infinity : nil, alignment: .trailing)
            }
            .frame(minHeight: Theme.Size.hitArea)
        }
        .buttonStyle(PressStyle())
        .opacity(isEnabled ? 1 : Theme.Opacity.notReady)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
        }
    }

    private func track(_ on: Bool) -> some View {
        let margin: CGFloat = 2, track = Theme.Size.switchTrack
        return Capsule()
            .fill(on ? Theme.Switch.on : Theme.Switch.off)
            .overlay(alignment: on ? .trailing : .leading) {
                Circle().fill(Theme.Switch.knob).padding(margin)
            }
            .frame(width: track.width, height: track.height)
    }
}
#endif
