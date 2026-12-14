import Foundation
import FlockCore

/// Adapts `GhosttyHost` to `SessionViewModel`'s renderer-agnostic
/// `GhosttyPaneFactory` seam: builds the bridge's argv (this same app
/// binary, re-invoked with `--bridge <target> --socket <path>`, per
/// `Sources/Flock/main.swift`'s dispatch) and asks the host for a session.
///
/// `--herdr-bin` carries the herdr binary the bridge is to spawn, resolved
/// here against the app's own resolved PATH (`ToolPath`) rather than left to
/// the bridge: libghostty gives a surface's PTY child this app's environment,
/// so a bridge in an app launched from Finder or the tray would look for herdr
/// on launchd's PATH and exit 2 with a dead pane. `FLOCK_HERDR_BIN` still
/// wins, so a scratch run can point the bridge at a patched herdr while the
/// installed one stays the default. Only a herdr this cannot resolve at all
/// leaves the bridge to its own `HERDR_BIN`/`PATH` fallback
/// (`ControlBridge.resolveHerdrBinary`).
@MainActor
final class GhosttyControlSurfaceFactory: GhosttyPaneFactory {
    private let host: GhosttyHost
    private let socketPath: String
    private let herdrBinaryOverride: String?
    private let themeColors: () -> GhosttyThemeColors
    /// The effective (fitted) font size, read once at surface creation the
    /// same way `themeColors` is: a later change flows through
    /// `GhosttySession.updateAppearance`, not back through a fresh `Launch`.
    private let fontSizePoints: () -> Double
    /// The effective Option-as-Alt setting, read once at surface creation the
    /// same way `fontSizePoints` is: a later change flows through
    /// `GhosttySession.updateAppearance`, not back through a fresh `Launch`.
    private let optionAsAlt: () -> OptionAsAlt
    /// Handed to the session rather than read here: unlike the others, the
    /// answer is wanted at wheel time, not at creation.
    private let scrollSpeed: () -> ScrollSpeed
    private let linkTrust: LinkTrustStore?
    private let isRemoteMachine: Bool
    private let remotePaste: RemotePasteTarget?

    init(
        host: GhosttyHost, socketPath: String,
        herdrBinaryOverride: String? = ProcessInfo.processInfo.environment["FLOCK_HERDR_BIN"],
        themeColors: @escaping () -> GhosttyThemeColors,
        fontSizePoints: @escaping () -> Double,
        optionAsAlt: @escaping () -> OptionAsAlt,
        scrollSpeed: @escaping () -> ScrollSpeed,
        linkTrust: LinkTrustStore? = nil,
        isRemoteMachine: Bool = false,
        remotePaste: RemotePasteTarget? = nil
    ) {
        self.host = host
        self.socketPath = socketPath
        self.herdrBinaryOverride = (herdrBinaryOverride?.isEmpty == false) ? herdrBinaryOverride : nil
        self.themeColors = themeColors
        self.fontSizePoints = fontSizePoints
        self.optionAsAlt = optionAsAlt
        self.scrollSpeed = scrollSpeed
        self.linkTrust = linkTrust
        self.isRemoteMachine = isRemoteMachine
        self.remotePaste = remotePaste
    }

    func makeSurface(
        for pane: PaneID, bridgeTarget: String, onUserInput: @escaping () -> Void,
        onClearRequested: @escaping () -> Void,
        onScreenActivity: @escaping (ScreenActivity) -> Void
    ) async -> any GhosttyPaneSurface {
        // `nil` when the FIFO cannot be created (`PaneControlChannel.init?`'s
        // documented failure case): the pane still resizes through its PTY,
        // but no mouse or scroll event reaches herdr, which is a user-visible
        // loss and so logged.
        let channel = PaneControlChannel()
        if channel == nil {
            FileHandle.standardError.write(Data("flock: failed to create control channel for pane \(pane.rawValue); mouse and scroll forwarding disabled for it\n".utf8))
        }
        // `nil` (`PaneStatusChannel.init?` failing) is graceful, unlike a nil
        // control channel: the pane simply never learns its mouse-capture
        // state, so every click takes the selection path -- the
        // pre-passthrough behavior -- rather than losing input entirely.
        let statusChannel = PaneStatusChannel()
        if statusChannel == nil {
            FileHandle.standardError.write(Data("flock: failed to create status channel for pane \(pane.rawValue); mouse passthrough disabled for it\n".utf8))
        }
        // Resolved per surface, not once at init: the PATH is fixed for the
        // process but a herdr installed or moved mid-session is found by the
        // next pane rather than only by the next launch.
        let herdrBinary = herdrBinaryOverride ?? ToolPath.resolve("herdr")
        if herdrBinary == nil {
            ToolPath.log.error("no herdr on the resolved PATH; pane \(pane.rawValue, privacy: .public) is left to the bridge's own lookup")
        }
        let argv = BridgeOptions.argv(
            executablePath: Bundle.main.executablePath ?? CommandLine.arguments[0],
            target: bridgeTarget,
            socketPath: socketPath,
            herdrBinary: herdrBinary,
            controlPipe: channel?.path,
            statusPipe: statusChannel?.path
        )
        let session = host.makeSession(
            paneID: pane,
            configuration: .init(
                commandArgv: argv, themeColors: themeColors(), fontSizePoints: fontSizePoints(),
                optionAsAlt: optionAsAlt()
            )
        )
        session.onUserInput = onUserInput
        session.linkTrust = linkTrust
        session.isRemoteMachine = isRemoteMachine
        session.remotePaste = remotePaste
        session.onClearRequested = onClearRequested
        session.onScreenActivity = onScreenActivity
        session.scrollSpeed = scrollSpeed
        session.controlChannel = channel
        session.statusChannel = statusChannel
        // without a status channel at all, the bridge has no way to
        // ever tell this session about a first frame -- the card would
        // otherwise wait forever for a signal that structurally cannot
        // arrive. Reveal immediately rather than leave the pane stuck.
        if statusChannel == nil {
            session.markFirstFrameReceived()
        }
        // a bridge that never gets as far as painting anything (herdr
        // binary unresolvable, the control child dying before its first
        // repaint, any other startup failure that stops short of the
        // `handleCloseRequest` callback) must not leave the card up forever
        // either -- whatever the surface shows once this fires (even a
        // blank ground) is still strictly more informative than a status
        // card frozen mid-attach. `markFirstFrameReceived()` is idempotent,
        // so this is a no-op on the ordinary path where a real frame (or the
        // close callback) already latched it well before 3s.
        Task { @MainActor [weak session] in
            try? await Task.sleep(for: .seconds(3))
            session?.firstFrameLatch.markReceivedByTimeout()
        }
        // Read on the main queue and apply synchronously: a capture line's
        // effect lands in the order the bridge wrote it, so an app toggling
        // mouse mode off then on can never end up applied on->off.
        statusChannel?.start(
            queue: .main,
            onFirstFrame: { [weak session] in
                MainActor.assumeIsolated {
                    session?.markFirstFrameReceived()
                }
            },
            onHoldLost: { [weak session] reason in
                MainActor.assumeIsolated {
                    session?.markHoldLost(reason)
                }
            }
        ) { [weak session] enabled, _ in
            MainActor.assumeIsolated {
                session?.setMouseCapture(enabled: enabled)
            }
        }
        return GhosttySessionSurfaceHandle(session: session)
    }
}

/// The concrete `GhosttyPaneSurface` conformance: wraps the real
/// `GhosttySession` so `SessionViewModel` (AppKit-free) can hold one behind
/// the protocol while the view layer downcasts back to this type to reach
/// `session` for hosting the `NSView` and pushing live theme updates.
///
/// `@unchecked Sendable`: `session` is a `let`, but `GhosttySession` itself
/// is `@MainActor`-isolated and mutable -- safe here only because every
/// touch of it, from any caller, goes through this type's own `@MainActor`
/// protocol methods or the view layer's `@MainActor` downcast, never off
/// the main actor.
final class GhosttySessionSurfaceHandle: GhosttyPaneSurface, @unchecked Sendable {
    let session: GhosttySession
    private var isDetached = false

    init(session: GhosttySession) {
        self.session = session
    }

    /// Drops flock's only strong reference to the session, AND -- since
    /// `GhosttySession.view` now holds its own view strongly, so a parked
    /// pane's surface survives its cell disappearing from SwiftUI -- breaks
    /// that retain cycle explicitly, by nilling `session.view` out. Without
    /// this, `session` and its view would keep each other alive forever once
    /// nothing outside the pair references either: `GhosttySurfaceView
    /// .session` is itself a strong reference back. Removing the view from
    /// its superview first is defensive: it is a no-op for the warm cap's
    /// own eviction (which only ever reaches an already-parked, already
    /// windowless pane), but a pane herdr closes while still VISIBLE reaches
    /// this same path too (`SessionViewModel.reconcileClosedPanes` does not
    /// check parked-ness), and that pane's view is still very much in a
    /// window at the moment this runs. The link lookup goes for the same
    /// reason: a view installs it, and whatever it captured must not hold the
    /// session, and so the bridge, past this point.
    func detach() async {
        isDetached = true
        session.view?.removeFromSuperview()
        session.view = nil
        session.linkFolder = nil
        session.stopScreenActivity()
    }

    /// Ignored once detached: SwiftUI can still update the old cell between
    /// a detach and its hierarchy going.
    func installLinkFolder(_ lookup: @escaping () -> String?) {
        guard !isDetached else { return }
        session.linkFolder = lookup
    }

    func park() {
        session.setOccluded(true)
        session.setParked(true)
    }

    func unpark() {
        session.setOccluded(false)
        session.setParked(false)
    }

    var isOnScreen: Bool { session.view?.window != nil }

    func releaseHerdrHold() {
        session.sendHold(.release)
    }

    func takeHerdrHold() {
        session.sendHold(.take)
    }

    func retarget(to terminal: TerminalID, taking: Bool) -> Bool {
        session.retarget(to: terminal, taking: taking)
    }

    var hasFirstFrame: Bool { session.hasFirstFrame }

    var holdLoss: HoldLossReason? { session.firstFrameLatch.holdLoss }

    var hasClaimedMouse: Bool { session.hasClaimedMouse }
    var programHasMouse: Bool { session.mouseCaptureEnabled }

    func rekey(to pane: PaneID) {
        session.paneID = pane
    }

    func onBridgeEnded(_ handler: @escaping () -> Void) {
        session.onBridgeEnded = handler
    }
}
