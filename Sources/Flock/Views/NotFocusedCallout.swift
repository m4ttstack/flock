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

    @State private var bubbleSize: CGSize = .zero

    private static let pointer = CGSize(width: 14, height: 7)
    private static let gap: CGFloat = 3
    private static let edgeInset: CGFloat = 8
    private static let bubbleHeight: CGFloat = 28
    private static let pointerReach: CGFloat = 16

    var body: some View {
        let below = cursor.maxY + Self.gap + Self.pointer.height + Self.bubbleHeight <= bounds.height
        let pointerX = cursor.midX - Self.pointer.width / 2
        let pointerY = below ? cursor.maxY + Self.gap : cursor.minY - Self.gap - Self.pointer.height
        let bubbleY = below ? pointerY + Self.pointer.height : pointerY - Self.bubbleHeight
        let bubbleX = min(
            max(cursor.midX - Self.pointerReach, Self.edgeInset),
            max(bounds.width - bubbleSize.width - Self.edgeInset, Self.edgeInset)
        )
        ZStack(alignment: .topLeading) {
            PointerShape(up: below)
                .fill(theme.accent)
                .frame(width: Self.pointer.width, height: Self.pointer.height)
                .offset(x: pointerX, y: pointerY)
            bubble
                .onGeometryChange(for: CGSize.self) { $0.size } action: { bubbleSize = $0 }
                .offset(x: bubbleX, y: bubbleY)
        }
        .frame(width: bounds.width, height: bounds.height, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    private var bubble: some View {
        HStack(spacing: 8) {
            Image(systemName: "keyboard")
                .font(.system(size: 12, weight: .semibold))
            Text("Not focused · click to type")
                .font(ChromeType.inter(12, .semibold))
        }
        .foregroundStyle(theme.chrome)
        .padding(.horizontal, 12)
        .frame(height: Self.bubbleHeight)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(theme.accent))
        .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
        .fixedSize()
    }
}

private struct PointerShape: Shape {
    let up: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        if up {
            path.move(to: CGPoint(x: rect.midX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        } else {
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        }
        path.closeSubpath()
        return path
    }
}
