import AppKit
import FlockCore
import SwiftUI

extension View {
    /// A fill confined to this view's own frame. The shape-style `.background`
    /// extends into safe areas, and everything within the system title bar's
    /// height sits inside the top safe area, so that fill could paint up over
    /// the title bar.
    func boundedBackground<S: ShapeStyle>(_ style: S) -> some View {
        background(style, ignoresSafeAreaEdges: [])
    }
}

/// Takes the view's area out of the window's drag region. The system title
/// bar's height is the system's, not `ChromeMetrics.TitleBar.height`, so a
/// control near the top of the window can sit inside it, and a hosting view
/// reports `mouseDownCanMoveWindow` true: without an opt-out there, a press on
/// that control moves the window instead of reaching it. It never takes a hit itself, so every press
/// still lands on the SwiftUI content above it.
struct WindowDragExclusion: NSViewRepresentable {
    func makeNSView(context: Context) -> NonDraggableView { NonDraggableView() }
    func updateNSView(_ nsView: NonDraggableView, context: Context) {}
}

final class NonDraggableView: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The chrome title bar's own mouse handling. Content covers the system title
/// bar, so AppKit's double-click action never sees a click there: this view
/// performs the user's chosen double-click action itself and hands every other
/// press to the window drag.
struct TitleBarMouseArea: NSViewRepresentable {
    func makeNSView(context: Context) -> TitleBarMouseView { TitleBarMouseView() }
    func updateNSView(_ nsView: TitleBarMouseView, context: Context) {}
}

final class TitleBarMouseView: NSView {
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        guard event.clickCount == 2 else {
            window.performDrag(with: event)
            return
        }
        let defaults = UserDefaults.standard
        let action = TitleBarDoubleClickAction(
            action: defaults.string(forKey: TitleBarDoubleClickAction.actionKey),
            legacyMinimize: defaults.bool(forKey: TitleBarDoubleClickAction.legacyMinimizeKey)
        )
        switch action {
        case .zoom:
            window.performZoom(nil)
        case .fill:
            guard let screen = window.screen else { return }
            window.setFrame(screen.visibleFrame, display: true, animate: true)
        case .minimize:
            window.performMiniaturize(nil)
        case .doNothing:
            break
        }
    }
}

/// Publishes whether the window hosting this view is in a user-driven live
/// resize (the user dragging a window edge), from the moment the gesture
/// starts to the moment it ends.
struct WindowLiveResizeReporter: NSViewRepresentable {
    let report: (Bool) -> Void

    func makeNSView(context: Context) -> WindowLiveResizeObserverView {
        WindowLiveResizeObserverView(report: report)
    }

    func updateNSView(_ nsView: WindowLiveResizeObserverView, context: Context) {
        nsView.report = report
    }
}

/// Subscribed to the window this view is actually in, never to the
/// notification center at large: the Settings scene is a window of its own,
/// and its resize must not reach the pane canvas.
///
/// Leaving a window reports false as well as unsubscribing. AppKit sends the
/// end of a resize to the WINDOW, so a view pulled out of the hierarchy
/// mid-gesture (a tab switch, a layout update) would otherwise never hear it,
/// and whatever the report is holding open would stay open for good.
final class WindowLiveResizeObserverView: NSView {
    var report: (Bool) -> Void
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init(report: @escaping (Bool) -> Void) {
        self.report = report
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        unsubscribe()
        guard let window else {
            report(false)
            return
        }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSWindow.willStartLiveResizeNotification, object: window, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.report(true) }
            },
            center.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.report(false) }
            },
        ]
        // A view mounted into a window already being dragged has missed the
        // start notification for this gesture and gets no other one until it
        // ends.
        report(window.inLiveResize)
    }

    private func unsubscribe() {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers = []
    }
}

/// Merges the system title bar into the content so the window buttons sit on
/// `TitleBar`'s chrome with no system strip above it. `.windowStyle(.hiddenTitleBar)`
/// alone still leaves a title bar safe-area inset, so `MainWindow` also ignores
/// the top safe area, and the window's own background is painted so nothing
/// shows through before the first frame draws.
struct TitlebarConfigurator: NSViewRepresentable {
    let windowBg: Color

    func makeNSView(context: Context) -> TitlebarHostView {
        let view = TitlebarHostView()
        view.windowBg = NSColor(windowBg)
        return view
    }

    func updateNSView(_ nsView: TitlebarHostView, context: Context) {
        nsView.windowBg = NSColor(windowBg)
    }
}

final class TitlebarHostView: NSView {
    var windowBg: NSColor = .clear {
        didSet { configure() }
    }

    private let buttons = WindowButtonCentering(barHeight: ChromeMetrics.TitleBar.height)

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        configure()
    }

    private func configure() {
        guard let window else {
            buttons.detach()
            return
        }
        FlockWindow.content = window
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.styleMask.insert(.fullSizeContentView)
        window.backgroundColor = windowBg
        buttons.attach(to: window)
    }
}

/// flock's one content window, as its title bar last saw it. A reference, not
/// an identifier: SwiftUI owns `NSWindow.identifier` and keys its own window
/// bookkeeping on it.
@MainActor
enum FlockWindow {
    static weak var content: NSWindow?
    static weak var settings: NSWindow?

    /// SwiftUI's name for the Settings scene's window.
    static let settingsID = NSUserInterfaceItemIdentifier("com_apple_SwiftUI_Settings_window")

    static func isContent(_ window: NSWindow?) -> Bool {
        window != nil && window === content
    }
}

/// Keeps the standard window buttons vertically centered in a title bar
/// whose height is not the system's. AppKit lays the buttons out again on its own
/// schedule (a resize, a key change, leaving full screen), so each button's
/// own frame change is observed and corrected synchronously, before the pass
/// draws, as well as the window events that precede a relayout. AppKit can
/// also replace the buttons outright (a style mask change), so every pass
/// checks it is still observing the buttons the window has now. Full screen is
/// left alone: there the buttons live in the system's reveal bar.
@MainActor
final class WindowButtonCentering {
    private final class WeakButton {
        weak var button: NSButton?
        init(_ button: NSButton) { self.button = button }
    }

    private let barHeight: CGFloat
    private weak var window: NSWindow?
    nonisolated(unsafe) private var windowObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var buttonObservers: [NSObjectProtocol] = []
    private var observedButtons: [WeakButton] = []

    init(barHeight: CGFloat) {
        self.barHeight = barHeight
    }

    deinit {
        for observer in windowObservers + buttonObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func attach(to window: NSWindow) {
        guard self.window !== window else {
            apply()
            return
        }
        detach()
        self.window = window
        let center = NotificationCenter.default
        let windowEvents: [Notification.Name] = [
            NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
            NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
            NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
            NSWindow.didChangeBackingPropertiesNotification,
        ]
        for name in windowEvents {
            windowObservers.append(center.addObserver(forName: name, object: window, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.apply() }
            })
        }
        apply()
    }

    func detach() {
        for observer in windowObservers + buttonObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowObservers = []
        buttonObservers = []
        observedButtons = []
        window = nil
    }

    private func isObserving(_ buttons: [NSButton]) -> Bool {
        observedButtons.count == buttons.count && zip(observedButtons, buttons).allSatisfy { $0.button === $1 }
    }

    private func observe(_ buttons: [NSButton]) {
        let center = NotificationCenter.default
        for observer in buttonObservers {
            center.removeObserver(observer)
        }
        buttonObservers = buttons.map { button in
            button.postsFrameChangedNotifications = true
            return center.addObserver(forName: NSView.frameDidChangeNotification, object: button, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.apply() }
            }
        }
        observedButtons = buttons.map(WeakButton.init)
    }

    func apply() {
        guard let window else { return }
        let buttons = Self.buttons(of: window)
        if !isObserving(buttons) {
            observe(buttons)
        }
        guard !window.styleMask.contains(.fullScreen) else { return }
        for button in buttons {
            guard let container = button.superview else { continue }
            let y = Self.originY(
                buttonHeight: button.frame.height, barHeight: barHeight,
                containerHeight: container.bounds.height, containerIsFlipped: container.isFlipped
            )
            // The frame observer re-enters here on every move; an unchanged
            // origin is what ends that recursion.
            guard abs(button.frame.minY - y) > 0.01 else { continue }
            button.setFrameOrigin(NSPoint(x: button.frame.minX, y: y))
        }
    }

    static func buttons(of window: NSWindow) -> [NSButton] {
        [.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0) }
    }

    /// The button container is pinned to the window's top edge, so the bar's
    /// center is measured down from the container's top.
    static func originY(buttonHeight: CGFloat, barHeight: CGFloat, containerHeight: CGFloat, containerIsFlipped: Bool) -> CGFloat {
        let top = (barHeight - buttonHeight) / 2
        return containerIsFlipped ? top : containerHeight - top - buttonHeight
    }
}

/// Reports whether this view's window takes the keyboard, now and on every
/// change: it is key, or one of the app's panels (a popover, a picker) is,
/// which the user opened from it on purpose.
struct WindowKeyReporter: NSViewRepresentable {
    let report: (Bool) -> Void

    final class Probe: NSView {
        var report: (Bool) -> Void = { _ in }
        nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard window != nil else { return }
            let names: [Notification.Name] = [
                NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
            ]
            observers = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.sendSoon() }
                }
            }
            sendSoon()
        }

        /// Key moves in two steps, the window resigning before a panel
        /// becomes key, and mounting can land inside a SwiftUI update, where
        /// state must not change: both settle by the next turn.
        private func sendSoon() {
            Task { @MainActor [weak self] in self?.send() }
        }

        private func send() {
            guard let window else { return }
            report(window.isKeyWindow || (NSApp.isActive && NSApp.keyWindow is NSPanel))
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe(frame: .zero)
        probe.report = report
        return probe
    }

    func updateNSView(_ nsView: Probe, context: Context) {
        nsView.report = report
    }
}
