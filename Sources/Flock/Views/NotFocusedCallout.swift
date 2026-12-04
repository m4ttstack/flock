import FlockCore
import SwiftUI

extension EnvironmentValues {
    /// False while the window is not key: typing would go elsewhere.
    @Entry var windowTakesKeys = true
}

/// The focused pane's cursor, stretched into a label while the window is not
/// key: the thing watched while typing says typing will not land.
struct NotFocusedCallout: View {
    let theme: Theme
    /// The cursor cell in the surface's points, origin top-left.
    let cursor: CGRect
    let bounds: CGSize
    let fontSizePoints: Double

    @State private var width: CGFloat = 0

    private static let edgeInset: CGFloat = 4
    private static let radius: CGFloat = 3
    private static let textScale = 0.86

    var body: some View {
        let x = max(min(cursor.minX, bounds.width - width - Self.edgeInset), Self.edgeInset)
        Text("click to type")
            .font(.custom(TerminalFont.face, fixedSize: fontSizePoints * Self.textScale).weight(.semibold))
            .foregroundStyle(theme.terminalGround)
            .padding(.horizontal, max(cursor.width * 0.8, 6))
            .frame(height: cursor.height)
            .background(RoundedRectangle(cornerRadius: Self.radius, style: .continuous).fill(theme.terminalForeground))
            .fixedSize()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .offset(x: x, y: cursor.minY)
            .frame(width: bounds.width, height: bounds.height, alignment: .topLeading)
            .allowsHitTesting(false)
    }
}
