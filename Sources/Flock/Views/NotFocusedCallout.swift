import CoreText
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
    private static let textScale = 0.86
    /// Nerd Font's Font Awesome keyboard: Material's slashed variants blur at
    /// label size.
    private static let keyboard = "\u{F11C}"
    private static let faceHasIcon: Bool = {
        let font = CTFontCreateWithName(TerminalFont.face as CFString, 12, nil)
        var units = Array(keyboard.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: units.count)
        return CTFontGetGlyphsForCharacters(font, &units, &glyphs, units.count)
    }()

    var body: some View {
        let x = max(min(cursor.minX, bounds.width - width - Self.edgeInset), Self.edgeInset)
        HStack(spacing: 0) {
            HStack(spacing: max(cursor.width * 0.7, 5)) {
                icon
                Text("click to type")
            }
            .font(font)
            .foregroundStyle(theme.terminalGround)
            .padding(.leading, max(cursor.width * 0.7, 5))
            .padding(.trailing, max(cursor.width * 0.4, 3))
            .frame(height: cursor.height)
            .background(theme.terminalForeground)
            PowerlineTip()
                .fill(theme.terminalForeground)
                .frame(width: cursor.height / 2, height: cursor.height)
        }
        .fixedSize()
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .offset(x: x, y: cursor.minY)
        .frame(width: bounds.width, height: bounds.height, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    private var font: Font {
        .custom(TerminalFont.face, fixedSize: fontSizePoints * Self.textScale).weight(.semibold)
    }

    @ViewBuilder
    private var icon: some View {
        if Self.faceHasIcon {
            Text(Self.keyboard)
        } else {
            Image(systemName: "keyboard").font(.system(size: fontSizePoints * Self.textScale * 0.85, weight: .semibold))
        }
    }
}

private struct PowerlineTip: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}
