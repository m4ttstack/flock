// Portions derived from Herdglass (BSL-1.1), Sources/Herdglass/Ghostty/TerminalSession.swift.
import AppKit
import Carbon
import GhosttyKit
import os
import FlockCore
import CoreVideo
import IOSurface

/// One libghostty surface, and everything that has to be told about it: size,
/// scale, focus, occlusion, keys, mouse, clipboard and color scheme.
@MainActor
final class GhosttySession {
    /// What a surface should run and how it should be colored. `commandArgv`
    /// is the flock bridge's own argv (`BridgeOptions.argv(...)`, this
    /// process's own path plus `--bridge <pane> --socket <path>`): the only
    /// child a flock surface ever runs, since a surface with nothing to
    /// attach to is meaningless here. `themeColors` travels with the launch
    /// rather than being read from a global so a later per-pane theme
    /// override has somewhere to go; today every pane uses the same active
    /// `Theme`.
    struct Launch: Sendable {
        var commandArgv: [String]
        var themeColors: GhosttyThemeColors
        var workingDirectory: String?
        /// The Terminal Text size (points) at creation time; travels with
        /// the launch the same way `themeColors` does. A later change flows
        /// through `updateAppearance`, not back through this struct.
        var fontSizePoints: Double = Double(TerminalTextSize.regular.points)
        /// Whether Option acts as Alt at creation time, same travel rule as
        /// `fontSizePoints`.
        var optionAsAlt: OptionAsAlt = .left
    }

    /// The parts of the terminal's state this app reads back.
    @MainActor
    final class State {
        fileprivate(set) var title: String?
        fileprivate(set) var hoveredLinkURL: String?
        fileprivate(set) var isMouseHidden = false
        /// The cell in pixels, which is how a wheel delta becomes a line count.
        fileprivate(set) var cellSize: (width: Int, height: Int)?
    }

    let host: GhosttyHost
    /// This surface's pane, the way `write_clipboard_cb` identifies which
    /// pane's whisper toast to show: set at construction and by a rekey,
    /// never re-derived from the surface pointer at callback time.
    var paneID: PaneID
    let state = State()
    let search = TerminalSearch()
    private(set) var configuration: Launch
    /// Read from libghostty's own threads, which is why it is not actor isolated.
    nonisolated(unsafe) private(set) var surface: ghostty_surface_t?
    /// The view currently hosting this session's surface, or `nil` before
    /// the first attach. Strong, not weak: a parked pane's cell disappears
    /// from SwiftUI's own hierarchy (its tab is no longer selected), and
    /// only this reference then keeps the view -- and, through it, the live
    /// libghostty surface -- alive across that, so a later re-host
    /// (`GhosttySurfaceRepresentable.makeNSView` returning it again) shows
    /// the pane's CURRENT content instead of a freshly recreated surface.
    /// This creates a retain cycle with `GhosttySurfaceView.session` (also
    /// strong) by design; `GhosttySessionSurfaceHandle.detach()` is what
    /// breaks it, by nilling this out, on the only two paths that ever
    /// really end a pane's surface for good (the warm cap's eviction, and a
    /// pane herdr no longer reports).
    var view: GhosttySurfaceView?
    /// Latches true the first time the bridge reports (over the status
    /// FIFO) that it wrote a full-redraw frame to the PTY. A separate
    /// `@Observable` box, not a plain stored property, so `PaneCellView` can
    /// track it through the type-erased `GhosttyPaneSurface` existential --
    /// see `FirstFrameLatch`'s own doc comment.
    let firstFrameLatch = FirstFrameLatch()
    var hasFirstFrame: Bool { firstFrameLatch.received }
    /// The bridge, this surface's only child, exited. Called at most once.
    var onBridgeEnded: (() -> Void)? {
        didSet { if bridgeHasEnded { reportBridgeEnded() } }
    }
    private var bridgeHasEnded = false
    private var bridgeEndReported = false
    /// Fired by `GhosttySurfaceView.keyDown` for real user key input (never
    /// from `flagsChanged`, and never for a bare Command combo -- see that
    /// call site). Set by `GhosttyControlSurfaceFactory.makeSurface` at
    /// creation, from `SessionViewModel`'s own `recordLauncherKeystroke`:
    /// without this, a real keystroke into a launcher pane would never hide
    /// the launcher overlay, leaving it hit-testable over live terminal
    /// output.
    var onUserInput: (() -> Void)?
    /// The folder a relative path printed in this pane is relative to.
    var linkFolder: (() -> String?)?
    var linkTrust: LinkTrustStore?
    /// The pane is on a herdr machine, so a path it prints names a file
    /// there and never opens one here.
    nonisolated(unsafe) var isRemoteMachine = false
    /// Where this pane's pastes are uploaded. Set once at creation and read
    /// from libghostty's own threads by the clipboard read, like `surface`.
    nonisolated(unsafe) var remotePaste: RemotePasteTarget?
    /// Fired by `GhosttySurfaceView.keyDown` for the key that asks a pane to
    /// clear its screen, AFTER `onUserInput` for the same event: clearing is
    /// still typing, so the keystroke lands first and the clear is what
    /// reopens the question the keystroke just closed.
    var onClearRequested: (() -> Void)?
    /// The chosen scroll speed, asked for at wheel time rather than carried
    /// in `configuration` the way the font size is: a speed picked from the
    /// View menu has to reach the panes that already exist, and nothing is
    /// drawn from it, so there is no appearance for a snapshot to keep in
    /// step. Set by `GhosttyControlSurfaceFactory.makeSurface` at creation.
    var scrollSpeed: () -> ScrollSpeed = { .normal }
    nonisolated(unsafe) private var secureEventInputEnabled = false
    /// The FIFO to this pane's bridge, set by `GhosttyControlSurfaceFactory`
    /// right after construction (before the session is ever attached to a
    /// view). Retained for the session's whole life: releasing it (session
    /// `deinit`) closes and unlinks the FIFO the same way freeing the
    /// libghostty surface ends the bridge's PTY.
    var controlChannel: PaneControlChannel? {
        didSet {
            sentHostTheme = nil
            sendHostTheme()
        }
    }
    private var sentHostTheme: HostTerminalTheme?
    /// The FIFO the bridge reports pane state on (`flock.mouse_capture`),
    /// set by `GhosttyControlSurfaceFactory` alongside `controlChannel` and
    /// retained for the session's whole life: releasing it (session `deinit`)
    /// closes and unlinks the FIFO the same way freeing the surface ends the
    /// PTY. Its reader callback drives `mouseCaptureEnabled`.
    var statusChannel: PaneStatusChannel?

    /// Whether the pane's own program has asked for mouse reporting, as last
    /// reported by the bridge over `statusChannel`. Flock's libghostty never
    /// enters reporting mode itself (its screen is a repaint of herdr's, not
    /// the raw DECSET), so this out-of-band flag is what tells the view
    /// whether a click belongs to the app (`.toApp` via the control FIFO) or
    /// to libghostty's own selection. `sgr_pixels` is not kept: a control
    /// client never negotiates pixel mouse, so herdr always reports it false.
    var mouseCaptureEnabled: Bool { mouseCapture.enabled }
    let mouseCapture = MouseCaptureState()
    /// Latched by the first `setMouseCapture(enabled: true)`: see `MouseClaimLatch`.
    let mouseClaimLatch = MouseClaimLatch()
    var hasClaimedMouse: Bool { mouseClaimLatch.claimed }

    /// The grid flock's pane box holds, which the view lays the surface out
    /// at. Kept only so `verifyExpectedGrid` can log whether libghostty's live
    /// grid matches it.
    private var expectedGrid: (cols: Int, rows: Int)?
    private var lastVerifiedGrid: (cols: Int, rows: Int)?

    init(host: GhosttyHost, paneID: PaneID, configuration: Launch) {
        self.host = host
        self.paneID = paneID
        self.configuration = configuration
        host.register(self)
        connectPastedImages()
    }

    deinit {
        screenActivityTimer?.invalidate()
        if secureEventInputEnabled {
            DisableSecureEventInput()
        }
        if let surface {
            ghostty_surface_free(surface)
        }
    }

    /// Creates the surface the first time, then re-syncs everything that
    /// depends on where the view ended up. Called again after the view is
    /// laid out, which is why it has to be idempotent -- and why a nil
    /// surface (no window/screen yet for libghostty's `CVDisplayLink`, or a
    /// locked screen) is not fatal: the next `attach` (the next
    /// `viewDidMoveToWindow`, or the layout pass right after) tries again.
    /// Until then the view just shows its theme's background color, which is
    /// this session's placeholder.
    func attach(to view: GhosttySurfaceView) {
        self.view = view
        if surface == nil {
            createSurface(in: view)
        }
        updateContentScale()
        resize(to: view.bounds.size)
        setDisplayID(displayID(of: view))
        setFocused(view.window?.firstResponder === view)
        applyColorScheme()
    }

    /// `ghostty_surface_config_s` has no size field: a new surface is always
    /// born at libghostty's own internal placeholder size, so every attach
    /// (first or not) resizes to the view's real bounds unconditionally. The
    /// bounds are `PaneCellView`'s exact cols x rows cells. libghostty resizes
    /// the PTY only once it applies the grid, and the bridge's SIGWINCH is what
    /// tells herdr, so nothing here may send a size of its own.
    func resize(to size: CGSize) {
        guard let surface else { return }
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
        ghostty_surface_set_size(surface, UInt32(ceil(size.width * scale)), UInt32(ceil(size.height * scale)))
        ghostty_surface_refresh(surface)
        verifyExpectedGrid()
    }

    /// Records the grid flock's box holds for this pane, for the grid log.
    /// It is not checked here: a new box grid arrives before AppKit lays the
    /// new frame out, so libghostty still holds the old grid. `resize(to:)`
    /// and `updateAppearance` check it once the grid can have moved.
    func setExpectedGrid(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        if let expectedGrid, expectedGrid.cols == cols, expectedGrid.rows == rows { return }
        expectedGrid = (cols, rows)
        lastVerifiedGrid = nil
    }

    /// Runs whenever libghostty's live grid may have changed. On a real change
    /// it tells the bridge to relay the PTY's new size, and logs, once per
    /// (expected, actual) change, whether the grid equals the box grid. A
    /// mismatch after the font has settled means `TerminalCellMetrics`
    /// disagrees with the cell libghostty actually loaded, and herdr then runs
    /// at libghostty's grid rather than the box's.
    ///
    /// The nudge is the only way a box change reaches the pane's real grid
    /// while flock holds the pane: herdr skips every terminal in
    /// `direct_attach_resize_locks` when it resizes a tab's panes, the zoom
    /// branch included, so a pane blown up to the whole canvas by a zoom would
    /// otherwise keep rendering its old grid until the next hold re-take.
    private func verifyExpectedGrid() {
        guard let expectedGrid, let geometry = surfaceGeometry() else { return }
        let actual = (geometry.grid.columns, geometry.grid.rows)
        if let lastVerifiedGrid, lastVerifiedGrid == actual { return }
        lastVerifiedGrid = actual
        controlChannel?.syncSize()
        let matches = actual == expectedGrid
        Self.gridLog.log(
            level: matches ? .default : .error,
            "surface grid pane=\(self.paneID.rawValue, privacy: .public) cols=\(actual.0) rows=\(actual.1) expected=\(expectedGrid.cols)x\(expectedGrid.rows) cell=\(geometry.cellPixels.width)x\(geometry.cellPixels.height)px font=\(self.configuration.fontSizePoints) match=\(matches)"
        )
    }

    private static let gridLog = Logger(subsystem: "dev.mattstack.flock", category: "grid")

    /// The scale most recently written to the surface, so a call that finds
    /// nothing changed (every `layout()` pass reasserts it) is a no-op rather
    /// than a redundant `ghostty_surface_set_content_scale`.
    private var lastAppliedScale: CGFloat?
    /// Real writes to libghostty's content scale, counted (not just logged)
    /// so a test can prove a repeated call with nothing changed issues none.
    private(set) var contentScaleApplyCount = 0

    /// A display notification can arrive before the window's backing scale
    /// actually updates, so the event-driven callers alone can leave this
    /// stale until the app restarts; `GhosttySurfaceView.layout()` calling
    /// this on every pass is what corrects a miss regardless of ordering.
    /// Requiring a window here is what keeps that self-heal from writing
    /// `scale`'s `NSScreen.main` fallback into a session whose view is
    /// parked in the warm cache awaiting mount elsewhere.
    func updateContentScale() {
        guard let surface, let view, view.window != nil else { return }
        let newScale = scale
        guard newScale.isFinite, newScale > 0 else { return }
        // libghostty's renderer makes the view layer-HOSTING and stamps its
        // layer's `contentsScale` once, at creation. AppKit never updates a
        // hosted layer, and the renderer sizes every frame from it, so a
        // stale one draws the old scale's frame into a corner of the pane.
        if let layer = view.layer, layer.contentsScale != newScale {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contentsScale = newScale
            CATransaction.commit()
        }
        guard newScale != lastAppliedScale else { return }
        lastAppliedScale = newScale
        contentScaleApplyCount += 1
        let value = Double(newScale)
        ghostty_surface_set_content_scale(surface, value, value)
        // The surface's size is in PIXELS and `resize` derives it from this
        // scale, so the size the surface still holds now names the wrong
        // number of pixels and its grid moves by the scale ratio: twice the
        // columns dropping to 1x, half of them going back up. Nothing else
        // re-issues it, because AppKit runs no layout pass when a window
        // moves between displays of the same point size, and that is exactly
        // the move plugging a monitor in makes.
        resize(to: view.bounds.size)
    }

    func render() {
        guard let surface else { return }
        ghostty_surface_draw(surface)
    }

    /// Renders through the view when there is one, so a burst of requests
    /// collapses into one draw per pass.
    func requestRender() {
        if let view {
            view.requestRender()
        } else {
            render()
        }
    }

    func setFocused(_ focused: Bool) {
        guard let surface else { return }
        ghostty_surface_set_focus(surface, focused)
    }

    func setOccluded(_ occluded: Bool) {
        guard let surface else { return }
        ghostty_surface_set_occlusion(surface, !occluded)
    }

    func setDisplayID(_ displayID: CGDirectDisplayID?) {
        guard let surface, let displayID else { return }
        ghostty_surface_set_display_id(surface, displayID)
    }

    func keyboardLayoutChanged() {
        guard let app = host.app else { return }
        ghostty_app_keyboard_changed(app)
    }

    func sendKeyDown(_ event: NSEvent, text: String?) {
        guard let surface else { return }
        sendKeyEvent(event, action: event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS, text: text)
        ghostty_surface_refresh(surface)
    }

    func sendKeyUp(_ event: NSEvent) {
        guard let surface else { return }
        sendKeyEvent(event, action: GHOSTTY_ACTION_RELEASE, text: nil)
        ghostty_surface_refresh(surface)
    }

    func insertText(_ text: String) {
        guard let surface, !text.isEmpty else { return }
        text.withCString { ptr in
            ghostty_surface_text(surface, ptr, UInt(text.utf8.count))
        }
        ghostty_surface_refresh(surface)
    }

    /// The cursor cell in the surface's points, origin top-left.
    func imeCursorRect() -> CGRect? {
        guard let surface else { return nil }
        var x = 0.0, y = 0.0, width = 0.0, height = 0.0
        ghostty_surface_ime_point(surface, &x, &y, &width, &height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// The cursor's cell in the surface's points, origin top-left. The IME
    /// point's x is the cell's middle, its y the cell's bottom, and its width
    /// that of the text being composed.
    func cursorCell() -> CGRect? {
        guard let surface, let point = imeCursorRect(), point.height > 0, scale > 0 else { return nil }
        let size = ghostty_surface_size(surface)
        guard size.cell_width_px > 0 else { return nil }
        let width = CGFloat(size.cell_width_px) / scale
        return CGRect(x: point.minX - width / 2, y: point.minY - point.height, width: width, height: point.height)
    }

    /// Cells of text from the cursor to the end of its row, 0 when the rest
    /// of the row is blank: programs that hide the cursor park it anywhere,
    /// often on text.
    func textCellsFromCursor() -> Int? {
        guard let surface, let cursor = cursorCell() else { return nil }
        let size = ghostty_surface_size(surface)
        // The surface's padding is under a cell, so flooring finds the cell.
        let column = Int(cursor.minX / cursor.width)
        let row = Int(cursor.minY / cursor.height)
        guard row >= 0, row < Int(size.rows), column >= 0, column < Int(size.columns) else { return nil }
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(
                tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT, x: UInt32(column), y: UInt32(row)),
            bottom_right: ghostty_point_s(
                tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT,
                x: UInt32(size.columns) - 1, y: UInt32(row)),
            rectangle: false)
        var text = ghostty_text_s()
        guard ghostty_surface_read_text(surface, selection, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        guard text.text_len > 0 else { return 0 }
        var tail = Substring(String(cString: text.text))
        while let last = tail.last, last.isWhitespace { tail.removeLast() }
        return tail.reduce(0) { $0 + PaneLink.cellWidth(of: $1) }
    }

    /// The in-progress text of an input method. `nil` clears it.
    func setMarkedText(_ text: String?) {
        guard let surface else { return }
        guard let text else {
            ghostty_surface_preedit(surface, nil, 0)
            ghostty_surface_refresh(surface)
            return
        }
        text.withCString { ptr in
            ghostty_surface_preedit(surface, ptr, UInt(text.utf8.count))
        }
        ghostty_surface_refresh(surface)
    }

    /// True when libghostty consumed the click, i.e. the program in the pane
    /// wanted it. A false means the view can offer its own context menu.
    /// `modifierOverride`, when given, replaces `event.modifierFlags` for
    /// the mods ghostty sees -- an Option-held right click forwarded via
    /// `RightClickDisposition.forwardToPane` strips `.option` first so the
    /// pane sees a plain right click, not alt+right (see
    /// `GhosttySurfaceView.rightMouseDown`).
    @discardableResult
    func sendMouseButton(
        _ button: GhosttySurfaceView.MouseButton, pressed: Bool, event: NSEvent,
        modifierOverride: NSEvent.ModifierFlags? = nil
    ) -> Bool {
        guard let surface else { return false }
        let state: ghostty_input_mouse_state_e = pressed ? GHOSTTY_MOUSE_PRESS : GHOSTTY_MOUSE_RELEASE
        return ghostty_surface_mouse_button(surface, state, translate(button), translate(modifierOverride ?? event.modifierFlags))
    }

    func sendMousePosition(_ event: NSEvent) {
        guard let surface, let view else { return }
        let position = view.convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(
            surface,
            position.x,
            view.bounds.height - position.y,
            translate(event.modifierFlags)
        )
    }

    /// A pointer move with no button down: libghostty's, and the cell
    /// `hoveredMatch` reads.
    func sendHoverPosition(_ event: NSEvent) {
        guard let view else { return }
        noteHover(at: view.convert(event.locationInWindow, from: nil), in: view)
        sendMousePosition(event)
    }

    func sendMouseExit(modifiers: NSEvent.ModifierFlags) {
        guard let surface else { return }
        hoverCell = nil
        ghostty_surface_mouse_pos(surface, -1, -1, translate(modifiers))
    }

    /// Copies the selection with libghostty's own action rather than reading
    /// the cells back ourselves: only the action honours
    /// `clipboard-trim-trailing-spaces`, so only the action leaves behind the
    /// blank cells padding each row out to the pane's width. It writes the
    /// clipboard through `GhosttyHost`'s write-clipboard callback.
    @discardableResult
    func copySelection() -> Bool {
        perform(action: "copy_to_clipboard:plain")
    }

    func hasSelection() -> Bool {
        guard let surface else { return false }
        return ghostty_surface_has_selection(surface)
    }

    /// The launcher's screen half: called with this pane's non-empty
    /// active-screen row count and a fingerprint of its text each time either
    /// changes. Setting it starts the poll that feeds it; a session without
    /// one polls nothing.
    var onScreenActivity: ((ScreenActivity) -> Void)? {
        didSet { restartScreenActivityTimer() }
    }
    /// libghostty never announces a changed screen to the embedder, and
    /// counting walks the whole active screen (`ghostty_surface_read_text`
    /// is documented "expensive"), so the count is polled this often.
    static let screenActivityInterval: TimeInterval = 0.5
    private var lastReportedRowCount: Int?
    private var lastReportedFingerprint: Int?
    private var isParked = false
    private var isDetached = false
    /// Invalidated in `deinit`, which is not actor isolated.
    nonisolated(unsafe) private var screenActivityTimer: Timer?

    /// A test's stand-in for the libghostty read, which needs a live surface.
    var screenRowsOverride: (() -> [String])?

    /// Parking stops the poll: a parked pane's screen is not on show. Unparking
    /// reads at once, since the screen may have changed while nothing looked.
    /// A pane's appearance unparks it twice, and only a real transition acts.
    func setParked(_ parked: Bool) {
        guard parked != isParked else { return }
        isParked = parked
        // A pane taken off screen by a key gets no mouse exit, and its link
        // poll runs for as long as it believes the pointer is over it.
        if parked { hoverCell = nil }
        restartScreenActivityTimer()
        if !parked { tickScreenActivity() }
    }

    /// Ends the poll for good: the pane is gone and a later unpark must not revive it.
    func stopScreenActivity() {
        isDetached = true
        restartScreenActivityTimer()
    }

    func tickScreenActivity() {
        guard !isParked, !isDetached, let onScreenActivity else { return }
        let rows: [String]
        if let screenRowsOverride {
            rows = screenRowsOverride()
        } else {
            guard surface != nil else { return }
            rows = readScreenRows()
        }
        let nonEmptyRows = rows.reduce(into: 0) { count, line in
            if !line.trimmingCharacters(in: .whitespaces).isEmpty { count += 1 }
        }
        // A shell always paints a prompt, for the pane's whole life, so a
        // blank read is a surface between paints (not yet painted, or an
        // alt-screen switch before the program draws), never a bare screen.
        guard nonEmptyRows > 0 else { return }
        let fingerprint = rows.joined(separator: "\n").hashValue
        guard nonEmptyRows != lastReportedRowCount || fingerprint != lastReportedFingerprint else { return }
        lastReportedRowCount = nonEmptyRows
        lastReportedFingerprint = fingerprint
        let lastRow = rows.last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { String($0.reversed().drop { $0 == " " }.reversed()) }
        onScreenActivity(ScreenActivity(rows: nonEmptyRows, fingerprint: fingerprint, lastRow: lastRow))
    }

    private func restartScreenActivityTimer() {
        screenActivityTimer?.invalidate()
        screenActivityTimer = nil
        guard onScreenActivity != nil, !isParked, !isDetached else { return }
        let timer = Timer(timeInterval: Self.screenActivityInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickScreenActivity() }
        }
        // Common modes: an open menu or a live resize tracks events, and the
        // default mode alone would stall the count until it ends.
        RunLoop.main.add(timer, forMode: .common)
        screenActivityTimer = timer
    }

    /// The ACTIVE area -- the editable screen a running program can address --
    /// not `GHOSTTY_POINT_SCREEN`, which ghostty defines as reaching "the
    /// furthest back in the scrollback history" (`terminal/point.zig`).
    ///
    /// That distinction is the whole feature. Clearing a pane empties the
    /// screen and keeps the scrollback, so a scrollback-wide count barely
    /// moves and never returns to what the pane settled at: the clear can
    /// never be detected, which is exactly how it shipped. It also makes the
    /// scan cost grow with the session's history rather than staying the size
    /// of the window.
    private func readScreenRows() -> [String] {
        guard let surface else { return [] }
        var text = ghostty_text_s()
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(tag: GHOSTTY_POINT_ACTIVE, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: ghostty_point_s(
                tag: GHOSTTY_POINT_ACTIVE, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
            rectangle: false)
        guard ghostty_surface_read_text(surface, selection, &text) else { return [] }
        defer { ghostty_surface_free_text(surface, &text) }
        guard text.text_len > 0 else { return [] }
        return String(cString: text.text).components(separatedBy: "\n")
    }

    /// Every paste road ends here, and every paste leaves on the pane's control
    /// channel rather than through the surface: the terminal whose mode decides
    /// what a paste means is herdr's, not this one, and only a complete
    /// bracketed paste tells it a paste from typed input
    /// (`PaneControlChannel.paste`).
    ///
    /// `insertText` remains for a pane whose control FIFO could not be made
    /// (`GhosttyControlSurfaceFactory` logs that). It reaches the program
    /// unframed, which is what every paste did before, and is the only thing
    /// left that reaches it at all.
    /// Pasted text is typing to the launcher, though no key reached
    /// `keyDown` for it.
    func paste(_ text: String) {
        onUserInput?()
        guard let controlChannel else {
            insertText(text)
            return
        }
        controlChannel.paste(text)
    }

    /// The clipboard as a paste into this pane. A machine session uploads
    /// files and images and pastes their path there; a failed upload pastes
    /// nothing and says so.
    func pasteClipboard() {
        paste(from: .general)
    }

    /// `pasteClipboard` for any pasteboard, a drop's included.
    func paste(from pasteboard: NSPasteboard) {
        let contents = pasteboard.pasteContents()
        guard isRemoteMachine else {
            if let text = contents.text { paste(text, images: contents.imagePaths) }
            return
        }
        guard let remote = remotePaste, pasteboard.offersPasteText else { return }
        guard let entries = pasteboard.remotePasteEntries() else {
            return remote.notify(RemotePaste.failureMessage(remote.uploader.label))
        }
        let images = pastedImages.willPaste(contents.imagePaths, held: true)
        Task { [weak self] in
            switch await RemotePaste.text(of: entries, uploader: remote.uploader) {
            case .text(let text):
                self?.pastedImages.pasteWasSent(images)
                self?.paste(text)
            case .failed(let message):
                self?.pastedImages.cancelPaste(images)
                remote.notify(message)
            case .nothing: self?.pastedImages.cancelPaste(images)
            }
        }
    }

    /// Records the pane app's mouse-reporting state as reported by the bridge
    /// (called on the main actor from `statusChannel`'s reader). A true ->
    /// false transition tells the view to drop any pending wheel remainder:
    /// a momentum tail that lands after the app disabled mouse mode would
    /// otherwise still be forwarded, and herdr routes a wheel event on a
    /// non-reporting pane to its SHARED scrollback viewport.
    func setMouseCapture(enabled: Bool) {
        let wasEnabled = mouseCaptureEnabled
        mouseCapture.set(enabled)
        if enabled {
            mouseClaimLatch.markClaimed()
        }
        if wasEnabled, !enabled {
            view?.mouseCaptureDidEnd()
        }
    }

    /// Called once, from `statusChannel`'s reader, when the bridge reports
    /// its first full-redraw frame. Idempotent past the first call --
    /// `FirstFrameLatch.markReceived()` never flips back -- since herdr sends
    /// a fresh full frame after every resize, and that must never re-show a
    /// pane's status card.
    func markFirstFrameReceived() {
        firstFrameLatch.markReceived()
    }

    /// Called from `statusChannel`'s reader when the bridge gives up retaking
    /// its herdr hold, or another client took the pane over. The frame on
    /// screen is no longer live and nothing further is pending.
    func markHoldLost(_ reason: HoldLossReason) {
        firstFrameLatch.markHoldLost(reason)
    }

    /// Sends one structured mouse event to the pane's own program over the
    /// control FIFO. The only path to the app's mouse handling, since
    /// flock's libghostty is never in reporting mode.
    func sendPaneMouse(_ command: MouseForwarding.Command) {
        controlChannel?.send(command.json())
    }

    /// Moves the pane's real, shared herdr viewport: the wheel's destination
    /// whenever the app has not claimed the mouse (see
    /// `MouseForwarding.Decision.toHerdrScroll`). Only ever called for the
    /// resolved-focused pane -- an unfocused pane's wheel is dropped upstream
    /// in `MouseForwarding.decide`, before this could be reached.
    func sendPaneScroll(direction: PaneControlChannel.ScrollDirection, lines: Int) {
        controlChannel?.scroll(direction: direction, lines: lines)
    }

    /// Tells the bridge to drop, or retake, its herdr control client. Nothing
    /// on this side is torn down or rebuilt: the surface, its PTY and its
    /// scrollback are untouched either way.
    func sendHold(_ command: HoldCommand) {
        // The taken-over screen stays unless the take actually went out:
        // nothing else would bring it back.
        let delivered = controlChannel?.hold(command) ?? false
        if command == .take, delivered { firstFrameLatch.markRetaking() }
    }

    /// Points the bridge at the pane's new herdr terminal. A hold loss was
    /// about the old one, so it goes once the bridge has been told.
    func retarget(to terminal: TerminalID) -> Bool {
        guard controlChannel?.retarget(to: terminal) == true else { return false }
        firstFrameLatch.markRetaking()
        return true
    }

    /// The surface's live grid and cell, read from libghostty
    /// (`ghostty_surface_size`) rather than from the action-delivered
    /// `state.cellSize`, so the clamp and the cell divisor come from the same
    /// snapshot. `nil` before the surface exists or before its first layout.
    func surfaceGeometry() -> (grid: MouseForwarding.GridSize, cellPixels: (width: Int, height: Int))? {
        guard let surface else { return nil }
        let size = ghostty_surface_size(surface)
        guard size.columns > 0, size.rows > 0, size.cell_width_px > 0, size.cell_height_px > 0 else { return nil }
        return (
            MouseForwarding.GridSize(columns: Int(size.columns), rows: Int(size.rows)),
            (Int(size.cell_width_px), Int(size.cell_height_px))
        )
    }

    /// What the link under the pointer points at, nil over plain text and
    /// over a path that names nothing on disk.
    var hoveredLink: PaneLink? { hoveredMatch?.link ?? reportedLink }

    /// What libghostty says is under the pointer, which it says only while
    /// Command is held (`probeLink` holds it for a moment). It alone knows
    /// an OSC 8 hyperlink, whose address is not in the text.
    private var reportedLink: PaneLink? {
        guard let text = state.hoveredLinkURL, !text.isEmpty else { return nil }
        if let resolvedHover, resolvedHover.text == text { return resolvedHover.link }
        let link = link(for: text)
        resolvedHover = (text, link)
        return link
    }

    /// One hover asks on every pointer move, and each answer costs a stat.
    private var resolvedHover: (text: String, link: PaneLink?)?

    /// The link under the press at `event`: flock's own match, or failing
    /// that libghostty's, asked with Command held for just the asking so its
    /// underline never shows.
    func link(at event: NSEvent) -> PaneLink? {
        guard let view else { return nil }
        noteHover(at: view.convert(event.locationInWindow, from: nil), in: view)
        scannedMatch = nil
        if let match = hoveredMatch { return match.link }
        probeLink(at: event)
        let link = reportedLink
        sendMousePosition(event)
        return link
    }

    let linkChip = LinkChipModel()
    let pastedImages = PastedImagesModel()
    /// The agent herdr detected in the pane, nil for a shell.
    var agent: String?

    /// A drop. An agent that folds pastes is handed each file that is not an
    /// image as one of its own, after the images: it takes a paste of image
    /// paths for images only when that is all the paste holds.
    func drop(_ pasteboard: NSPasteboard) {
        // A dialog or an editor the agent has up takes a path, not a label.
        guard !isRemoteMachine, FileMention.isRead(by: agent), pastedImages.promptIsDrawn else {
            return paste(from: pasteboard)
        }
        let contents = pasteboard.pasteContents()
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let others = urls.map(\.path).filter { !contents.imagePaths.contains($0) }
        // Images alone go at once, unless files are still going out ahead.
        guard !others.isEmpty || dropsUnderWay > 0 else { return paste(from: pasteboard) }
        let images = ClipboardPaste.text(joining: contents.imagePaths.map(ClipboardPaste.escape))
        let earlier = dropping
        let conversation = pastedImages.conversation
        dropsUnderWay += 1
        dropping = Task { [weak self] in
            await earlier?.value
            defer { self?.dropsUnderWay -= 1 }
            if let images, self?.takesDrop(from: conversation) == true {
                self?.paste(images, images: contents.imagePaths)
                try? await Task.sleep(for: Self.pasteSpacing)
            }
            for path in others {
                guard let self, takesDrop(from: conversation) else { return }
                drops += 1
                if let text = FileMention.paste(for: path, drop: drops) {
                    pastedImages.willDrop(path)
                    paste(text)
                } else {
                    paste(ClipboardPaste.escape(path) + " ")
                }
                try? await Task.sleep(for: Self.pasteSpacing)
            }
        }
    }

    /// Whatever has the pane by the time the rest of a drop goes out, a shell,
    /// a dialog or another conversation, is not handed it.
    private func takesDrop(from conversation: String?) -> Bool {
        FileMention.isRead(by: agent) && pastedImages.promptIsDrawn
            && (conversation == nil || pastedImages.conversation == conversation)
    }

    private var dropsUnderWay = 0
    private var dropping: Task<Void, Never>?
    private var drops = 0
    /// Claude Code takes pastes closer together than its own wait for the
    /// rest of one as a single paste.
    private static let pasteSpacing: Duration = .milliseconds(300)

    /// `images` are the files `text` names, from the same reading of the
    /// pasteboard.
    func paste(_ text: String, images: [String]) {
        _ = pastedImages.willPaste(images)
        paste(text)
    }

    private func connectPastedImages() {
        pastedImages.pane = PastedImagesModel.Pane(
            screen: { [weak self] in self?.screenRows(whole: $0) },
            frame: { [weak self] in
                guard let view = self?.view, view.window != nil else { return nil }
                return (view.layer?.contents as AnyObject?).map(ObjectIdentifier.init)
            },
            window: { [weak self] in self?.view?.window },
            isDark: { [weak self] in self?.colorScheme == GHOSTTY_COLOR_SCHEME_DARK },
            toScreen: { [weak self] rect in
                guard let view = self?.view, let window = view.window else { return nil }
                let flipped = NSRect(
                    x: rect.minX, y: view.bounds.height - rect.maxY, width: rect.width, height: rect.height)
                return window.convertToScreen(view.convert(flipped, to: nil))
            },
            fromWindow: { [weak self] point in
                guard let view = self?.view else { return nil }
                let local = view.convert(point, from: nil)
                return CGPoint(x: local.x, y: view.bounds.height - local.y)
            },
            hasFocus: { [weak self] in
                guard let view = self?.view else { return false }
                return view.window?.firstResponder === view
            }
        )
    }

    /// Row by row: read as one selection, soft-wrapped rows come back joined.
    private func screenRows(whole: Bool) -> PastedImagesModel.Screen? {
        guard let surface, view?.window != nil, let cell = state.cellSize, cell.width > 0, cell.height > 0
        else { return nil }
        let size = ghostty_surface_size(surface)
        guard size.columns > 0, size.rows > 0 else { return nil }
        func text(from first: UInt32, to last: UInt32) -> String {
            let selection = ghostty_selection_s(
                top_left: ghostty_point_s(
                    tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT, x: 0, y: first),
                bottom_right: ghostty_point_s(
                    tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT,
                    x: UInt32(size.columns) - 1, y: last),
                rectangle: false)
            var text = ghostty_text_s()
            guard ghostty_surface_read_text(surface, selection, &text) else { return "" }
            defer { ghostty_surface_free_text(surface, &text) }
            return text.text_len > 0 ? String(cString: text.text) : ""
        }
        // This runs for every frame, and most screens show no label.
        let count = UInt32(size.rows)
        let shown = whole ? "" : text(from: 0, to: count - 1)
        let rows = whole || PastedImageLabels.markers.contains(where: shown.contains)
            ? (0..<count).map { text(from: $0, to: $0) } : []
        return PastedImagesModel.Screen(
            rows: rows, cell: CGSize(width: CGFloat(cell.width) / scale, height: CGFloat(cell.height) / scale),
            ground: { [weak self] in self?.frameColor(at: $0) })
    }

    /// Read off the frame on screen: libghostty has no call for a cell's
    /// background.
    private func frameColor(at point: CGPoint) -> PastedImagesModel.Ground? {
        guard let contents = view?.layer?.contents as CFTypeRef?, CFGetTypeID(contents) == IOSurfaceGetTypeID()
        else { return nil }
        let frame = unsafeDowncast(contents, to: IOSurfaceRef.self)
        guard IOSurfaceGetPixelFormat(frame) == kCVPixelFormatType_32BGRA else { return nil }
        let x = Int(point.x * scale), y = Int(point.y * scale)
        guard x >= 0, y >= 0, x < IOSurfaceGetWidth(frame), y < IOSurfaceGetHeight(frame),
              IOSurfaceLock(frame, .readOnly, nil) == kIOReturnSuccess
        else { return nil }
        defer { IOSurfaceUnlock(frame, .readOnly, nil) }
        let pixel = IOSurfaceGetBaseAddress(frame)
            .advanced(by: y * IOSurfaceGetBytesPerRow(frame) + x * 4)
            .assumingMemoryBound(to: UInt8.self)
        return PastedImagesModel.Ground(red: pixel[2], green: pixel[1], blue: pixel[0])
    }

    /// The cell the pointer is over, counted from the surface's top left.
    private var hoverCell: (column: Int, row: Int)?
    private var scannedMatch: (column: Int, row: Int, line: String, folder: String?, match: PaneLink.Match?)?

    private func noteHover(at position: CGPoint, in view: NSView) {
        guard let cell = state.cellSize, cell.width > 0, cell.height > 0 else {
            hoverCell = nil
            return
        }
        let next = (
            column: Int(position.x * scale) / cell.width,
            row: Int((view.bounds.height - position.y) * scale) / cell.height
        )
        hoverCell = next
        startLinkPoll()
    }

    /// Text moves under a pointer that does not, and libghostty says nothing
    /// a surface can hear when it does, so the row under the pointer is read
    /// again this often for as long as the pointer is over the pane.
    private static let linkPollInterval: Duration = .milliseconds(150)
    private var linkPoll: Task<Void, Never>?

    private func startLinkPoll() {
        guard linkPoll == nil else { return }
        linkPoll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.linkPollInterval)
                guard let self, self.hoverCell != nil else { break }
                self.view?.refreshLinkHover()
            }
            self?.linkPoll = nil
        }
    }

    /// The link under the pointer, by flock's own reading of the one row it
    /// is on (`PaneLink.match`). A link wrapped onto a second row is found
    /// only up to the wrap. The disk is asked only when the row's text, the
    /// cell or the pane's folder has changed since the last look.
    var hoveredMatch: PaneLink.Match? {
        guard let surface, let cell = hoverCell, cell.column >= 0, cell.row >= 0 else { return nil }
        let size = ghostty_surface_size(surface)
        guard size.columns > 0, cell.row < Int(size.rows) else { return nil }
        let row = UInt32(cell.row)
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT, x: 0, y: row),
            bottom_right: ghostty_point_s(
                tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT, x: UInt32(size.columns) - 1, y: row),
            rectangle: false)
        var text = ghostty_text_s()
        var line = ""
        if ghostty_surface_read_text(surface, selection, &text) {
            if text.text_len > 0 { line = String(cString: text.text) }
            ghostty_surface_free_text(surface, &text)
        }
        let folder = linkFolder?()
        if let scannedMatch, scannedMatch.column == cell.column, scannedMatch.row == cell.row,
           scannedMatch.line == line, scannedMatch.folder == folder {
            return scannedMatch.match
        }
        let found = PaneLink.match(
            inRow: line, column: cell.column, folder: folder, home: NSHomeDirectory(),
            handled: { NSWorkspace.shared.urlForApplication(toOpen: $0) != nil }, isRemoteMachine: isRemoteMachine
        ) {
            FileManager.default.fileExists(atPath: $0)
        }
        scannedMatch = (cell.column, cell.row, line, folder, found)
        return found
    }

    func link(for text: String?) -> PaneLink? {
        PaneLink.resolve(
            text, folder: linkFolder?(), home: NSHomeDirectory(),
            handled: { NSWorkspace.shared.urlForApplication(toOpen: $0) != nil }, isRemoteMachine: isRemoteMachine
        ) {
            FileManager.default.fileExists(atPath: $0)
        }
    }

    /// A file that opening would run (an app, or anything executable) is
    /// shown in Finder instead: the path came from whatever the pane's
    /// program printed, and a click on text must not start a program.
    func open(_ link: PaneLink) {
        switch link {
        case .web(let url):
            if (linkTrust?.trust ?? LinkTrust()).trusts(url) {
                NSWorkspace.shared.open(url)
            } else {
                askToOpen(url)
            }
        case .file(let url):
            // A pasted image's file is on this Mac whatever the pane's machine.
            guard !isRemoteMachine || pastedImages.holds(link) else { return }
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            let runs = isDirectory.boolValue
                ? NSWorkspace.shared.isFilePackage(atPath: url.path)
                : FileManager.default.isExecutableFile(atPath: url.path)
            if runs {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else {
                NSWorkspace.shared.open(url)
            }
        }
    }

    /// The first open of an address that reaches some other app. Its
    /// checkbox is the only way a scheme joins the trust list.
    private func askToOpen(_ url: URL) {
        guard let window = view?.window, let scheme = url.scheme?.lowercased(),
              let app = NSWorkspace.shared.urlForApplication(toOpen: url)
        else { return }
        let alert = NSAlert()
        alert.messageText = "Open this link in \(FileManager.default.displayName(atPath: app.path))?"
        alert.informativeText = String(url.absoluteString.prefix(Self.promptAddressLimit))
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Always open \(scheme) links"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            if alert.suppressionButton?.state == .on {
                self?.linkTrust?.trust(scheme)
            }
            NSWorkspace.shared.open(url)
        }
    }

    /// An address is a program's to print at any length, and an alert grows
    /// to fit its text.
    private static let promptAddressLimit = 300

    /// Asks libghostty what link sits under `event`'s point, as if Command
    /// were held: it reports a path or address match only under that
    /// modifier. The answer is in `reportedLink` by the time this returns,
    /// because `ghosttyHostAction` handles a main-thread hover report inline.
    /// `sendMousePosition` with the event's real modifiers undoes it.
    private func probeLink(at event: NSEvent) {
        guard let surface, let view else { return }
        let position = view.convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, position.x, view.bounds.height - position.y, GHOSTTY_MODS_SUPER)
    }

    func searchFor(_ needle: String) {
        perform(action: "search:\(needle)")
    }

    func navigateSearch(forward: Bool) {
        perform(action: forward ? "navigate_search:next" : "navigate_search:previous")
    }

    /// Closes the bar here as well as in libghostty: its own `END_SEARCH`
    /// answer is what closes it for Esc in the terminal, but a surface that is
    /// already gone never sends one.
    func endSearch() {
        perform(action: "end_search")
        search.close()
    }

    /// Runs one of libghostty's own keybind actions by name, e.g. `select_all`.
    @discardableResult
    func perform(action: String) -> Bool {
        guard let surface else { return false }
        return action.withCString { ptr in
            ghostty_surface_binding_action(surface, ptr, UInt(action.utf8.count))
        }
    }

    func applyColorScheme() {
        guard let surface else { return }
        ghostty_surface_set_color_scheme(surface, colorScheme)
        ghostty_surface_refresh(surface)
    }

    /// Tells herdr the pane's colors, which it answers a program's OSC 11 and
    /// `CSI ? 996 n` queries from: without it a program set to match its
    /// terminal never learns the theme and assumes dark.
    private func sendHostTheme() {
        let theme = HostTerminalTheme(colors: configuration.themeColors)
        guard let controlChannel, theme != sentHostTheme else { return }
        controlChannel.hostTheme(theme)
        sentHostTheme = theme
    }

    /// Restyles a LIVE surface: unlike `createSurface`'s one-time app-config
    /// swap, this pushes straight onto the surface that already exists via
    /// `ghostty_surface_update_config` (ghostty's own live-reload entry
    /// point -- see `Surface.zig`'s `updateConfig`, which only touches
    /// rendering-affecting state and never re-runs the surface's command),
    /// so a theme OR font-size change repaints every pane without tearing
    /// its bridge down. A font-size change recomputes the surface's cell
    /// size and, with it, its grid from the view's unchanged pixel size
    /// (`Surface.zig`'s `setFontSize` -> `setCellSize`); the resulting PTY
    /// winsize change reaches herdr through the bridge's SIGWINCH like any
    /// other. Ported from Herdglass's `TerminalSession.updateConfig`
    /// (BSL-1.1, attributed): push, then re-apply the light/dark scheme the
    /// same way `attach` does, since a config push does not imply one.
    @discardableResult
    func updateAppearance(_ colors: GhosttyThemeColors, fontSizePoints: Double, optionAsAlt: OptionAsAlt) -> Bool {
        configuration.themeColors = colors
        configuration.fontSizePoints = fontSizePoints
        configuration.optionAsAlt = optionAsAlt
        sendHostTheme()
        guard let surface else { return false }
        guard host.updateLiveConfig(
            surface: surface, colors: colors, commandArgv: configuration.commandArgv,
            fontFamily: TerminalFont.face, fontSizePoints: fontSizePoints, optionAsAlt: optionAsAlt
        ) else {
            return false
        }
        lastVerifiedGrid = nil
        applyColorScheme()
        requestRender()
        verifyExpectedGrid()
        return true
    }

    /// The two AppKit text commands libghostty has bindings for. Everything
    /// else the view suppresses or passes on.
    func performCommand(_ selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveToBeginningOfDocument(_:)):
            return perform(action: "scroll_to_top")
        case #selector(NSResponder.moveToEndOfDocument(_:)):
            return perform(action: "scroll_to_bottom")
        default:
            return false
        }
    }

    /// the surface's child process going away (for any reason -- the
    /// bridge exiting because the herdr binary could not be resolved, the
    /// control child dying before its first repaint, a crash) must not leave
    /// a cold pane's status card up forever waiting for a `first_frame` line
    /// that will now never arrive. Latching here reveals whatever the
    /// surface actually shows (even blank) instead; idempotent past the
    /// first call, same as every other path into `markFirstFrameReceived()`.
    /// `processAlive` true is libghostty asking to close a surface whose
    /// child still runs, which only the shell decides here.
    func handleCloseRequest(processAlive: Bool) {
        markFirstFrameReceived()
        if !processAlive { bridgeExited() }
    }

    /// libghostty reports a child's exit through `show_child_exited` first
    /// and, because the action callback claims every action, takes that as
    /// the exit having been shown: it writes no message, and an exit it reads
    /// as abnormal never reaches `close_surface_cb` at all.
    private func bridgeExited() {
        bridgeHasEnded = true
        reportBridgeEnded()
    }

    private func reportBridgeEnded() {
        guard !bridgeEndReported, let onBridgeEnded else { return }
        bridgeEndReported = true
        onBridgeEnded()
    }

    /// Surface-targeted actions. The window/tab/split ones are the shell's to
    /// decide -- this app draws what the server reports -- so they are
    /// dropped rather than handled.
    func handle(_ action: ghostty_action_s, text: String?) {
        switch action.tag {
        case GHOSTTY_ACTION_RENDER:
            requestRender()
        case GHOSTTY_ACTION_SHOW_CHILD_EXITED:
            markFirstFrameReceived()
            bridgeExited()
        case GHOSTTY_ACTION_SET_TITLE:
            state.title = text
        case GHOSTTY_ACTION_MOUSE_OVER_LINK:
            state.hoveredLinkURL = text
        case GHOSTTY_ACTION_OPEN_URL:
            if let link = link(for: text) {
                open(link)
            }
        case GHOSTTY_ACTION_MOUSE_SHAPE:
            view?.applyCursor(for: action.action.mouse_shape)
        case GHOSTTY_ACTION_MOUSE_VISIBILITY:
            let hidden = action.action.mouse_visibility == GHOSTTY_MOUSE_HIDDEN
            state.isMouseHidden = hidden
            view?.setCursorHidden(hidden)
        case GHOSTTY_ACTION_CELL_SIZE:
            state.cellSize = (
                width: Int(action.action.cell_size.width),
                height: Int(action.action.cell_size.height)
            )
        case GHOSTTY_ACTION_COPY_TITLE_TO_CLIPBOARD:
            let title = state.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let title, !title.isEmpty {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(title, forType: .string)
            }
        case GHOSTTY_ACTION_RING_BELL:
            NSSound.beep()
        case GHOSTTY_ACTION_OPEN_CONFIG:
            host.openConfig()
        case GHOSTTY_ACTION_START_SEARCH:
            search.open(needle: text)
        case GHOSTTY_ACTION_END_SEARCH:
            search.close()
        case GHOSTTY_ACTION_SEARCH_TOTAL:
            search.report(total: Int(action.action.search_total.total))
        case GHOSTTY_ACTION_SEARCH_SELECTED:
            search.report(selected: Int(action.action.search_selected.selected))
        case GHOSTTY_ACTION_SECURE_INPUT:
            // A password prompt in the pane asks for this, and it is the only
            // way to stop other processes seeing the keystrokes.
            switch action.action.secure_input {
            case GHOSTTY_SECURE_INPUT_ON:
                guard !secureEventInputEnabled else { break }
                EnableSecureEventInput()
                secureEventInputEnabled = true
            case GHOSTTY_SECURE_INPUT_OFF:
                guard secureEventInputEnabled else { break }
                DisableSecureEventInput()
                secureEventInputEnabled = false
            default:
                break
            }
        default:
            break
        }
    }

    /// The scale to report to libghostty. The window's own is the truthful
    /// one; the fallbacks only matter while the view is between windows.
    private var scale: CGFloat {
        view?.window?.backingScaleFactor
            ?? view?.window?.screen?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2
    }

    /// `ghostty_surface_new` returns null rather than throwing: libghostty
    /// builds a `CVDisplayLink` from the view's screen, so a view that is not
    /// on one yet (a locked screen counts) cannot have a surface. Callers
    /// check `surface`; `attach` retries on the next call.
    private func createSurface(in view: NSView) {
        guard let app = host.app else { return }
        // The one command a flock surface's child ever needs travels
        // through the app-config workaround, not through this struct's
        // `command` field below (see `GhosttyHost.configureNextSurface`'s
        // doc comment for why the field alone does nothing). This has to run
        // before `ghostty_surface_new`, not after: the surface reads the
        // app's config once, at creation.
        guard host.configureNextSurface(
            colors: configuration.themeColors, commandArgv: configuration.commandArgv,
            fontFamily: TerminalFont.face, fontSizePoints: configuration.fontSizePoints,
            optionAsAlt: configuration.optionAsAlt
        ) else { return }

        ghostty_app_set_color_scheme(app, colorScheme)

        var config = ghostty_surface_config_new()
        config.platform_tag = GHOSTTY_PLATFORM_MACOS
        config.platform = ghostty_platform_u(macos: ghostty_platform_macos_s(nsview: Unmanaged.passUnretained(view).toOpaque()))
        config.userdata = Unmanaged.passUnretained(self).toOpaque()
        config.scale_factor = Double(scale)
        config.context = GHOSTTY_SURFACE_CONTEXT_WINDOW

        configuration.workingDirectory.withOptionalCString { workingDirectory in
            config.working_directory = workingDirectory
            configuration.commandArgv.joined(separator: " ").withCString { command in
                config.command = command
                surface = ghostty_surface_new(app, &config)
            }
        }

        if let surface {
            ghostty_surface_set_color_scheme(surface, colorScheme)
        }
    }

    private func sendKeyEvent(_ event: NSEvent, action: ghostty_input_action_e, text: String?) {
        guard let surface else { return }
        var key = ghostty_input_key_s()
        key.action = action
        key.keycode = UInt32(event.keyCode)
        key.mods = translate(event.modifierFlags)
        key.consumed_mods = ghostty_surface_key_translation_mods(surface, key.mods)
        key.composing = false
        key.unshifted_codepoint = event.charactersIgnoringModifiers?.unicodeScalars.first?.value ?? 0

        if let text, !text.isEmpty {
            text.withCString { ptr in
                key.text = ptr
                _ = ghostty_surface_key(surface, key)
            }
        } else {
            key.text = nil
            _ = ghostty_surface_key(surface, key)
        }
    }

    private func displayID(of view: NSView) -> CGDirectDisplayID? {
        guard let screenNumber = view.window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return CGDirectDisplayID(screenNumber.uint32Value)
    }

    /// The theme's lightness, never the system appearance: a light theme in
    /// dark mode is still a light terminal to the programs in it.
    private var colorScheme: ghostty_color_scheme_e {
        HostTerminalTheme(colors: configuration.themeColors).isLight
            ? GHOSTTY_COLOR_SCHEME_LIGHT : GHOSTTY_COLOR_SCHEME_DARK
    }

    /// `.other` carries AppKit's own `buttonNumber`, so it goes through the
    /// shared table (`GhosttyMouseButtons`, unit-tested in `FlockCoreTests`).
    private func translate(_ button: GhosttySurfaceView.MouseButton) -> ghostty_input_mouse_button_e {
        switch button {
        case .left: return GHOSTTY_MOUSE_LEFT
        case .right: return GHOSTTY_MOUSE_RIGHT
        case .other(let number): return GhosttyMouseButtons.translate(buttonNumber: number)
        }
    }

    /// AppKit's flags mapped into `GhosttyKeyModifiers`, then through
    /// `GhosttyKeyMods.translate` (pure, unit-tested in `FlockCoreTests`)
    /// for the actual bit table.
    private func translate(_ flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
        var mods = GhosttyKeyModifiers()
        if flags.contains(.shift) { mods.insert(.shift) }
        if flags.contains(.control) { mods.insert(.control) }
        if flags.contains(.option) { mods.insert(.option) }
        if flags.contains(.command) { mods.insert(.command) }
        if flags.contains(.capsLock) { mods.insert(.capsLock) }
        return GhosttyKeyMods.translate(mods)
    }
}

private extension Optional where Wrapped == String {
    func withOptionalCString<T>(_ body: (UnsafePointer<CChar>?) -> T) -> T {
        switch self {
        case .none:
            return body(nil)
        case .some(let value):
            return value.withCString(body)
        }
    }
}
