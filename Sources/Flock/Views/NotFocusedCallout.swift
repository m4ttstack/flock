import FlockCore
import SwiftUI

extension EnvironmentValues {
    /// False while the window is not key: typing would go elsewhere.
    @Entry var windowTakesKeys = true
}

/// Points at the focused pane's terminal cursor while the window is not key:
/// where typing would land, it says typing will not land there.
struct NotFocusedCallout: View {
    let theme: Theme
    /// The cursor cell in the surface's points, origin top-left.
    let cursor: CGRect
    let bounds: CGSize

    @State private var bubbleWidth: CGFloat = 0

    private static let arrow = CGSize(width: 6, height: 11)
    private static let gap: CGFloat = 4
    private static let edgeInset: CGFloat = 6
    private static let height: CGFloat = 24
    private static let radius: CGFloat = 7

    var body: some View {
        let width = bubbleWidth + Self.arrow.width
        let onRight = cursor.maxX + Self.gap + width + Self.edgeInset <= bounds.width
            || cursor.minX - Self.gap - width < Self.edgeInset
        let x = onRight ? cursor.maxX + Self.gap : cursor.minX - Self.gap - width
        let y = min(max(cursor.midY - Self.height / 2, Self.edgeInset), bounds.height - Self.height - Self.edgeInset)
        label
            .padding(.leading, onRight ? Self.arrow.width : 0)
            .padding(.trailing, onRight ? 0 : Self.arrow.width)
            .background {
                CursorCalloutShape(arrowOnLeft: onRight, arrow: Self.arrow, radius: Self.radius, arrowY: cursor.midY - y)
                    .fill(theme.textStrong)
                    .shadow(color: .black.opacity(0.18), radius: 0.5, y: 0.5)
                    .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
            }
            .offset(x: x, y: y)
            .frame(width: bounds.width, height: bounds.height, alignment: .topLeading)
            .allowsHitTesting(false)
    }

    private var label: some View {
        HStack(spacing: 6) {
            Image(systemName: "keyboard")
                .font(.system(size: 10, weight: .medium))
                .opacity(0.7)
            (Text("Not focused").font(ChromeType.inter(11.5, .semibold))
                + Text("  click to type").font(ChromeType.inter(11.5, .medium)).foregroundStyle(theme.chrome.opacity(0.6)))
        }
        .foregroundStyle(theme.chrome)
        .padding(.horizontal, 10)
        .frame(height: Self.height)
        .fixedSize()
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { bubbleWidth = $0 }
    }
}

/// A rounded box with one arrow on its left or right side, as one path so
/// fill and shadow have no seam.
private struct CursorCalloutShape: Shape {
    let arrowOnLeft: Bool
    let arrow: CGSize
    let radius: CGFloat
    /// The arrow tip's height within the shape.
    let arrowY: CGFloat

    func path(in rect: CGRect) -> Path {
        let body = arrowOnLeft
            ? CGRect(x: rect.minX + arrow.width, y: rect.minY, width: rect.width - arrow.width, height: rect.height)
            : CGRect(x: rect.minX, y: rect.minY, width: rect.width - arrow.width, height: rect.height)
        let box = Path(roundedRect: body, cornerRadius: radius, style: .continuous)
        let half = arrow.height / 2
        let tipY = min(max(arrowY, body.minY + radius + half), body.maxY - radius - half)
        let baseX = arrowOnLeft ? body.minX + 1 : body.maxX - 1
        let tipX = arrowOnLeft ? rect.minX : rect.maxX
        var tip = Path()
        tip.move(to: CGPoint(x: baseX, y: tipY - half))
        tip.addLine(to: CGPoint(x: tipX, y: tipY))
        tip.addLine(to: CGPoint(x: baseX, y: tipY + half))
        tip.closeSubpath()
        return box.union(tip)
    }
}
