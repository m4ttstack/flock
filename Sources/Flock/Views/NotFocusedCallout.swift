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
    /// Cells of text from the cursor to the end of its row: the label starts
    /// past them rather than covering them.
    let textCellsFromCursor: Int
    let bounds: CGSize
    let fontSizePoints: Double

    @State private var width: CGFloat = 0

    private static let edgeInset: CGFloat = 4
    private static let textScale = 0.86
    /// Its click rays break up at text size.
    private static let iconScale = 1.15
    /// Nerd Font's Material "cursor default click", as an outline: Text clips
    /// a glyph to its advance, and this one draws past it.
    private static let mouseClick = GlyphOutline("\u{F0CFD}", face: TerminalFont.face)

    var body: some View {
        // The cursor's own cell stays clear: programs that draw their own
        // cursor block fill it in the label's colour, which swallows the tip.
        let start = cursor.minX + CGFloat(textCellsFromCursor + 2) * cursor.width
        let x = max(min(start, bounds.width - width - Self.edgeInset), Self.edgeInset)
        // Pulled back from the edge it would cover the cursor and its text,
        // so it takes the next row instead, or the one above on the last.
        let fits = x >= start
        let y = fits ? cursor.minY
            : cursor.maxY + cursor.height <= bounds.height ? cursor.maxY : cursor.minY - cursor.height
        HStack(spacing: 0) {
            PowerlineTip()
                .fill(theme.yellow)
                .frame(width: cursor.height / 2, height: cursor.height)
            HStack(spacing: max(cursor.width * 1.2, 9)) {
                icon
                Text("Click to focus")
            }
            .font(font)
            .foregroundStyle(theme.terminalGround)
            .padding(.leading, max(cursor.width * 0.4, 3))
            .padding(.trailing, max(cursor.width * 0.7, 5))
            .frame(height: cursor.height)
            .background(theme.yellow)
        }
        .fixedSize()
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .offset(x: x, y: y)
        .frame(width: bounds.width, height: bounds.height, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    private var font: Font {
        .custom(TerminalFont.face, fixedSize: fontSizePoints * Self.textScale).weight(.semibold)
    }

    @ViewBuilder
    private var icon: some View {
        if let outline = Self.mouseClick {
            let size = fontSizePoints * Self.iconScale
            outline.fill(theme.terminalGround)
                .frame(width: outline.size.width * size, height: outline.size.height * size)
        } else {
            Image(systemName: "cursorarrow.click").font(.system(size: fontSizePoints, weight: .semibold))
        }
    }
}

/// One glyph's outline, stretched to fill its frame; size is its drawn size
/// per point of font size.
private struct GlyphOutline: Shape {
    let unitPath: Path
    let size: CGSize

    init?(_ character: String, face: String) {
        let fontSize: CGFloat = 100
        let font = CTFontCreateWithName(face as CFString, fontSize, nil)
        var units = Array(character.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: units.count)
        guard CTFontGetGlyphsForCharacters(font, &units, &glyphs, units.count),
              let path = CTFontCreatePathForGlyph(font, glyphs[0], nil) else { return nil }
        let box = path.boundingBoxOfPath
        guard box.width > 0, box.height > 0 else { return nil }
        var toUnit = CGAffineTransform(scaleX: 1 / box.width, y: -1 / box.height)
            .translatedBy(x: -box.minX, y: -box.maxY)
        guard let unit = path.copy(using: &toUnit) else { return nil }
        unitPath = Path(unit)
        size = CGSize(width: box.width / fontSize, height: box.height / fontSize)
    }

    func path(in rect: CGRect) -> Path {
        unitPath.applying(CGAffineTransform(a: rect.width, b: 0, c: 0, d: rect.height, tx: rect.minX, ty: rect.minY))
    }
}

private struct PowerlineTip: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}
