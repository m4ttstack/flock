import AppKit
import FlockCore
import SwiftUI

/// The rearrange-mode hover lift: a shadow cast behind the pane's own box,
/// and nothing else.
///
/// It may not be a transform. A cell's laid-out frame is the same rect
/// `CanvasGeometry` publishes for drop hit-testing, so a scale would draw the
/// pane somewhere the drop resolver never looks and the pointer would land
/// against a box the user cannot see. A transform over the cell also pulls the
/// pane's AppKit terminal surface through an offscreen pass, which a
/// Metal-backed surface does not survive intact.
struct PaneHoverLift: ViewModifier {
    /// Behind `content`, so the shadow falls outside the box's own clip while
    /// the caster itself stays hidden under an opaque pane.
    let fill: Color
    let active: Bool
    var cornerRadii = RectangleCornerRadii(
        topLeading: PaneChrome.cornerRadius, bottomLeading: PaneChrome.cornerRadius,
        bottomTrailing: PaneChrome.cornerRadius, topTrailing: PaneChrome.cornerRadius
    )

    static let shadowRadius: CGFloat = 16
    static let shadowOpacity: Double = 0.5
    static let shadowOffset: CGFloat = 5

    func body(content: Content) -> some View {
        content.background {
            UnevenRoundedRectangle(cornerRadii: cornerRadii)
                .fill(fill)
                .shadow(
                    color: .black.opacity(active ? Self.shadowOpacity : 0),
                    radius: active ? Self.shadowRadius : 0,
                    y: active ? Self.shadowOffset : 0
                )
        }
    }
}

/// Where a `PaneCellView` is drawn. `.solo` is `PaneCanvas`'s solo mode: the
/// cell never moves herdr's focus.
enum PaneCellRole {
    case canvas, solo
}

private struct PaneCellRoleKey: EnvironmentKey {
    static let defaultValue = PaneCellRole.canvas
}

extension EnvironmentValues {
    var paneCellRole: PaneCellRole {
        get { self[PaneCellRoleKey.self] }
        set { self[PaneCellRoleKey.self] = newValue }
    }
}

private struct PaneLayoutStyleKey: EnvironmentKey {
    static let defaultValue = PaneLayoutStyle.standard
}

extension EnvironmentValues {
    /// The layout this cell's canvas actually draws, which can differ from
    /// the chosen one (see `PaneLayoutStyle.effective`).
    var paneLayoutStyle: PaneLayoutStyle {
        get { self[PaneLayoutStyleKey.self] }
        set { self[PaneLayoutStyleKey.self] = newValue }
    }
}

private struct PaneCornerRadiiKey: EnvironmentKey {
    static let defaultValue = RectangleCornerRadii(
        topLeading: PaneChrome.cornerRadius, bottomLeading: PaneChrome.cornerRadius,
        bottomTrailing: PaneChrome.cornerRadius, topTrailing: PaneChrome.cornerRadius
    )
}

extension EnvironmentValues {
    /// False while the window is not key: typing would go elsewhere.
    @Entry var windowTakesKeys = true

    var paneCornerRadii: RectangleCornerRadii {
        get { self[PaneCornerRadiiKey.self] }
        set { self[PaneCornerRadiiKey.self] = newValue }
    }
}

/// A single pane cell: a bordered box with the pane's title in its top
/// chrome, over its one ghostty surface once `SessionViewModel` hands one
/// back. Every pane the canvas renders is a visible pane of the selected tab,
/// so it attaches on first visibility per the standing attach policy, and the
/// attach badge covers that whole wait. The status card (glyph/cwd) is
/// only for an app with no ghostty host.
struct PaneCellView: View {

    let theme: Theme
    let viewModel: SessionViewModel
    let pane: PaneRecord
    let isFocused: Bool
    /// This pane is the one herdr's zoom is holding open on its tab, so it is
    /// filling the canvas alone (`CanvasComposition`). The badge is what says
    /// the tab still has other panes behind this one.
    let isZoomed: Bool
    let lastLine: String?
    /// The whole-cell grid this pane's own box holds, which `surfaceSize`
    /// lays the surface out at. herdr hears it only through the PTY.
    let grid: PTYSize
    /// Exactly `grid.cols x grid.rows` cells: the surface's frame, top-left in
    /// the box's content area, any remainder left as ground.
    let surfaceSize: CGSize
    /// The Terminal Text size every pane shares.
    let fontSizePoints: Double
    /// `PaneCanvas`'s own window is mid live-resize. It freezes this pane's
    /// surface exactly as a divider drag does; see `frozenTerminalSize`.
    let windowIsResizing: Bool
    /// The canvas's row-aware answer (`PaneChrome.compactPanes`); a cell
    /// drawn on its own falls back to its pane's own.
    let compactHeader: Bool?

    @Environment(ToastCenter.self) private var toastCenter
    @Environment(RearrangeMode.self) private var rearrangeMode
    @Environment(DragCoordinator.self) private var drag
    @Environment(ChatStore.self) private var chatStore
    @Environment(OptionAsAltStore.self) private var optionAsAltStore
    @Environment(DividerDragCoordinator.self) private var dividerDrag
    @Environment(CommandPaletteState.self) private var commandPalette
    @Environment(\.paneCellRole) private var role
    @Environment(\.paneLayoutStyle) private var layoutStyle
    @Environment(\.paneCornerRadii) private var cornerRadii
    @Environment(\.windowTakesKeys) private var windowTakesKeys
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(WorkspaceIdentityStore.self) private var identity: WorkspaceIdentityStore?
    @Environment(BoardStore.self) private var board: BoardStore?
    @Environment(PaneAppearanceStore.self) private var appearance: PaneAppearanceStore?
    @State private var ghosttySurface: (any GhosttyPaneSurface)?
    @State private var isHoveringWhileRearranging = false
    @State private var isChatPopoverPresented = false
    @State private var chatPopoverClosedAt: Date?
    @State private var isChatChipHovered = false
    /// Read once by `chatPopover`'s own `initialFeature`: nil for an
    /// ordinary click (always the status root), set only by the Chat menu's
    /// `onChange` below, and cleared alongside every open so a later plain
    /// click never inherits a stale route from an earlier shortcut.
    @State private var pendingPopoverFeature: ChatPopoverFeature?
    @State private var isRtPopoverPresented = false
    @State private var rtPopoverClosedAt: Date?
    /// The terminal body's frame in the drag space: what turns the body's own
    /// top-left point (AppKit) into a drag-space one.
    @State private var bodyFrame: CGRect = .zero

    /// When the attach badge actually appeared for the surface's CURRENT wait
    /// -- reset whenever `hasFirstFrame` drops back to false, since a
    /// hold-lost reattach is a fresh wait, not a continuation of the last one.
    ///
    /// `nil` means the badge is not up: either the surface was warm and never
    /// waited at all, or it is waiting but has not yet been waiting long
    /// enough to be worth saying so (`PaneLoaderPolicy.appearDelay`). Most
    /// attaches finish inside that window and never set this.
    @State private var loaderShownAt: ContinuousClock.Instant?
    @State private var loaderDismissed = false
    @State private var loaderDismissTask: Task<Void, Never>?
    /// The delay before the badge is allowed to appear. Held so a first frame
    /// arriving inside the window can cancel it, which is what keeps a fast
    /// attach silent.
    @State private var loaderArmTask: Task<Void, Never>?

    /// The terminal's size at the instant a resize gesture started -- a
    /// divider drag or the window's own edge -- held for that gesture's whole
    /// life so the surface is never resized while it is moving.
    ///
    /// Resizing is what makes a drag flash. A surface narrowed by even one
    /// column DISCARDS everything past the new width -- ghostty's own
    /// `Screen: resize (no reflow) less cols` test has "1ABCD" become "1ABC" --
    /// and herdr paints these panes as absolutely positioned lines, not a
    /// wrapped stream that could be reflowed back. So every step of a drag
    /// destroys the right of every line and leaves the pane bare until herdr's
    /// next full frame lands a round trip later. Thirty steps, thirty flashes.
    ///
    /// Frozen, the surface keeps its content and the pane box simply clips it.
    /// The one real resize happens when the gesture is over. herdr's own
    /// terminal never has this problem because dragging ITS divider repaints a
    /// fixed grid and resizes no terminal at all.
    @State private var frozenTerminalSize: CGSize?

    /// The two gestures that resize a pane's box continuously, either of which
    /// holds the surface at `frozenTerminalSize` for as long as it runs. The
    /// thaw is the fall to false, so a window resize begun during a divider
    /// drag's commit keeps the hold rather than handing the surface two
    /// resizes.
    ///
    /// A divider's own half stays true through its commit as well as its drag:
    /// `isDragging` holds until herdr has taken the new ratio, so the surface
    /// resizes once, against the layout that actually won, rather than once on
    /// release and again when the answer comes back.
    private var holdsTerminalSize: Bool {
        dividerDrag.isDragging || windowIsResizing
    }

    /// Seeds `ghosttySurface` from the pool synchronously, at construction --
    /// a warm (parked) pane's surface is already there, so it never starts
    /// an attach wait even for one frame while `.task(id:)` catches up. A
    /// cold pane's pool lookup is `nil`, same as the implicit default the
    /// synthesized init would have given it, so this changes nothing for
    /// that case.
    init(
        theme: Theme, viewModel: SessionViewModel, pane: PaneRecord, isFocused: Bool, isZoomed: Bool,
        lastLine: String?, grid: PTYSize, surfaceSize: CGSize, fontSizePoints: Double,
        windowIsResizing: Bool = false, compactHeader: Bool? = nil
    ) {
        self.theme = theme
        self.viewModel = viewModel
        self.pane = pane
        self.isFocused = isFocused
        self.isZoomed = isZoomed
        self.lastLine = lastLine
        self.grid = grid
        self.surfaceSize = surfaceSize
        self.fontSizePoints = fontSizePoints
        self.windowIsResizing = windowIsResizing
        self.compactHeader = compactHeader
        _ghosttySurface = State(initialValue: viewModel.ghosttySurface(for: pane.paneID))
    }

    /// `ToastCenter.current` narrowed to this pane; every other pane's cell
    /// narrows the same single slot to `nil`, so only the one pane a copy
    /// happened in ever shows the whisper.
    private var ownToast: ToastCenter.Toast? {
        guard let toast = toastCenter.current, toast.paneID == pane.paneID else { return nil }
        return toast
    }

    var body: some View {
        // Read here, unconditionally, and not only where it is used: the two
        // places below that consult an editor both sit behind a `&&` or a
        // ternary that Swift can skip, and a body that skips the read is a
        // body the editor's own opening never invalidates. That is what
        // decides whether this cell's surface hears about an editor at all
        // (`editorIsOpen`), and whether it takes the keyboard back when one
        // closes.
        //
        // On SCREEN, not merely open: a target outlives its view whenever
        // herdr's focus moves to another workspace or tab, and yielding to a
        // view nobody draws would leave the keyboard with nobody at all.
        let paletteIsOpen = commandPalette.isOpen
        let editorIsOpen = viewModel.renameEditorIsOnScreen || paletteIsOpen
        return cell(editorIsOpen: editorIsOpen)
            // The origin stays put and fades while its ghost is out, so the
            // drop target is read against the layout the drag started from.
            .opacity(drag.isDragging(pane: pane.paneID) ? DragVisuals.originOpacity : 1)
            .animation(.easeOut(duration: 0.12), value: drag.isDragging(pane: pane.paneID))
            // The Chat menu's own route into a specific pane's popover,
            // mirroring how a rename shortcut opens the rename editor rather
            // than a local click: consumed once so requesting this same
            // pane again later still reads as a change. The requested
            // feature rides along to `chatPopover`'s own `initialFeature`,
            // so a shortcut lands on the view it names rather than the root.
            .onChange(of: chatStore.requestedPopover) { _, requested in
                guard requested?.pane == pane.paneID else { return }
                pendingPopoverFeature = requested?.feature
                isChatPopoverPresented = true
                chatStore.clearPopoverRequest()
            }
    }

    private func cell(editorIsOpen: Bool) -> some View {
        box(editorIsOpen: editorIsOpen)
            // An agent arriving grows the header from compact to full, and
            // leaving shrinks it back, rather than jumping.
            .animation(focusFade, value: isCompact)
            .overlay(alignment: .topLeading) { title.opacity(headerOpacity).animation(focusFade, value: showsFocus) }
            .overlay(alignment: .topTrailing) { legendControls.opacity(headerOpacity).animation(focusFade, value: showsFocus) }
            // Last, so a long title running under it never takes its press.
            .overlay(alignment: .top) { if role == .canvas { grip.opacity(headerOpacity) } }
            // While rearranging a drag starts from ANY point on the pane,
            // gutters and sub-cell remainder included, which no subview of the
            // cell covers. Arming this as well as the body's own AppKit path
            // cannot start two drags: both call `beginIfIdle` and
            // `DragGestureMachine` starts a drag from `.idle` only.
            .contentShape(Rectangle())
            .simultaneousGesture(paneDrag, including: role == .canvas && rearrangeMode.active && !isRenaming ? .all : .subviews)
        // Keyed on the pane and its surface generation, never on the grid or
        // focus: the pane keeps one surface until its bridge ends, and only
        // then gets a fresh one. Every box change resizes the surface
        // through its frame, so nothing here ever restarts the attach.
        // `attachPane` is chained through the view model's own `paneWork`, so
        // this body always reads back the single surface for this pane
        // whatever else was queued.
        .task(id: SurfaceAttachKey(pane: pane.paneID, generation: viewModel.surfaceGeneration(for: pane.paneID))) {
            ghosttySurface = await viewModel.attachPane(pane.paneID)
        }
        // Keyed on availability rather than the pane: this cancels and
        // restarts the moment `isAvailable` flips from false to true, which
        // is the ONLY other time this pane's status can newly become
        // fetchable. The guard is what keeps a machine without chat from
        // spawning anything on every launch (`isAvailable` starts false, so
        // the very first run of this task is a no-op there).
        .task(id: chatStore.isAvailable) {
            guard chatStore.isAvailable else { return }
            await chatStore.refreshStatus(for: pane.paneID)
        }
        .onChange(of: pane.agent) { previous, agent in
            guard ChatAutoSignIn.shouldFollow(previousAgent: previous, agent: agent) else { return }
            let paneID = pane.paneID
            let folder = pane.foregroundCwd ?? pane.cwd
            Task { await chatStore.followAutoSignIn(paneID, folder: folder) }
        }
        .onDisappear {
            Task { await viewModel.detachPane(pane.paneID) }
            loaderDismissTask?.cancel()
            loaderArmTask?.cancel()
        }
    }

    // MARK: - Dragging this pane

    /// The pane's own laid-out size, which the ghost is a scaled copy of.
    /// Read from the canvas geometry the drag layer already holds; the body
    /// frame is the fallback before the canvas has published one.
    private var paneGhost: DragCoordinator.Ghost {
        DragCoordinator.Ghost(
            title: viewModel.model.map { PaneNaming.name(pane: pane, model: $0, oneTitle: viewModel.oneTitle) } ?? pane.displayTitle,
            symbol: "macwindow",
            originSize: drag.canvas.paneFrames[pane.paneID]?.size ?? bodyFrame.size
        )
    }

    /// The only at-rest drag handle: a grip at the top middle of the title
    /// row. Rearrange mode drags from anywhere on the pane instead.
    private var grip: some View {
        PaneGrip(theme: theme, dragInFlight: drag.isPaneDragInFlight)
            .padding(.top, PaneChrome.titleRowTop(compact: isCompact))
            .gesture(paneDrag, including: isRenaming ? .subviews : .all)
            .onTapGesture { focusFromChrome() }
            .accessibilityIdentifier("flock.pane.grip.\(pane.paneID.rawValue)")
    }

    /// Starts a pane drag and nothing else: `DragCoordinator` drives it from
    /// there, so this view being torn down mid-drag (a spring-load reveal
    /// swapping the canvas out) cannot strand the gesture.
    ///
    /// `startLocation` is the PRESS point, not the current one, which is what
    /// makes this arm agree with the AppKit path: both hand over where the
    /// press landed, so the ghost and the cancel spring-back are the same
    /// whichever of them got there first.
    private var paneDrag: some Gesture {
        DragGesture(minimumDistance: DragThreshold.movement, coordinateSpace: .named(DragSpace.name))
            .onChanged { value in
                drag.beginIfIdle(.pane(pane.paneID), ghost: paneGhost, at: value.startLocation)
            }
    }

    /// The AppKit half: the body reports the PRESS point in its own top-left
    /// space, and this is the single place that becomes a drag-space point.
    private func handleBodyDragBegan(_ point: CGPoint) {
        guard role == .canvas else { return }
        drag.beginIfIdle(
            .pane(pane.paneID), ghost: paneGhost,
            at: CGPoint(x: bodyFrame.minX + point.x, y: bodyFrame.minY + point.y)
        )
    }

    /// Rows for both the card-mode SwiftUI `.contextMenu` and the ghostty
    /// branch's real `NSMenu` (`PaneMenuBuilder`) -- the same rows, so the
    /// two can never drift.
    private var paneMenuEntries: [PaneMenuEntry] {
        guard let model = viewModel.model else { return [] }
        return PaneMenuModel.entries(
            for: pane.paneID, model: model, focusedPane: viewModel.resolvedFocusedPaneID, solo: role == .solo,
            oneTitle: viewModel.oneTitle, sections: menuSections
        )
    }

    /// The rail as drawn, so "Move to..." lists workspaces in its order and
    /// under its names.
    private var menuSections: RailSections? {
        viewModel.railSections(board: board?.names)
    }

    /// The bordered terminal box. The content is pinned to exactly the
    /// surface's cols x rows cells, top-left in the box's content area (the
    /// box itself fills the frame the canvas laid out, so the sub-cell
    /// remainder is plain ground).
    private func box(editorIsOpen: Bool) -> some View {
        content(editorIsOpen: editorIsOpen)
            // `.bottomLeading`, not the default centre, and it is the anchor
            // for BOTH axes while a resize gesture holds the surface frozen at
            // a size that differs from this frame. A centred overflow clips all
            // four edges at once; this picks which edge loses on each axis, and
            // both choices follow what a terminal puts where.
            //
            // Leading, so a narrowing clip eats the far END of the lines and
            // never the start the user is reading. Bottom, so a shortening
            // clip eats the OLDEST lines off the top and leaves the newest
            // ones, which are the ones being watched, against the edge.
            .frame(width: surfaceSize.width, height: surfaceSize.height, alignment: .bottomLeading)
            // The box's own clip holds the header too, so without this a
            // frozen surface taller than its slot rises under the header.
            // Only while frozen: at rest the launcher strip runs past these
            // edges. An inset rather than a conditional modifier keeps the
            // surface's view identity.
            .clipShape(Rectangle().inset(by: frozenTerminalSize == nil ? -ChromeMetrics.Pane.unclippedReach : 0))
            // The rows a box cannot fill whole are split above and below the
            // surface, so no dead strip collects at the bottom.
            .modifier(RowRemainderSplit(surfaceHeight: surfaceSize.height))
            .padding(contentInsets)
            // The header band has no AppKit view to take a click. Nor has the
            // surface while the launcher shows: it claims no point at all
            // (`GhosttySurfaceView.hitTest`), which also removes ITS own
            // click-to-focus. Everywhere else an ordinary live pane keeps
            // going through the AppKit path. On the box, not the surface, so
            // it answers across the strip, which runs past the surface's
            // edges. Checked fresh per tap, not cached: the launcher can hide
            // (a keystroke, real output) between this view updating and the
            // next click landing.
            .contentShape(Rectangle())
            .onTapGesture { location in
                guard location.y < contentInsets.top || viewModel.isLauncherShowing(pane.paneID) else { return }
                focusFromChrome()
            }
            .background(theme.pane)
            .overlay(alignment: .top) {
                PaneStatusLine(
                    theme: theme, lineTop: PaneChrome.statusLineTop(compact: isCompact),
                    status: DevStatusOverride.shared.status(for: pane), style: appearance?.statusLine ?? .standard,
                    backgroundWork: DevStatusOverride.shared.backgroundWork(
                        real: ShownStatus.of(pane, backgroundWork: viewModel.backgroundWork).backgroundWork
                    )
                )
                    .opacity(statusLineOpacity)
            }
            // On the box, not the surface: a surface holds whole cells, so it
            // can stop short of the pane's edge by part of a row.
            .overlay(alignment: .bottom) { launcherStrip }
            .overlay { focusWash.animation(.easeOut(duration: ChromeMetrics.Pane.Focus.transitionDuration), value: showsFocus) }
            .clipShape(boxShape)
            // The track spans the content area, so the two paddings are the
            // box's own (asymmetric) content insets: a symmetric one would
            // leave the thumb unable to reach the last row.
            .overlay(alignment: .trailing) {
                PaneScrollIndicator(theme: theme, scroll: pane.scroll)
                    .padding(.top, contentInsets.top)
                    .padding(.bottom, contentInsets.bottom)
                    .padding(.trailing, ChromeMetrics.Pane.scrollIndicatorInset)
            }
            .overlay {
                if rearrangeMode.active {
                    rearrangePaint
                }
            }
            .overlay {
                if let border {
                    boxShape.strokeBorder(border.color, lineWidth: border.width)
                }
            }
            .modifier(PaneHoverLift(
                fill: theme.pane, active: rearrangeMode.active && isHoveringWhileRearranging, cornerRadii: cornerRadii
            ))
            .onHover { isHoveringWhileRearranging = $0 }
            .animation(.easeOut(duration: 0.12), value: rearrangeMode.active)
            .animation(.easeOut(duration: 0.12), value: isHoveringWhileRearranging)
    }

    /// Must agree exactly with what the canvas subtracts from the box before
    /// deriving the whole-cell grid (`PaneChrome.size(flush:)`), so the
    /// chrome never eats a terminal cell.
    private var contentInsets: EdgeInsets {
        let flush = PaneChrome.isFlush(agent: pane.agent)
        let side = PaneChrome.horizontalPadding(flush: flush)
        return EdgeInsets(
            top: PaneChrome.contentTop(compact: isCompact), leading: side, bottom: PaneChrome.bottomPadding(flush: flush), trailing: side
        )
    }

    private var isCompact: Bool { compactHeader ?? PaneChrome.isCompact(agent: pane.agent) }

    /// The focused pane looks focused only while its window takes the
    /// keystrokes, so a Flock sitting behind another app shows no pane ready
    /// for typing.
    private var showsFocus: Bool { isFocused && windowTakesKeys }

    private var focusFade: Animation { .easeOut(duration: ChromeMetrics.Pane.Focus.transitionDuration) }

    private var dimness: Double { appearance?.dimness ?? PaneAppearanceStore.standardDimness }

    private var focusStyle: PaneFocusStyle { appearance?.focusStyle ?? .standard }

    private var isEdgeToEdge: Bool { layoutStyle == .edgeToEdge }

    private var boxShape: UnevenRoundedRectangle { UnevenRoundedRectangle(cornerRadii: cornerRadii) }

    /// Edge to edge, the canvas draws the line between panes, so a pane only
    /// strokes its own edge to say it has focus.
    private var border: (color: Color, width: CGFloat)? {
        if rearrangeMode.active {
            return (theme.accent, isFocused ? ChromeMetrics.selectionOutlineWidth : ChromeMetrics.ruleWidth)
        }
        switch focusStyle {
        case .brighterBorder:
            if showsFocus { return (theme.hairFocus, ChromeMetrics.ruleWidth) }
            return isEdgeToEdge ? nil : (theme.hair, ChromeMetrics.ruleWidth)
        case .dimOthers, .drainColour, .quietChrome:
            return isEdgeToEdge ? nil : (theme.hair, ChromeMetrics.ruleWidth)
        case .lift:
            return nil
        }
    }

    /// The header draws over the box, outside the dim scrim, so it fades by
    /// the scrim's own amount to match.
    /// Dim others and drain colour shade the whole box, line included;
    /// quiet chrome leaves the box alone and fades the line here instead.
    private var statusLineOpacity: Double {
        guard !rearrangeMode.active, !showsFocus, focusStyle == .quietChrome else { return 1 }
        return ChromeMetrics.Pane.Focus.chromeFadeOpacity
    }

    private var headerOpacity: Double {
        guard !rearrangeMode.active, !showsFocus else { return 1 }
        switch focusStyle {
        case .quietChrome: return ChromeMetrics.Pane.Focus.chromeFadeOpacity
        // The header draws above the box's veil, so it fades by the veil's
        // own amount to match.
        case .dimOthers, .drainColour: return 1 - surfaceShade.veil
        case .brighterBorder, .lift: return 1
        }
    }

    /// What an unfocused pane's terminal is shaded by: both styles pull it
    /// toward its own ground, which lowers contrast where black would only
    /// darken; drain colour also drains some colour.
    private var surfaceShade: SurfaceShade {
        guard !rearrangeMode.active, !showsFocus else { return .none }
        let ground = NSColor(theme.pane).cgColor
        switch focusStyle {
        case .dimOthers: return SurfaceShade(drain: 0, veil: dimness, ground: ground)
        case .drainColour:
            let drain = appearance?.desaturation ?? PaneAppearanceStore.standardDesaturation
            return SurfaceShade(drain: drain, veil: dimness, ground: ground)
        case .brighterBorder, .quietChrome, .lift: return .none
        }
    }

    /// The same ground over the rest of the box (the status line and wash in
    /// the header), with a hole where the surface shades itself, so nothing
    /// is veiled twice.
    private var chromeVeil: some View {
        let box = CGRect(origin: .zero, size: surfaceSize)
        return GeometryReader { proxy in
            Path { path in
                path.addRect(CGRect(origin: .zero, size: proxy.size))
                let available = proxy.size.height - contentInsets.top - contentInsets.bottom
                let split = RowRemainderSplit.offset(available: available, surfaceHeight: surfaceSize.height)
                path.addRect(box.offsetBy(dx: contentInsets.leading, dy: contentInsets.top + split))
            }
            .fill(theme.pane.opacity(surfaceShade.veil), style: FillStyle(eoFill: true))
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var focusWash: some View {
        if !rearrangeMode.active {
            switch focusStyle {
            // Drawn focused or not, at no strength when focused, so its fade
            // runs both ways.
            case .dimOthers, .drainColour:
                chromeVeil
            case .lift where showsFocus:
                theme.textStrong.opacity(ChromeMetrics.Pane.Focus.liftWashOpacity).allowsHitTesting(false)
            default:
                EmptyView()
            }
        }
    }


    /// Rearrange mode's repaint, per the spec's "Grabbing a pane" bullet:
    /// terminal content dims under a scrim and a centered grip glyph appears.
    /// `allowsHitTesting(false)` so the scrim never steals the click a drag
    /// gesture needs from anywhere on the pane.
    private var rearrangePaint: some View {
        ZStack {
            theme.accent.opacity(DragVisuals.rearrangeScrimOpacity)
            Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                .font(ChromeType.rearrangeSymbol)
                .foregroundStyle(theme.accent)
        }
        .allowsHitTesting(false)
    }

    /// What the one rename editor is open on when this title row draws it:
    /// this pane, or the tab standing for it. In the main window the tab
    /// strip draws a tab's editor; the focused view has no strip.
    private var editorTarget: RenameTarget? {
        let own = viewModel.renameTarget(for: .pane(pane.paneID))
        guard viewModel.renameTarget == own else { return nil }
        if case .tab = own, role != .solo { return nil }
        return own
    }

    private var isRenaming: Bool { editorTarget != nil }

    /// nil while the tab's title stands for this pane's (`PaneNaming`).
    private var shownTitle: String? {
        guard let model = viewModel.model else { return pane.displayTitle }
        return PaneNaming.shownTitle(pane: pane, model: model, oneTitle: viewModel.oneTitle)
    }

    @ViewBuilder
    private var title: some View {
        if let editorTarget {
            InlineRenameField(
                theme: theme, font: ChromeType.paneTitle,
                initialText: viewModel.renameText(for: editorTarget),
                accessibilityIdentifier: "flock.pane.rename.\(pane.paneID.rawValue)",
                onCommit: { text in Task { await viewModel.commitRename(text, for: editorTarget) } },
                onCancel: { viewModel.cancelRename() }
            )
            .frame(width: ChromeMetrics.Rename.paneWidth, height: PaneChrome.titleRowHeight)
            .padding(.top, PaneChrome.titleRowTop(compact: isCompact))
            .padding(.leading, PaneChrome.horizontalPadding)
        } else {
            HStack(spacing: ChromeMetrics.PaneBar.leadingGap) {
                if role == .canvas {
                    PaneCloseButton(theme: theme, paneID: pane.paneID) {
                        Task { await viewModel.closePane(pane.paneID) }
                    }
                }
                if showsWindowButton { windowButton }
                titleLabel
            }
            .frame(height: ChromeMetrics.PaneBar.rowHeight)
            .padding(.top, PaneChrome.titleRowTop(compact: isCompact))
            .padding(.leading, PaneChrome.horizontalPadding)
        }
    }

    /// A hidden title keeps its place and its clicks, so nothing beside it moves.
    /// With no title of its own (the tab's stands for it), the row says
    /// where the pane is instead: its checkout and branch, as Overview's
    /// cards do, read from the files the repository keeps on disk.
    private var titleLabel: some View {
        let shown = shownTitle
        return Text(shown ?? viewModel.repoBranches.repoBranch(for: pane.foregroundCwd ?? pane.cwd).text)
            .font(shown == nil ? ChromeType.paneTitlePlace : ChromeType.paneTitle)
            // A shell's own prompt already says where it is, so its compact
            // header leaves the place out rather than repeat it.
            .foregroundStyle(shown == nil ? (isCompact ? Color.clear : theme.textLabel) : showsFocus ? theme.textStrong : theme.textDim)
            .lineLimit(1)
            .frame(height: ChromeMetrics.PaneBar.rowHeight)
            .contentShape(Rectangle())
        // ONE tap gesture, which is what keeps a plain click instant: a
        // `count: 2` sibling for the rename would make this one wait out the
        // system's double-click interval before it could fire at all
        // (`ChromeRowClick`). A right-click reads as `.ignore` and falls
        // through to the context menu below.
        .onTapGesture { handleTitleClick() }
        .modifier(swiftUIPaneMenu)
        .accessibilityIdentifier("flock.pane.title.\(pane.paneID.rawValue)")
    }

    /// Focus on the first click, the rename editor on the second. A title the
    /// user double-clicks is therefore focused on the way into the editor,
    /// which is the price of never holding a plain click back to find out
    /// whether a second one is coming.
    private func handleTitleClick() {
        switch NSEvent.chromeRowClick(NSApp.currentEvent) {
        case .select:
            focusInHerdr()
        case .beginRename:
            viewModel.beginRename(.pane(pane.paneID))
        case .ignore:
            break
        }
    }

    /// A right-click reaches a tap gesture too, and must only open a menu.
    private func focusFromChrome() {
        guard !isFocused, !NSEvent.isSecondaryButtonEvent(NSApp.currentEvent) else { return }
        focusInHerdr()
    }

    /// A solo cell already holds the keyboard, and its view must leave
    /// herdr's focus where the user left it.
    private func focusInHerdr() {
        guard role == .canvas else { return }
        Task { await viewModel.jumpToHerdr(pane: pane.paneID) }
    }

    /// The bar's trailing end: the mouse button, rt, then the chat chip, last
    /// so who is in the pane sits in the same corner whatever else it shows.
    private var legendControls: some View {
        HStack(spacing: ChromeMetrics.PaneBar.trailingGap) {
            // The pane's tools step back when it has no focus; who is in it
            // (the chat chip) stays readable.
            Group {
                if ghosttySurface?.programHasMouse == true { mouseBadge }
                rtButton
            }
            .opacity(showsFocus ? 1 : ChromeMetrics.Pane.Focus.unfocusedToolOpacity)
            if chatButtonAppearance != .absent { chatButton }
        }
        .frame(height: ChromeMetrics.PaneBar.rowHeight)
        .padding(.top, PaneChrome.titleRowTop(compact: isCompact))
        .padding(.trailing, PaneChrome.horizontalPadding)
    }

    /// Maximizing the only pane in a tab would change nothing. A solo cell
    /// shows one pane out of its tab, where herdr's zoom is not in play.
    private var showsWindowButton: Bool {
        guard role == .canvas, let model = viewModel.model else { return false }
        return model.panes.values.filter { $0.tabID == pane.tabID }.count > 1
    }

    private var windowButton: some View {
        PaneWindowButton(theme: theme, paneID: pane.paneID, isZoomed: isZoomed) {
            Task { await viewModel.toggleZoom(pane.paneID) }
        }
    }

    private var chatButtonAppearance: ChatButtonModel.Appearance {
        ChatButtonModel.appearance(
            agent: pane.agent, availability: chatStore.isAvailable, status: chatStore.status(for: pane.paneID),
            unread: chatStore.unreadCount(for: pane.paneID)
        )
    }

    /// One `.popover` wrapping the whole switch below, never one per branch:
    /// signing in flips `chatButtonAppearance` from `.signedOut` to
    /// `.signedIn`, and a modifier attached inside a branch is torn down and
    /// re-presented along with it, resetting the popover's own route.
    /// Wrapping the switch as a whole keeps the popover's host stable across
    /// that flip, since the conditional content's outer type does not change
    /// with which branch is live.
    private var chatButton: some View {
        chatButtonContent
            .anchoredPanel(isPresented: $isChatPopoverPresented) {
                chatPopover.environment(chatStore).environment(toastCenter)
            }
            .onChange(of: isChatPopoverPresented) { _, shown in
                if !shown { chatPopoverClosedAt = Date() }
            }
    }

    @ViewBuilder
    private var chatButtonContent: some View {
        switch chatButtonAppearance {
        case .absent:
            EmptyView()
        case .signedOut:
            ChatSignedOutButton(theme: theme, paneID: pane.paneID) { openChatPopover() }
        case let .signedIn(name, unread):
            Button(action: { openChatPopover() }) {
                ChatHandlePill(
                    theme: theme, name: name, handle: chatStore.status(for: pane.paneID)?.handle, unread: unread,
                    isHovered: isChatChipHovered
                )
            }
            .buttonStyle(.plain)
            .onHover { isChatChipHovered = $0 }
            .accessibilityLabel(unread > 0 ? "Chat: \(name), \(unread) unread" : "Chat: \(name)")
            .accessibilityIdentifier("flock.pane.chatButton.\(pane.paneID.rawValue)")
        }
    }

    private var chatPopover: some View {
        ChatPopover(
            theme: theme,
            status: chatStore.status(for: pane.paneID), statusError: chatStore.statusError(for: pane.paneID),
            isPresented: $isChatPopoverPresented,
            onSignIn: { Task { await chatStore.signIn(pane.paneID) } },
            onSignOut: { Task { await chatStore.signOut(pane.paneID) } },
            onOpenViewer: { openChatViewer() },
            viewerDisabledReason: chatStore.viewerDisabledReason,
            onRetry: { Task { await chatStore.refreshStatus(for: pane.paneID) } },
            initialFeature: pendingPopoverFeature,
            onJump: role == .canvas ? { paneID in Task { await viewModel.focusFromChat(pane: paneID) } } : nil,
            slackRow: chatStore.slackRow(for: pane.paneID),
            slackRepos: ChatSlackRepo.list(
                current: pane.foregroundCwd ?? pane.cwd,
                others: viewModel.model?.panes.values.map { $0.foregroundCwd ?? $0.cwd } ?? []
            ),
            slackPersona: chatStore.slackPersona,
            onStartSlackChat: { person, problem, repo in
                await chatStore.startSlackChat(pane.paneID, person: person, problem: problem, repo: repo)
            },
            onEndSlackChat: { Task { await chatStore.endSlackChat(pane.paneID) } }
        )
        // A fresh fetch on every open, on top of the launch/availability
        // fetch above: a popover left closed for a while must not show a
        // status stale enough to contradict a Retry the user is about to
        // read as current.
        .task { await chatStore.refreshStatus(for: pane.paneID) }
    }

    /// Always the status root: only the Chat menu's `onChange` above sets
    /// `pendingPopoverFeature`, so a plain click never inherits a stale one
    /// left over from an earlier shortcut.
    /// A click on the chip while the popover is open closes it on the press
    /// and would reopen it on the release; a reopen that soon after a close
    /// is that same click, so it is dropped.
    private func openChatPopover() {
        if let closed = chatPopoverClosedAt, Date().timeIntervalSince(closed) < ChromeMetrics.ChatPopover.reopenGuard {
            return
        }
        pendingPopoverFeature = nil
        isChatPopoverPresented = true
    }

    /// Fire-and-forget: the store's own toast covers a failed call, and
    /// there is nothing else here for a viewer URL to report back to.
    private func openChatViewer() {
        Task {
            guard let url = await chatStore.viewerURL(room: nil) else { return }
            NSWorkspace.shared.open(url)
        }
    }

    /// The popover sits on `RtButton` as a whole, for the chat button's
    /// reason: a flip between `.rest` and `.active` must not tear it down.
    private var rtButton: some View {
        RtButton(
            theme: theme, paneID: pane.paneID,
            appearance: viewModel.rt.buttonAppearance(linkedTo: pane.terminalID, rtInstalled: RtAvailability.installed),
            onOpenPopover: { openRtPopover() },
            onShowRunner: { showRunner() }
        )
        .anchoredPanel(isPresented: $isRtPopoverPresented) {
            rtPopover.environment(chatStore).environment(toastCenter)
        }
        .onChange(of: isRtPopoverPresented) { _, shown in
            if !shown { rtPopoverClosedAt = Date() }
        }
    }

    /// The chat popover's guard against the closing click reopening it.
    private func openRtPopover() {
        if let closed = rtPopoverClosedAt, Date().timeIntervalSince(closed) < ChromeMetrics.ChatPopover.reopenGuard {
            return
        }
        isRtPopoverPresented = true
    }

    @ViewBuilder
    private var rtPopover: some View {
        if let terminal = pane.terminalID {
            RtPopover(
                // `open` asks herdr for the foreground's folder at the click;
                // a popover cannot wait on that, so it shows herdr's last record.
                theme: theme, folder: RtPaths.tilde(pane.foregroundCwd ?? pane.cwd, home: NSHomeDirectory()),
                commands: viewModel.rt.commandRows(linkedTo: terminal),
                runs: viewModel.rt.runRows(linkedTo: terminal),
                onCommand: { kind in openRt(kind) },
                onRun: { id in showRtItem(id) }
            )
        }
    }

    /// The pane is read again at the click, so the command opens at the
    /// folder the pane is in now, not the one it was in when this cell drew.
    private func openRt(_ kind: RtKind) {
        isRtPopoverPresented = false
        let current = viewModel.fullModel?.panes[pane.paneID] ?? pane
        Task { await viewModel.rt.open(kind, from: current) }
    }

    private func showRtItem(_ id: String) {
        isRtPopoverPresented = false
        Task { await viewModel.rt.show(id) }
    }

    private func showRunner() {
        guard let terminal = pane.terminalID, let runner = viewModel.rt.runner(linkedTo: terminal) else { return }
        Task { await viewModel.rt.show(runner.id) }
    }

    /// Shown only while the program has the mouse: a plain shell's right-click
    /// is always flock's menu, so there is nothing to switch.
    private var mouseBadge: some View {
        MouseModeButton(
            theme: theme, paneID: pane.paneID, mode: viewModel.rightClicks.mode(for: pane.terminalID),
            onToggle: pane.terminalID.map { terminal in { viewModel.rightClicks.toggle(terminal) } }
        )
    }

    /// True once the badge has actually appeared, and for however much longer
    /// `PaneLoaderPolicy` holds it once the frame arrives. A surface whose
    /// attach finishes inside `appearDelay` never sets `loaderShownAt`, so
    /// this is never true for it and the pane simply appears.
    private var showsAttachLoader: Bool {
        guard loaderShownAt != nil, holdLoss == nil else { return false }
        return !hasFirstFrame || !loaderDismissed
    }

    private var holdLoss: HoldLossReason? {
        ghosttySurface?.holdLoss
    }

    /// `false` until the surface exists, so the wait the badge times starts
    /// when the cell does. Watched from the cell rather than the surface's
    /// branch because the surface mounting is not the start of the wait.
    private var hasFirstFrame: Bool {
        ghosttySurface?.hasFirstFrame ?? false
    }

    /// Reacts to both directions `hasFirstFrame` can move: forward into a real
    /// frame ends the wait, and back to false (a herdr hold lost mid-attach)
    /// starts a fresh one rather than honoring the wait already in flight --
    /// `markHoldLost`'s own doc comment is what makes this an actual,
    /// recurring transition rather than a one-shot.
    private func handleFirstFrameChange(_ hasFirstFrame: Bool) {
        if hasFirstFrame {
            // Cancelling the arm task is what makes a fast attach silent: the
            // badge was scheduled, the frame beat it, and it never appears.
            loaderArmTask?.cancel()
            loaderArmTask = nil
            guard loaderShownAt != nil else { return }
            scheduleLoaderDismissal()
        } else {
            loaderDismissTask?.cancel()
            loaderDismissTask = nil
            loaderDismissed = false
            loaderShownAt = nil
            guard viewModel.attachesSurfaces else { return }
            armLoader()
        }
    }

    /// Starts the badge's appearance timer. Nothing is shown until it fires,
    /// and it is cancelled if the frame arrives first.
    private func armLoader() {
        loaderArmTask?.cancel()
        loaderArmTask = Task {
            try? await Task.sleep(for: PaneLoaderPolicy.appearDelay, clock: .continuous)
            guard !Task.isCancelled else { return }
            loaderShownAt = ContinuousClock.now
            loaderArmTask = nil
        }
    }

    private func scheduleLoaderDismissal() {
        guard let loaderShownAt, loaderDismissTask == nil else { return }
        let deadline = PaneLoaderPolicy.dismissAt(shownAt: loaderShownAt, firstFrameAt: ContinuousClock.now)
        loaderDismissTask = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled else { return }
            loaderDismissed = true
            loaderDismissTask = nil
        }
    }

    /// `ghosttySurface` mounts as soon as it exists, whether or not its bridge
    /// has painted a first frame yet -- libghostty needs a real window to
    /// render into, so a cold attach's surface has to be in the hierarchy
    /// (at zero opacity) from the start, not swapped in only once ready.
    ///
    /// `PaneLoaderPolicy.showsTerminalSurface` is what decides whether it is
    /// actually visible, and it needs both halves of its rule; the pane's own
    /// `theme.pane` ground is all that shows while it is hidden, which is why
    /// the badge can be a small thing in a corner rather than an opaque cover.
    /// The badge is one overlay over both halves of the wait, rather than a
    /// view inside each branch, so the surface mounting mid-wait swaps what is
    /// under it and never fades one badge out while another fades in.
    private func content(editorIsOpen: Bool) -> some View {
        paneBody(editorIsOpen: editorIsOpen)
            .overlay {
                if let holdLoss {
                    PaneHoldLostView(theme: theme, reason: holdLoss) {
                        ghosttySurface?.takeHerdrHold()
                    }
                    .transition(.opacity)
                } else if showsAttachLoader {
                    PaneLoaderView(theme: theme)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: PaneLoaderPolicy.dismissCrossFade), value: showsAttachLoader)
            .animation(.easeOut(duration: PaneLoaderPolicy.dismissCrossFade), value: holdLoss)
            .onChange(of: hasFirstFrame, initial: true) { _, hasFirstFrame in
                handleFirstFrameChange(hasFirstFrame)
            }
    }

    /// Routed through `pane.send_input`, never straight into the PTY: a
    /// launcher click can land on a pane that is NOT the resolved-focused one
    /// (split right, click back into the original pane, then click the strip
    /// on the new pane), and only the focused pane holds AppKit key focus.
    /// send_input is focus-independent.
    private var launcherStrip: some View {
        // A container that outlives the strip: without one a removal has
        // nothing to animate inside.
        ZStack {
            if showsLauncherStrip {
                PaneLauncherOverlay(
                    theme: theme, entries: HarnessRoster.detected(), navigator: NavigatorRoster.detected(),
                    flashedSlot: viewModel.flashedLauncherSlot(on: .pane(pane.paneID)),
                    onLaunch: { entry in Task { await LauncherSlots.launch(entry, in: pane.paneID, via: .click, on: viewModel) } }
                )
                .transition(launcherStripTransition)
            }
        }
    }

    /// Only on the focused pane: the launch keys act there alone, and a strip
    /// under another pane's shade would fight it.
    private var showsLauncherStrip: Bool {
        guard isFocused, let ghosttySurface else { return false }
        return PaneLoaderPolicy.showsLauncherOverlay(
            // A key press hides the launcher as it launches; the lit item
            // stays on screen until its flash ends.
            isLauncherShowing: viewModel.isLauncherShowing(pane.paneID) || viewModel.flashedLauncherSlot(on: .pane(pane.paneID)) != nil,
            hasFirstFrame: ghosttySurface.hasFirstFrame, badgeVisible: showsAttachLoader
        ) && PaneLauncherOverlay.leavesPromptVisible(
            occupiedRows: viewModel.launcherOccupiedRows(pane.paneID), gridRows: grid.rows, surfaceHeight: surfaceSize.height
        )
    }

    /// Rises out of the pane's edge, which the box's clip hides it behind, and
    /// only fades on the way out: it leaves as typing starts, when any motion
    /// would compete with the text.
    private var launcherStripTransition: AnyTransition {
        typealias M = ChromeMetrics.LauncherStrip
        let arrival: AnyTransition = reduceMotion
            ? AnyTransition.opacity.animation(.easeOut(duration: M.reducedMotionFade))
            : AnyTransition.move(edge: .bottom).combined(with: .opacity).animation(.smooth(duration: M.riseDuration))
        return .asymmetric(insertion: arrival, removal: AnyTransition.opacity.animation(.easeOut(duration: M.dismissFade)))
    }

    private var isBehindModal: Bool {
        guard role == .canvas else { return viewModel.rtModalIsOver(solo: pane.paneID) }
        guard let pin = viewModel.topBarOverlay.openPin else { return viewModel.rt.modal != nil }
        return viewModel.pins.pin(pin)?.workspace != pane.workspaceID
    }

    @ViewBuilder
    private func paneBody(editorIsOpen: Bool) -> some View {
        if let ghosttySurface {
            ZStack(alignment: .top) {
                GhosttyPaneTerminalView(
                    surface: ghosttySurface, grid: grid, theme: theme, isFocused: isFocused,
                    shade: surfaceShade,
                    fontSizePoints: fontSizePoints, optionAsAlt: optionAsAltStore.active,
                    rearrangeActive: rearrangeMode.active,
                    rightClickMode: viewModel.rightClicks.mode(for: pane.terminalID),
                    paneDragInProgress: drag.isPaneDragInFlight,
                    isLauncherShowing: viewModel.isLauncherShowing(pane.paneID),
                    // Any open editor, not just this pane's own: the one
                    // being typed into is usually a tab's or a rail row's,
                    // and this pane is the focused one whose surface would
                    // otherwise take the keystrokes.
                    editorIsOpen: editorIsOpen,
                    onPrimaryClick: { focusInHerdr() },
                    menuProvider: {
                        PaneMenuBuilder.menu(
                            for: pane.paneID, viewModel: viewModel, solo: role == .solo, sections: menuSections,
                            symbols: PaneMenuSymbols(identity: identity)
                        )
                    },
                    // The terminal session keeps this closure, so it must not
                    // name `pane`: that captures this cell, which holds the
                    // session's own surface.
                    linkFolder: { [weak viewModel, paneID = pane.paneID] in
                        viewModel?.model?.panes[paneID].map { $0.foregroundCwd ?? $0.cwd }
                    },
                    // An agent that has exited leaves its session id behind.
                    conversation: pane.agent == nil ? nil : pane.agentSessionID, agent: pane.agent,
                    acceptsDrops: !isBehindModal,
                    onBodyDragBegan: handleBodyDragBegan
                )
                .reportsDragFrame { bodyFrame = $0 }
                // Both nil except during a resize gesture, where the pair is
                // the size the surface had when the gesture began. `nil`
                // constrains nothing, so this is a pass-through the rest of
                // the time.
                .frame(width: frozenTerminalSize?.width, height: frozenTerminalSize?.height, alignment: .topLeading)
                .opacity(
                    PaneLoaderPolicy.showsTerminalSurface(
                        hasFirstFrame: ghosttySurface.hasFirstFrame, badgeVisible: showsAttachLoader
                    ) ? 1 : 0
                )
            }
            .animation(.easeOut(duration: PaneLoaderPolicy.dismissCrossFade), value: showsAttachLoader)
            .onChange(of: holdsTerminalSize) { _, held in
                guard held else {
                    frozenTerminalSize = nil
                    return
                }
                guard bodyFrame.width > 0, bodyFrame.height > 0 else { return }
                frozenTerminalSize = bodyFrame.size
            }
            .overlay(alignment: .bottomTrailing) {
                if let ownToast {
                    PaneCopiedToastPill(theme: theme, toast: ownToast)
                        .id(ownToast.id)
                        .padding(ChromeMetrics.Pane.toastInset)
                        // The strip draws above the body, so the pill rises
                        // clear of it.
                        .padding(.bottom, showsLauncherStrip ? PaneLauncherOverlay.coveredHeight : 0)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            .animation(.easeOut(duration: 0.15), value: ownToast)
        } else if !PaneLoaderPolicy.showsStatusCard(hasSurface: false, attachesSurfaces: viewModel.attachesSurfaces) {
            Color.clear
                .contentShape(Rectangle())
                .modifier(swiftUIPaneMenu)
        } else {
            cardContent
                // The card is spacers and text over no background, so
                // without a shape the menu answers only where a glyph
                // actually landed.
                .contentShape(Rectangle())
                .modifier(swiftUIPaneMenu)
        }
    }

    /// The SwiftUI rendering of the pane menu, for the parts of the cell
    /// that are not the ghostty NSView (the card and the title). The
    /// ghostty body supplies the same rows as a real `NSMenu` through
    /// `PaneMenuBuilder`; SwiftUI's `.contextMenu` can never reach an
    /// AppKit subview's right-click.
    private var swiftUIPaneMenu: PaneMenuModifier<AnyView> {
        PaneMenuModifier(entries: paneMenuEntries) { entry in
            AnyView(paneMenuButton(entry))
        }
    }

    /// One leaf row (never a submenu parent) for the SwiftUI menu -- the
    /// ghostty branch's real `NSMenu` builds the equivalent row itself, in
    /// `PaneMenuBuilder`.
    private func paneMenuButton(_ entry: PaneMenuEntry) -> some View {
        Button {
            guard let action = entry.action else { return }
            Task { await action.perform(paneID: pane.paneID, on: viewModel) }
        } label: {
            if let image = PaneMenuSymbols(identity: identity).image(for: entry.identityKey) {
                Label { Text(entry.label) } icon: { Image(nsImage: image) }
            } else {
                Text(entry.label)
            }
        }
        .disabled(!entry.enabled)
        .accessibilityIdentifier(entry.accessibilityIdentifier)
    }

    /// Vertical anatomy per the reference (glyph, cwd, chip when present),
    /// centered -- both explicitly, so a reader doesn't have to know
    /// that `.frame(maxWidth: .infinity)`'s default alignment happens to
    /// agree with what's wanted here. Shown only when the app has no ghostty
    /// host (`PaneLoaderPolicy.showsStatusCard`).
    private var cardContent: some View {
        VStack(alignment: .center, spacing: ChromeMetrics.Card.spacing) {
            Spacer(minLength: 0)
            Image(systemName: "terminal")
                .font(ChromeType.cardSymbol)
                .foregroundStyle(theme.textLabel)
            Text(cwdTail)
                .font(ChromeType.cardText)
                .foregroundStyle(theme.textDim)
            if let lastLine, !lastLine.isEmpty {
                Text(lastLine)
                    .font(ChromeType.cardText)
                    .foregroundStyle(theme.textLabel)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, ChromeMetrics.Card.lineHorizontalPadding)
                    .padding(.vertical, ChromeMetrics.Card.lineVerticalPadding)
                    .background(
                        RoundedRectangle(cornerRadius: ChromeRadius.control)
                            .fill(theme.pane)
                            .overlay(RoundedRectangle(cornerRadius: ChromeRadius.control).strokeBorder(theme.rule, lineWidth: 1))
                    )
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(ChromeMetrics.Card.padding)
    }

    private var cwdTail: String {
        guard let last = pane.cwd.split(separator: "/").last else { return pane.cwd }
        return "~/\(last)"
    }
}

/// The pane menu as SwiftUI rows, applied wherever the cell is SwiftUI
/// rather than the ghostty NSView. Submenu parents render as `Menu`, leaves
/// through `leaf`.
private struct PaneMenuModifier<Leaf: View>: ViewModifier {
    let entries: [PaneMenuEntry]
    let leaf: (PaneMenuEntry) -> Leaf

    func body(content: Content) -> some View {
        content.contextMenu {
            ForEach(entries, id: \.accessibilityIdentifier) { entry in
                if let submenu = entry.submenu {
                    Menu(entry.label) {
                        ForEach(submenu, id: \.accessibilityIdentifier) { subEntry in
                            switch subEntry.role {
                            case .header: Text(subEntry.label)
                            case .separator: Divider()
                            case .item: leaf(subEntry)
                            }
                        }
                    }
                    .accessibilityIdentifier(entry.accessibilityIdentifier)
                } else {
                    leaf(entry)
                }
            }
        }
    }
}

/// The "Copied" whisper, shown only in the pane the copy happened in.
struct PaneCopiedToastPill: View {
    let theme: Theme
    let toast: ToastCenter.Toast

    var body: some View {
        HStack(spacing: ChromeMetrics.Toast.spacing) {
            Image(systemName: "doc.on.doc")
                .font(ChromeType.copiedSymbol)
                .foregroundStyle(theme.green)
            Text(toast.message)
                .font(ChromeType.copiedMessage)
                .foregroundStyle(theme.textStrong)
                .lineLimit(1)
        }
        .padding(.horizontal, ChromeMetrics.Toast.horizontalPadding)
        .padding(.vertical, ChromeMetrics.Toast.copiedVerticalPadding)
        .background(theme.chrome, in: RoundedRectangle(cornerRadius: PaneChrome.cornerRadius))
        .overlay(RoundedRectangle(cornerRadius: PaneChrome.cornerRadius).strokeBorder(theme.rule, lineWidth: 1))
        .shadow(color: theme.chrome.opacity(0.4), radius: ChromeMetrics.Toast.shadowRadius, y: ChromeMetrics.Toast.copiedShadowY)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(toast.accessibilityIdentifier)
    }
}

/// Places the whole-cell surface in the box's content area with the part of
/// a row it cannot fill split above and below it, rounded down to a whole
/// point so the surface stays on the pixel grid the box was snapped to.
struct RowRemainderSplit: ViewModifier {
    let surfaceHeight: CGFloat

    static func offset(available: CGFloat, surfaceHeight: CGFloat) -> CGFloat {
        max(0, ((available - surfaceHeight) / 2).rounded(.down))
    }

    func body(content: Content) -> some View {
        GeometryReader { proxy in
            content.offset(y: Self.offset(available: proxy.size.height, surfaceHeight: surfaceHeight))
        }
    }
}
