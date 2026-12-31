#if canImport(SwiftUI)
import SwiftUI

/// The Agent Sign mark: one pen line that writes an A.
/// The path runs in the order of the hand, so `trim(from: 0, to: t)` writes it.
/// Stroke it with `strokeStyle(in:)`. It is an open line: do not fill it.
/// The app icon has the same curves, so do not change them here alone.
public struct AgentSignMark: Shape {
    public enum Drawing: Sendable {
        /// For 33 pt and more.
        case regular
        /// Heavier, with a wider loop. For 32 pt and less.
        case small
    }
    public enum Fit: Sendable {
        /// The whole square canvas with its margins, as on the tile.
        case canvas
        /// The line itself touches the edges. For the mark without a tile.
        case ink
    }

    public var drawing: Drawing
    public var fit: Fit

    public init(_ drawing: Drawing = .regular, fit: Fit = .canvas) {
        self.drawing = drawing
        self.fit = fit
    }

    private typealias Point = (x: Double, y: Double)
    private struct Pen: Sendable {
        let start: Point
        let curves: [(c1: Point, c2: Point, end: Point)]
        /// Side of the square canvas, width of the line, and the box around the line with its round ends.
        let canvas: Double, width: Double, ink: CGRect
    }

    private static let regular = Pen(start: (70.552, 71.370), curves: [
        ((65.141, 63.479), (62.210, 53.333), (58.152, 39.430)),
        ((56.047, 32.291), (55.296, 27.030), (50.636, 27.030)),
        ((45.977, 27.030), (45.075, 32.141), (43.422, 39.430)),
        ((40.416, 52.582), (37.710, 71.370), (28.467, 71.370)),
        ((23.582, 71.370), (20.200, 67.762), (20.200, 63.103)),
        ((20.200, 57.842), (24.333, 54.836), (30.345, 53.935)),
        ((48.382, 51.229), (66.418, 50.327), (82.200, 39.806))
    ], canvas: 100, width: 8, ink: CGRect(x: 16.200, y: 23.030, width: 70.000, height: 52.339))

    private static let small = Pen(start: (12.200, 13.000), curves: [
        ((11.000, 11.200), (10.400, 9.000), (9.700, 6.400)),
        ((9.200, 4.200), (9.000, 2.600), (7.900, 2.600)),
        ((6.800, 2.600), (6.600, 4.200), (6.100, 6.400)),
        ((5.300, 9.800), (5.200, 13.100), (3.400, 13.100)),
        ((2.000, 13.100), (1.500, 12.000), (1.500, 10.800)),
        ((1.500, 9.300), (2.600, 8.500), (4.000, 8.500)),
        ((7.600, 8.500), (11.000, 8.400), (14.400, 6.400))
    ], canvas: 16, width: 1.5, ink: CGRect(x: 0.750, y: 1.850, width: 14.400, height: 12.000))

    private var pen: Pen { drawing == .small ? Self.small : Self.regular }

    /// Width divided by height of the line. Use it for a frame with `fit: .ink`.
    public var inkAspectRatio: CGFloat { pen.ink.width / pen.ink.height }

    private func placement(in rect: CGRect) -> (scale: CGFloat, dx: CGFloat, dy: CGFloat) {
        let box = fit == .ink ? pen.ink : CGRect(x: 0, y: 0, width: pen.canvas, height: pen.canvas)
        let scale = min(rect.width / box.width, rect.height / box.height)
        return (scale, rect.midX - box.midX * scale, rect.midY - box.midY * scale)
    }

    public func path(in rect: CGRect) -> Path {
        let place = placement(in: rect)
        func at(_ p: Point) -> CGPoint {
            CGPoint(x: p.x * place.scale + place.dx, y: p.y * place.scale + place.dy)
        }
        var path = Path()
        path.move(to: at(pen.start))
        for c in pen.curves {
            path.addCurve(to: at(c.end), control1: at(c.c1), control2: at(c.c2))
        }
        return path
    }

    /// Round ends, and the right width for a frame of this size.
    public func strokeStyle(in size: CGSize) -> StrokeStyle {
        let scale = placement(in: CGRect(origin: .zero, size: size)).scale
        return StrokeStyle(lineWidth: pen.width * scale, lineCap: .round, lineJoin: .round)
    }
}

/// The orange tile for use inside the app. Not for the app icon: the system masks that one.
public struct AgentSignTile: View {
    private let size: CGFloat

    public init(size: CGFloat) { self.size = size }

    public var body: some View {
        let mark = AgentSignMark(size > 32 ? .regular : .small)
        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
            .fill(LinearGradient(colors: [Theme.color(ThemeTokens.tileTop), Theme.color(ThemeTokens.tileBottom)],
                                 startPoint: .top, endPoint: .bottom))
            .overlay {
                mark.stroke(Theme.color(ThemeTokens.tileMark), style: mark.strokeStyle(in: CGSize(width: size, height: size)))
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// The mark writes itself once. Show it only after the relay confirmed an approval.
/// With Reduce Motion it is complete at once. The caller sets the color with `foregroundStyle`.
public struct AgentSignMoment: View {
    @Environment(\.lessMotion) private var lessMotion
    @State private var written = false
    private let height: CGFloat
    /// The time to write it. The card of an approval waits for it: `CardModel`.
    static let seconds: TimeInterval = 0.675

    public init(height: CGFloat = 30) { self.height = height }

    public var body: some View {
        let mark = AgentSignMark(.regular, fit: .ink)
        let size = CGSize(width: height * mark.inkAspectRatio, height: height)
        mark.trim(from: 0, to: written || lessMotion ? 1 : 0)
            .stroke(style: mark.strokeStyle(in: size))
            .transaction { if lessMotion { $0.animation = nil } }
            .frame(width: size.width, height: size.height)
            .onAppear {
                guard !lessMotion else { written = true; return }
                withAnimation(.easeOut(duration: Self.seconds)) { written = true }
            }
            .accessibilityHidden(true)
    }
}
#endif
