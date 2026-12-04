import FlockCore
import SwiftUI

/// Drawn over the whole window while it is not key: a soft edge and a tab
/// hanging from the top, so typing that would go to another window shows
/// before it is lost. It sits over the UI, never in its layout, so nothing
/// moves when it comes and goes.
struct NotFocusedCue: View {
    let theme: Theme

    private static let edgeWidth: CGFloat = 3
    private static let tabHeight: CGFloat = 28
    private static let tabRadius: CGFloat = 9

    var body: some View {
        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: ChromeRadius.window, style: .continuous)
                .strokeBorder(theme.hairFocus, lineWidth: Self.edgeWidth)
            tab
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private var tab: some View {
        let shape = UnevenRoundedRectangle(
            bottomLeadingRadius: Self.tabRadius, bottomTrailingRadius: Self.tabRadius, style: .continuous
        )
        return HStack(spacing: 8) {
            Image(systemName: "keyboard")
                .font(.system(size: 12, weight: .semibold))
            Text("Not focused · click to type")
                .font(ChromeType.inter(12, .semibold))
        }
        .foregroundStyle(theme.textDim)
        .padding(.horizontal, 16)
        .frame(height: Self.tabHeight)
        .background(shape.fill(theme.tabRest))
        .overlay(shape.strokeBorder(theme.hairFocus, lineWidth: 1))
    }
}
