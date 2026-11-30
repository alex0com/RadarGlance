import SwiftUI

/// A bar about a quarter of the tile wide, labeled in miles: 10, 20 and 40 mi for the fixed
/// zooms, and a round length for the pinned view.
///
/// `tileSide` is the on-screen length, in points, of the full square tile. A square shown
/// with `.aspectRatio(contentMode: .fill)` spans its view's longer side, so pass
/// `max(width, height)` of that view; this stays right when a widget crops the square.
public struct ScaleBar: View {
    /// Width of the whole tile.
    public let widthMiles: Double
    public let tileSide: CGFloat

    public init(widthMiles: Double, tileSide: CGFloat) {
        self.widthMiles = widthMiles
        self.tileSide = tileSide
    }

    /// The largest 1, 2, 4 or 5 × 10ⁿ miles up to a quarter of `widthMiles`.
    public nonisolated static func barMiles(forWidth widthMiles: Double) -> Double {
        let quarter = widthMiles / 4
        guard quarter > 0 else { return 0 }
        let power = pow(10, (log10(quarter)).rounded(.down))
        return [5, 4, 2, 1].map { $0 * power }.first { $0 <= quarter * 1.000_001 } ?? power
    }

    public var body: some View {
        let miles = Self.barMiles(forWidth: widthMiles)
        VStack(alignment: .trailing, spacing: 1) {
            Text("\(miles.formatted(.number.precision(.significantDigits(1...2)))) mi")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white)
                .shadow(color: .black, radius: 2)
            BarShape()
                .stroke(.black.opacity(0.6), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                .overlay(BarShape().stroke(.white, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)))
                .frame(width: widthMiles > 0 ? tileSide * miles / widthMiles : 0, height: 4)
        }
        .accessibilityHidden(true)
    }

    private struct BarShape: Shape {
        func path(in rect: CGRect) -> Path {
            Path { path in
                path.move(to: CGPoint(x: rect.minX, y: rect.minY))
                path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            }
        }
    }
}
