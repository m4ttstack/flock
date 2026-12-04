import AppKit
@testable import FlockCore
import SwiftUI
import XCTest

/// The "Click to focus" label a pane shows at its cursor while the window is
/// not key, in a dark and a light theme. PNGs are written only when
/// `FLOCK_CHROME_RENDER_DIR` is set.
@MainActor
final class NotFocusedCalloutRenderTests: XCTestCase {
    private static let paneSize = CGSize(width: 420, height: 60)
    private static let cell = CGSize(width: 8, height: 18)
    private static let groundColor = Color(red: 1, green: 0, blue: 1)
    private static let groundHex = "#FF00FF"
    private static let scale: CGFloat = 2

    private struct Probe: View {
        let theme: Theme
        let cursorColumn: Int
        let textCells: Int

        var body: some View {
            ZStack(alignment: .topLeading) {
                NotFocusedCalloutRenderTests.groundColor
                NotFocusedCallout(
                    theme: theme,
                    cursor: CGRect(
                        origin: CGPoint(x: CGFloat(cursorColumn) * NotFocusedCalloutRenderTests.cell.width, y: 20),
                        size: NotFocusedCalloutRenderTests.cell
                    ),
                    textCellsFromCursor: textCells,
                    bounds: NotFocusedCalloutRenderTests.paneSize,
                    fontSizePoints: 13
                )
            }
            .frame(width: NotFocusedCalloutRenderTests.paneSize.width, height: NotFocusedCalloutRenderTests.paneSize.height)
        }
    }

    private func render(_ probe: Probe, name: String) async throws -> NSBitmapImageRep {
        let hosting = NSHostingView(rootView: probe)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.paneSize),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.colorSpace = .sRGB
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        for _ in 0..<8 {
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(50))
        }

        let bounds = hosting.bounds
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: Int(bounds.width * Self.scale), height: Int(bounds.height * Self.scale),
            bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.scaleBy(x: Self.scale, y: Self.scale)
        hosting.displayIgnoringOpacity(bounds, in: NSGraphicsContext(cgContext: context, flipped: false))
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        if let directory = ProcessInfo.processInfo.environment["FLOCK_CHROME_RENDER_DIR"], !directory.isEmpty {
            let url = URL(fileURLWithPath: directory).appendingPathComponent("not-focused-\(name).png")
            try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: url)
        }
        return image
    }

    /// Every pixel that is not the ground, as a box in points, origin
    /// top-left.
    private func paintedBox(_ image: NSBitmapImageRep) throws -> CGRect {
        let data = try XCTUnwrap(image.bitmapData)
        var box = CGRect.null
        for y in 0..<image.pixelsHigh {
            for x in 0..<image.pixelsWide {
                let offset = y * image.bytesPerRow + x * (image.bitsPerPixel / 8)
                let hex = String(format: "#%02X%02X%02X", data[offset], data[offset + 1], data[offset + 2])
                if hex != Self.groundHex { box = box.union(CGRect(x: x, y: y, width: 1, height: 1)) }
            }
        }
        let pixels = try XCTUnwrap(box.isNull ? nil : box, "the label painted nothing")
        return CGRect(
            x: pixels.minX / Self.scale, y: pixels.minY / Self.scale,
            width: pixels.width / Self.scale, height: pixels.height / Self.scale
        )
    }

    private var light: Theme {
        get throws { try XCTUnwrap(Theme.builtins.first { $0.id == ThemePalette.tokyoNightDay.id }) }
    }

    private func assertStarts(_ box: CGRect, atColumn column: Int, file: StaticString = #filePath, line: UInt = #line) {
        let expected = CGFloat(column) * Self.cell.width
        XCTAssertEqual(box.minX, expected, accuracy: 1.5, "the label starts in the wrong place: \(box)", file: file, line: line)
        XCTAssertEqual(box.minY, 20, accuracy: 1, "the label left the cursor's row: \(box)", file: file, line: line)
        XCTAssertEqual(box.height, Self.cell.height, accuracy: 1, "the label is not a row tall: \(box)", file: file, line: line)
    }

    func testOnABlankRowItLeavesTwoCellsAfterTheCursorInADarkTheme() async throws {
        let box = try paintedBox(await render(Probe(theme: .tokyoNight, cursorColumn: 4, textCells: 0), name: "dark"))
        assertStarts(box, atColumn: 6)
    }

    func testOnABlankRowItLeavesTwoCellsAfterTheCursorInALightTheme() async throws {
        let box = try paintedBox(await render(Probe(theme: light, cursorColumn: 4, textCells: 0), name: "light"))
        assertStarts(box, atColumn: 6)
    }

    func testTextAfterTheCursorPushesTheLabelPastIt() async throws {
        let box = try paintedBox(await render(Probe(theme: .tokyoNight, cursorColumn: 2, textCells: 10), name: "past-text"))
        assertStarts(box, atColumn: 14)
    }

    func testAtTheRightEdgeItTakesTheNextRowInsideThePane() async throws {
        let box = try paintedBox(await render(Probe(theme: .tokyoNight, cursorColumn: 50, textCells: 0), name: "edge"))
        let cursor = CGRect(origin: CGPoint(x: 50 * Self.cell.width, y: 20), size: Self.cell)
        XCTAssertLessThanOrEqual(box.maxX, Self.paneSize.width - 3, "the label ran off the pane: \(box)")
        XCTAssertGreaterThan(box.width, 80, "the label was squeezed: \(box)")
        XCTAssertFalse(box.insetBy(dx: 0.5, dy: 0.5).intersects(cursor), "the label covers the cursor: \(box)")
        XCTAssertEqual(box.minY, cursor.maxY, accuracy: 1, "the label did not take the next row: \(box)")
    }
}
