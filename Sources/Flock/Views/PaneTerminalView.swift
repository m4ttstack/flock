import AppKit
import FlockCore
import SwiftUI

/// Live 1:1 rendering of one pane via a real libghostty surface whose PTY
/// child is a herdr-aware bridge process (`ControlBridge`) -- see
/// `GhosttyControlSurfaceFactory`. Input, mouse passthrough, clipboard,
/// scroll (through herdr's real viewport, never a local scrollback -- herdr
/// streams viewport repaints, so libghostty holds none of its own) and
/// resize all happen inside `GhosttySurfaceView`/`GhosttySession` themselves;
/// this wrapper only hosts the surface and keeps it restyled when the active
/// theme changes.
struct GhosttyPaneTerminalView: View {
    let surface: any GhosttyPaneSurface
    /// The box grid the surface is framed at, for the grid log only.
    let grid: PTYSize
    let theme: Theme
    let isFocused: Bool
    /// How far the surface is set back while its pane has no focus.
    var shade = SurfaceShade.none
    /// The Terminal Text size every pane shares.
    let fontSizePoints: Double
    /// Whether Option acts as Alt, and on which key, every pane shares.
    let optionAsAlt: OptionAsAlt
    /// `RearrangeMode.active`: while true, `GhosttySurfaceView` forwards no
    /// mouse event to the terminal.
    let rearrangeActive: Bool
    /// Where a plain right-click goes while the pane's program has the mouse.
    let rightClickMode: RightClickMode
    /// `DragCoordinator.isPaneDragInFlight`: while true the cursor is
    /// closed-hand everywhere, not just over this pane.
    let paneDragInProgress: Bool
    /// `SessionViewModel.isLauncherShowing`: while true this pane's
    /// surface claims no mouse point at all, so `PaneLauncherOverlay`'s
    /// button row (drawn above it in SwiftUI) receives clicks and hover.
    let isLauncherShowing: Bool
    /// `SessionViewModel.renameTarget != nil`: while an inline editor is
    /// open anywhere in the window, this pane's surface makes no
    /// first-responder claim of its own.
    let editorIsOpen: Bool
    /// A left click (mouse-down) landed in this UNFOCUSED pane's body --
    /// wired to `SessionViewModel.jumpToHerdr(pane:)`. It is how herdr focus
    /// ever moves to this pane at all, since only the header row has its
    /// own tap gesture; an ALREADY-focused pane's body click (a drag-select
    /// start included) never fires this, since a real `pane.focus` RPC on
    /// every click into a pane the user is already working in would serve
    /// no purpose (see `GhosttySurfaceView.mouseDown`'s own gate).
    let onPrimaryClick: () -> Void
    /// Builds this pane's right-click `NSMenu` on demand -- see
    /// `GhosttySurfaceView.paneMenu()`, the only place it is actually called.
    let menuProvider: () -> NSMenu?
    /// The pane's current folder, which a relative path printed in it is
    /// relative to. Read at the click, never at render.
    let linkFolder: () -> String?
    /// The agent's conversation, which its pasted images are kept under.
    let conversation: String?
    /// False while a modal is over the pane, which a drop would go through.
    let acceptsDrops: Bool
    let agent: String?
    /// A grab that became a drag in the pane body, with its point in the
    /// body's own top-left space -- the caller adds the body's own origin to
    /// reach the drag space. Called once, at the start; the drag itself
    /// belongs to `DragCoordinator` from then on.
    let onBodyDragBegan: (CGPoint) -> Void

    @State private var findBarFrame: CGRect?
    @State private var linkChipSize: (link: PaneLink, size: CGSize)?

    @Environment(\.windowTakesKeys) private var windowTakesKeys

    private static let space = "flock.pane.terminal"
    private static let calloutRefresh: TimeInterval = 0.5

    init(
        surface: any GhosttyPaneSurface, grid: PTYSize, theme: Theme, isFocused: Bool, shade: SurfaceShade = .none,
        fontSizePoints: Double, optionAsAlt: OptionAsAlt,
        rearrangeActive: Bool = false, rightClickMode: RightClickMode = .program,
        paneDragInProgress: Bool = false, isLauncherShowing: Bool = false,
        editorIsOpen: Bool = false,
        onPrimaryClick: @escaping () -> Void = {}, menuProvider: @escaping () -> NSMenu? = { nil },
        linkFolder: @escaping () -> String? = { nil },
        conversation: String? = nil, agent: String? = nil, acceptsDrops: Bool = true,
        onBodyDragBegan: @escaping (CGPoint) -> Void = { _ in }
    ) {
        self.surface = surface
        self.grid = grid
        self.theme = theme
        self.isFocused = isFocused
        self.shade = shade
        self.fontSizePoints = fontSizePoints
        self.optionAsAlt = optionAsAlt
        self.rearrangeActive = rearrangeActive
        self.rightClickMode = rightClickMode
        self.paneDragInProgress = paneDragInProgress
        self.isLauncherShowing = isLauncherShowing
        self.editorIsOpen = editorIsOpen
        self.onPrimaryClick = onPrimaryClick
        self.menuProvider = menuProvider
        self.linkFolder = linkFolder
        self.conversation = conversation
        self.acceptsDrops = acceptsDrops
        self.agent = agent
        self.onBodyDragBegan = onBodyDragBegan
    }

    private var session: GhosttySession? { (surface as? GhosttySessionSurfaceHandle)?.session }

    var body: some View {
        let search = session?.search
        let findBarOpen = search?.isOpen == true
        ZStack(alignment: .topTrailing) {
            GhosttySurfaceRepresentable(
                surface: surface, grid: grid, theme: theme, isFocused: isFocused, fontSizePoints: fontSizePoints,
                optionAsAlt: optionAsAlt, shade: shade,
                rearrangeActive: rearrangeActive, rightClickMode: rightClickMode,
                paneDragInProgress: paneDragInProgress, isLauncherShowing: isLauncherShowing,
                // The find field is an editor too: while it holds the
                // keyboard, this pane's terminal must not take it back.
                editorIsOpen: editorIsOpen || search?.fieldHasFocus == true,
                findBarFrame: findBarOpen ? findBarFrame : nil,
                onPrimaryClick: onPrimaryClick, menuProvider: menuProvider, linkFolder: linkFolder,
                onBodyDragBegan: onBodyDragBegan
            )
            // `updateNSView` drives the view's own session, so a surface that
            // replaced one whose bridge ended needs a view of its own.
            .id(ObjectIdentifier(surface))
            if let session, let search, findBarOpen {
                TerminalFindBar(
                    theme: theme, search: search,
                    onSearch: { session.searchFor($0) },
                    onNavigate: { session.navigateSearch(forward: $0) },
                    onClose: { session.endSearch() }
                )
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { findBarFrame = $0 }
                .padding(ChromeMetrics.FindBar.inset)
            }
        }
        .overlay(alignment: .topLeading) {
            if let line = session?.linkChip.underline {
                Rectangle()
                    .fill(theme.accent)
                    .frame(width: line.width, height: line.height)
                    .offset(x: line.minX, y: line.minY)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topLeading) {
            if let session {
                PastedImagesOverlay(
                    theme: theme, model: session.pastedImages, space: Self.space,
                    fontSizePoints: fontSizePoints, shade: shade,
                    showsTray: !rearrangeActive && !paneDragInProgress && !isLauncherShowing
                )
            }
        }
        .overlay(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                if let session, let chip = session.linkChip.chip {
                    linkChip(chip, in: session)
                        .transition(.opacity.combined(with: .offset(y: ChromeMetrics.LinkChip.fadeRise)))
                }
            }
            .animation(
                session?.linkChip.chip == nil
                    ? .easeIn(duration: ChromeMetrics.LinkChip.fadeOut)
                    : .easeOut(duration: ChromeMetrics.LinkChip.fade),
                value: session?.linkChip.chip
            )
        }
        .overlay {
            if isFocused, !windowTakesKeys, let session {
                // The cursor moves under streaming output with no event to
                // watch, so the callout follows it by polling.
                TimelineView(.periodic(from: .now, by: Self.calloutRefresh)) { _ in
                    GeometryReader { proxy in
                        if let cursor = session.imeCursorRect() {
                            let text = session.textCellsFromCursor() ?? 0
                            let stepPast = text > 0 ? CGFloat(text + 1) * cursor.width : 0
                            // libghostty's y is the cursor's bottom edge.
                            NotFocusedCallout(
                                theme: theme,
                                cursor: CGRect(
                                    x: cursor.minX + stepPast, y: cursor.minY - cursor.height,
                                    width: cursor.width, height: cursor.height
                                ),
                                bounds: proxy.size,
                                fontSizePoints: fontSizePoints
                            )
                        }
                    }
                }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: windowTakesKeys)
        .coordinateSpace(name: Self.space)
        .onAppear { bind() }
        .onChange(of: conversation) { bind() }
        .onChange(of: acceptsDrops) { bind() }
        .onChange(of: agent) { bind() }
        .onChange(of: ObjectIdentifier(surface)) { bind() }
    }

    private func bind() {
        session?.pastedImages.acceptsDrops = acceptsDrops
        session?.agent = agent
        session?.pastedImages.bind(conversation: conversation)
    }

    /// Measured before it is placed: where the chip goes depends on its own
    /// size, so the first pass lays it out unseen.
    private func linkChip(_ chip: LinkChip, in session: GhosttySession) -> some View {
        GeometryReader { pane in
            let measured = linkChipSize.flatMap { $0.link == chip.link ? $0.size : nil }
            let origin = measured.map {
                LinkChip.origin(
                    for: chip.anchor, chip: $0, pane: pane.size,
                    gap: ChromeMetrics.LinkChip.gap, inset: ChromeMetrics.LinkChip.inset
                )
            }
            let onOpen = {
                session.open(chip.link)
                session.linkChip.act(.open, on: chip.link, anchor: chip.anchor)
            }
            let onReveal = {
                if case .file(let url) = chip.link { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                session.linkChip.act(.second, on: chip.link, anchor: chip.anchor)
            }
            Group {
                if let number = session.pastedImages.number(for: chip.link),
                   let image = session.pastedImages.images[number] {
                    PastedImagePreview(
                        theme: theme, number: number, image: image.thumbnail,
                        limit: PastedImagePreview.limit(for: chip.anchor, in: pane.size),
                        flash: session.linkChip.flash,
                        onQuickLook: {
                            let clicked = session.linkChip.frame
                            session.linkChip.dismiss()
                            session.pastedImages.quickLook(number, from: clicked.map { .text($0) } ?? .tray)
                        },
                        onOpen: onOpen, onReveal: onReveal
                    )
                } else {
                    LinkChipView(
                        theme: theme, link: chip.link, flash: session.linkChip.flash,
                        onOpen: onOpen, onReveal: onReveal,
                        onCopy: {
                            if case .web(let url) = chip.link {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(url.absoluteString, forType: .string)
                            }
                            session.linkChip.act(.second, on: chip.link, anchor: chip.anchor)
                        }
                    )
                }
            }
            .onHover { session.linkChip.chipHover($0) }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { linkChipSize = (chip.link, $0) }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: {
                session.linkChip.frame = $0
            }
            .offset(x: origin?.x ?? 0, y: origin?.y ?? 0)
            .opacity(origin == nil ? 0 : 1)
            .id(String(describing: chip.link))
        }
    }
}

/// Hosts one `GhosttySurfaceView`, created once per surface identity
/// (`makeNSView` runs once; SwiftUI reuses it across re-renders via
/// `updateNSView`). `surface` is the type-erased `GhosttyPaneSurface`
/// `SessionViewModel` hands back from `attachPane` -- downcast here, in the
/// app layer, to reach the real `GhosttySession` FlockCore is never
/// allowed to see.
private struct GhosttySurfaceRepresentable: NSViewRepresentable {
    let surface: any GhosttyPaneSurface
    let grid: PTYSize
    let theme: Theme
    let isFocused: Bool
    let fontSizePoints: Double
    let optionAsAlt: OptionAsAlt
    var shade = SurfaceShade.none
    var rearrangeActive: Bool = false
    var rightClickMode: RightClickMode = .program
    var paneDragInProgress: Bool = false
    var isLauncherShowing: Bool = false
    var editorIsOpen: Bool = false
    var findBarFrame: CGRect?
    var onPrimaryClick: () -> Void = {}
    var menuProvider: () -> NSMenu? = { nil }
    var linkFolder: () -> String? = { nil }
    var onBodyDragBegan: (CGPoint) -> Void = { _ in }

    final class Coordinator {
        var lastAppliedThemeID: String?
        var lastAppliedFontSize: Double?
        var lastAppliedOptionAsAlt: OptionAsAlt?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// Returns the session's EXISTING view when it already has one -- a
    /// pane re-hosted after a park, whose surface (and view) survived the
    /// tab switch that took it off screen -- rather than creating a second
    /// one. SwiftUI then re-parents the same `NSView` instance into the new
    /// hierarchy; `viewDidMoveToWindow` (already idempotent) re-syncs it.
    ///
    /// A fresh `Coordinator` accompanies this call (SwiftUI made a brand new
    /// `GhosttySurfaceRepresentable` identity for the reappearing tab), so
    /// its `lastApplied*` start `nil` regardless of branch -- unconditionally
    /// stamping them to the CURRENT `theme`/`fontSizePoints` here would tell
    /// `updateNSView` "already applied" even when the re-hosted session's own
    /// last-applied appearance (`session.configuration`, kept current by
    /// every `updateAppearance` call) is stale from before the park -- a
    /// theme or font-size change made on another tab while this pane was
    /// parked would then never repaint it. So each branch compares
    /// against the session's OWN record and applies immediately when it
    /// differs, before ever touching the coordinator. A fresh session does
    /// the same: the factory made it at the panes' size, and the rt modal's
    /// pane renders at its own.
    func makeNSView(context: Context) -> NSView {
        guard let handle = surface as? GhosttySessionSurfaceHandle else {
            // Only reachable if `SessionViewModel`'s injected factory is
            // something other than `GhosttyControlSurfaceFactory` (a test
            // double, say) -- production always gets the real handle back.
            return PlaceholderGhosttyHostView(background: theme.terminalGround)
        }
        let session = handle.session
        handle.installLinkFolder(linkFolder)
        session.setExpectedGrid(cols: grid.cols, rows: grid.rows)
        if let existingView = session.view {
            // unparked here, synchronously, rather than waiting for
            // `SessionViewModel.attachPane`'s own chained `existing.unpark()`
            // to run -- that call is queued behind `paneWork` and can settle
            // AFTER this view is already back in the window, which would let
            // one `ghostty_surface_draw` land while the surface still
            // believes it is occluded (`GhosttySurfaceView.layout()` ->
            // `requestRender()` fires from `viewDidMoveToWindow` before the
            // chained unpark ever runs). Idempotent, so calling it again
            // once the chained one does run is a harmless no-op.
            handle.unpark()
            applyAppearanceIfStale(to: session, context: context)
            existingView.wantsFocus = isFocused
            existingView.shade = shade
            existingView.rearrangeActive = rearrangeActive
            existingView.rightClickMode = rightClickMode
            existingView.paneDragInProgress = paneDragInProgress
            existingView.isLauncherShowing = isLauncherShowing
            existingView.editorIsOpen = editorIsOpen
            existingView.findBarFrame = findBarFrame
            existingView.onPrimaryClick = onPrimaryClick
            existingView.paneMenuProvider = menuProvider
            existingView.onBodyDragBegan = onBodyDragBegan
            return existingView
        }
        applyAppearanceIfStale(to: session, context: context)
        let view = GhosttySurfaceView(session: session)
        view.wantsFocus = isFocused
        view.shade = shade
        view.rearrangeActive = rearrangeActive
        view.rightClickMode = rightClickMode
        view.paneDragInProgress = paneDragInProgress
        view.isLauncherShowing = isLauncherShowing
        view.editorIsOpen = editorIsOpen
        view.findBarFrame = findBarFrame
        view.onPrimaryClick = onPrimaryClick
        view.paneMenuProvider = menuProvider
        view.onBodyDragBegan = onBodyDragBegan
        return view
    }

    private func applyAppearanceIfStale(to session: GhosttySession, context: Context) {
        let incomingColors = theme.ghosttyThemeColors()
        if session.configuration.themeColors != incomingColors
            || session.configuration.fontSizePoints != fontSizePoints
            || session.configuration.optionAsAlt != optionAsAlt {
            session.updateAppearance(incomingColors, fontSizePoints: fontSizePoints, optionAsAlt: optionAsAlt)
        }
        context.coordinator.lastAppliedThemeID = theme.id
        context.coordinator.lastAppliedFontSize = fontSizePoints
        context.coordinator.lastAppliedOptionAsAlt = optionAsAlt
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let ghosttyView = nsView as? GhosttySurfaceView else { return }
        (surface as? GhosttySessionSurfaceHandle)?.installLinkFolder(linkFolder)
        ghosttyView.session.setExpectedGrid(cols: grid.cols, rows: grid.rows)
        if context.coordinator.lastAppliedThemeID != theme.id
            || context.coordinator.lastAppliedFontSize != fontSizePoints
            || context.coordinator.lastAppliedOptionAsAlt != optionAsAlt {
            context.coordinator.lastAppliedThemeID = theme.id
            context.coordinator.lastAppliedFontSize = fontSizePoints
            context.coordinator.lastAppliedOptionAsAlt = optionAsAlt
            ghosttyView.session.updateAppearance(
                theme.ghosttyThemeColors(), fontSizePoints: fontSizePoints, optionAsAlt: optionAsAlt
            )
        }
        ghosttyView.wantsFocus = isFocused
        ghosttyView.shade = shade
        ghosttyView.rearrangeActive = rearrangeActive
        ghosttyView.rightClickMode = rightClickMode
        ghosttyView.paneDragInProgress = paneDragInProgress
        ghosttyView.isLauncherShowing = isLauncherShowing
        // Set before the claim below reads it, never after: the whole point
        // of the flag is to be current at the instant that claim is decided.
        ghosttyView.editorIsOpen = editorIsOpen
        ghosttyView.findBarFrame = findBarFrame
        ghosttyView.onPrimaryClick = onPrimaryClick
        // Rebuilt every `updateNSView` (never applied only once at
        // `makeNSView`): the closure itself is stable in shape but must read
        // the CURRENT view model/pane, since `paneMenuProvider` is only ever
        // called later, at the moment of a real right-click.
        ghosttyView.paneMenuProvider = menuProvider
        // Rebuilt every pass for the same reason as the menu provider: the
        // closure has to read the CURRENT pane frame when a drag actually
        // starts, not the one this view was first made with.
        ghosttyView.onBodyDragBegan = onBodyDragBegan
        // Mirrors real AppKit first-responder status: becoming the
        // resolved-focused pane grabs real AppKit key focus immediately, with
        // no extra click needed first, and an editor opening over it is
        // handed that focus back. The PRIMARY pass is
        // `GhosttySurfaceView.viewDidMoveToWindow` (the point `window` is
        // guaranteed non-nil); this is the follow-up for every later flip
        // while the view already has one.
        //
        // This pass runs far more often than a focus change does -- every
        // pane cell re-renders whenever ANY pane's record moves, and whenever
        // an inline editor opens, since they all read `renameTarget` -- so
        // which of those passes does anything is `TerminalFocusClaim`'s to
        // decide, never this call site's.
        ghosttyView.syncFocusClaim()
    }
}

/// What a ghostty pane shows before its surface exists (a nil `handle`
/// downcast only, per `GhosttySurfaceRepresentable.makeNSView`'s comment) --
/// just the theme's terminal ground, the same placeholder color
/// `GhosttySurfaceView` itself paints while its own surface is still nil.
private final class PlaceholderGhosttyHostView: NSView {
    init(background: SwiftUI.Color) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(background).cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}
