import AppKit
import Foundation
import FlockCore
import SwiftUI

/// Declares (dynamically; `Info.plist`'s `NSApplicationSupportsSecureRestorableState`
/// declares the same thing statically, for the earliest part of launch this
/// delegate is not yet installed for) that this app does not participate in
/// AppKit's secure-restorable-state scheme.
///
/// Also starts window-frame persistence, which `MainWindowFrameKeeper` then
/// owns. The frame is kept under a fixed literal `UserDefaults` key,
/// independent of the SwiftUI environment-modifier chain that made state
/// restoration itself unreliable (see `FlockApp.init`'s own trade-off
/// comment) -- `NSWindow`'s own `setFrameAutosaveName`/`saveFrame(usingName:)`
/// were tried first and empirically do NOT write anything under a custom name
/// for this window (confirmed: the call sites ran, with a valid
/// window/frame/name each time, and `defaults read` never showed the key;
/// `isRestorable = false` first did not unblock it either) -- this window's
/// frame keeps getting captured under SwiftUI's OWN type-encoded identifier
/// (`NSPersistentUIManager`-driven) instead, no matter what name this code
/// asks for. Plain `UserDefaults` read/write under an ordinary app-owned key
/// sidesteps whatever internal AppKit/SwiftUI interaction is intercepting
/// the classic autosave APIs, and is what `ApplePersistenceIgnoreState`
/// itself already round-trips through in this exact process.
@MainActor
final class FlockAppDelegate: NSObject, NSApplicationDelegate {
    private let windowFrame = MainWindowFrameKeeper()

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { false }

    /// Whether the SwiftUI window exists by the time either launch callback
    /// runs is not something the app gets to know, so the keeper is started
    /// from both and is built to be started twice.
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Native window tabs would put Show Tab Bar and Show All Tabs in the
        // View menu, beside flock's own tabs, which they know nothing of.
        NSWindow.allowsAutomaticWindowTabbing = false
        windowFrame.start()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        DispatchQueue.global(qos: .utility).async { ClipboardImageStaging.sweep() }
        let home = NSHomeDirectory()
        DispatchQueue.global(qos: .utility).async { _ = FlockOpenToken.readOrCreate(home: home) }
        windowFrame.start()
        FlockLinkOpener.launchFinished = true
    }

    /// Set by `FlockApp.init`, which runs before Launch Services delivers a
    /// link, cold launch included.
    static var onOpenURL: (@MainActor (URL) -> Void)?

    func application(_ application: NSApplication, open urls: [URL]) {
        urls.forEach { Self.onOpenURL?($0) }
    }

    /// Work the app's state owners register to finish before the process
    /// ends; the delegate cannot reach them itself.
    static var onTerminate: [@MainActor () -> Void] = []

    func applicationWillTerminate(_ notification: Notification) {
        windowFrame.save()
        Self.onTerminate.forEach { $0() }
    }
}

struct FlockApp: App {
    @NSApplicationDelegateAdaptor(FlockAppDelegate.self) private var appDelegate
    @State private var controller: ProfileSessionController<FlockSession>
    @State private var boardStore: BoardStore
    @State private var cswapStore = CswapStore()
    @State private var devBuildWatcher: DevBuildWatcher? = BuildFlavor.isDev ? DevBuildWatcher() : nil
    @State private var devRebuild: DevRebuild?
    @State private var herdProgressStore: HerdProgressStore
    @State private var herdrToolStore: HerdrToolStore
    @State private var herdrBuildStore: HerdrBuildStore
    @State private var serverPicker: ServerPicker
    @State private var profilePicker: ProfilePickerContext
    @State private var settingsTabSelection = SettingsTabSelection()
    /// Here rather than on the session, which every switch replaces.
    @State private var profileSwitcher = ProfileSwitcher()
    /// Here for the same reason: a switch's rebuild must not restart its loader.
    @State private var switchLoader = SwitchLoaderPresenter()
    /// The window's content is rebuilt on every switch, which reruns its
    /// tasks; the launch guard and first start belong to launch alone, since
    /// a switch has already asked and started its own session.
    @State private var launchSettled = false
    @State private var machinesSynced = false
    @State private var commandLineToolStore = CommandLineToolStore()
    #if FLOCK_SPARKLE
    @State private var updater = Updater()
    #endif

    private let defaultSocketPath: String

    init() {
        PopoverSnap.install()
        // The one setting that actually stops AppKit's legacy
        // `NSPersistentUIRestorationSupport` path (`_reopenWindowsAsNecessaryIncludingRestorableState`)
        // from running before this app's own window is ever created: a
        // window-restore attempt against ANY identifier this scene's own
        // modifier chain does not currently produce byte-for-byte resolves
        // to a null window with no error, and nothing then falls back to
        // creating a fresh default window -- a zero-window launch with no
        // crash and no visible error anywhere. `.restorationBehavior(.disabled)`
        // on the `WindowGroup` scene below and `FlockAppDelegate`'s
        // `applicationSupportsSecureRestorableState` are the documented,
        // forward-looking way to say the same thing, but both install too
        // late to preempt THIS specific legacy path (confirmed empirically:
        // neither stopped it). This is the equivalent of always launching
        // with `-ApplePersistenceIgnoreState YES`.
        //
        // The trade-off, stated plainly: full scene-CONTENT state
        // restoration is off for good, traded for a launch that never opens
        // zero windows. It also takes window FRAME persistence down with it
        // -- SwiftUI saves "NSWindow Frame <the same type-encoded
        // identifier>" as a side effect of the very restoration machinery
        // this disables, so this line alone would silently reset the
        // window to a default frame on every launch. `FlockAppDelegate`
        // restores that half itself, under a fixed literal `UserDefaults`
        // key independent of the modifier-chain identity that made
        // restoration itself unreliable -- see that type's own doc comment
        // for why plain `UserDefaults` is what does this rather than
        // `NSWindow`'s own `setFrameAutosaveName`/`saveFrame(usingName:)`.
        UserDefaults.standard.set(true, forKey: "ApplePersistenceIgnoreState")
        ChromeType.install()
        // Ahead of everything that resolves a tool, because the first pane's
        // bridge is handed the herdr binary it resolves and a reader that gets
        // there first has to wait for it.
        ToolPath.warm(reporting: ["herdr", "rt", "deck"] + HarnessRoster.known.map(\.binary))
        let home = NSHomeDirectory()
        let defaultSocketPath = HerdrServerAddress.defaultServer.socketPath(home: home)
        self.defaultSocketPath = defaultSocketPath
        let bundleID = Bundle.main.bundleIdentifier ?? "dev.mattstack.Flock"
        let environment = ProcessInfo.processInfo.environment
        let socketOverride = environment["HERDR_SOCKET_PATH"].flatMap { $0.isEmpty ? nil : $0 }
        let resnapshotInterval = Self.resnapshotInterval(from: environment)
        // Absent only when libghostty itself failed to initialize (see
        // `GhosttyHost.Failure`): every pane then stays in status-card mode
        // with no live attach at all, rather than the app failing to launch.
        let ghosttyHost = try? GhosttyHost()
        let boardStore = BoardStore()
        _boardStore = State(initialValue: boardStore)
        let herdProgressStore = HerdProgressStore()
        _herdProgressStore = State(initialValue: herdProgressStore)
        let bundleTag = MachineTunnelPaths.bundleTag(for: bundleID)
        MachineSources.sweepStaleDirectories(bundleTag: bundleTag)
        let controller = ProfileSessionController<FlockSession>(
            profiles: ProfileStore(
                bundleID: bundleID, defaultSocketPath: defaultSocketPath,
                machineSocketPath: { MachineSources.paths(for: $0, bundleTag: bundleTag).apiSocket }
            ),
            environment: ProfileSessionEnvironment(
                bundleID: bundleID,
                defaultSocketPath: defaultSocketPath,
                home: home,
                socketOverride: socketOverride,
                defaults: { suiteName in suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard },
                confirmAttach: { attachKey, targetLabel, stayLabel in
                    await FlockClientGuard.confirmAttach(
                        attachKey: attachKey, targetLabel: targetLabel,
                        defaultSocketPath: defaultSocketPath, stayLabel: stayLabel
                    )
                },
                register: { FlockClientGuard.register(attachKey: $0) },
                setChildSocket: { ToolPath.setHerdrSocket($0) },
                make: { context in
                    FlockSession(
                        context: context, ghosttyHost: ghosttyHost, board: boardStore,
                        herdProgress: herdProgressStore, resnapshotInterval: resnapshotInterval,
                        makeTunnel: { MachineSources.tunnel(for: $0, bundleTag: bundleTag) }
                    )
                }
            )
        )
        _controller = State(initialValue: controller)
        _profilePicker = State(initialValue: ProfilePickerContext(
            profiles: controller.profiles, isLocked: controller.isLocked,
            switchProfile: { await controller.switchTo(profileID: $0) },
            listMachines: { await MachineSources.list() }
        ))
        // These read the session through the controller each time, so none of
        // them holds on to one a switch has replaced.
        ghosttyHost?.onClipboardWrite = { text, paneID in
            controller.session.toastCenter.show(CopiedToastMessage.make(for: text), kind: .copied, in: paneID)
        }
        _devRebuild = State(
            initialValue: BuildFlavor.isDev ? DevRebuild(notice: { controller.session.toastCenter.show($0, kind: .info) }) : nil
        )
        FlockAppDelegate.onTerminate.append { controller.session.viewModel.flushPaneTitles() }
        FlockAppDelegate.onTerminate.append { controller.session.machineTunnel?.stopNow() }
        FlockAppDelegate.onOpenURL = { url in
            FlockLinkOpener.open(url, session: { controller.session }, board: boardStore)
        }
        let herdrToolStore = HerdrToolStore()
        _herdrToolStore = State(initialValue: herdrToolStore)
        _herdrBuildStore = State(initialValue: HerdrBuildStore(
            serverSocketPath: { controller.session.isRemoteMachine ? nil : controller.socketPath },
            onBinaryPathChanged: { herdrToolStore.recheckIfMissing() }
        ))
        _serverPicker = State(initialValue: ServerPicker(
            list: HerdrSessionLister.list,
            start: { HerdrServerLauncher.start(.named($0)) },
            choose: { await controller.changeServer(to: $0) },
            currentSocket: { controller.socketPath },
            isLocked: controller.isLocked,
            home: home,
            heldBy: { FlockClientGuard.holder(of: $0, defaultSocketPath: defaultSocketPath) },
            switchingTo: { controller.switchingTo },
            stop: { await HerdrSessionControl.stop(name: $0) },
            delete: { await HerdrSessionControl.delete(name: $0) }
        ))
    }

    private var session: FlockSession { controller.session }
    private var themeStore: ThemeStore { session.themeStore }
    private var terminalTextSizeStore: TerminalTextSizeStore { session.terminalTextSizeStore }
    private var rtModalSizeStore: RtModalSizeStore { session.rtModalSizeStore }
    private var topBarLabelStore: TopBarLabelStore { session.topBarLabelStore }
    private var paneAppearanceStore: PaneAppearanceStore { session.paneAppearanceStore }
    private var topBarOverlaySizeStore: TopBarOverlaySizeStore { session.topBarOverlaySizeStore }
    private var rtModalTextSizeStore: RtModalTextSizeStore { session.rtModalTextSizeStore }
    private var optionAsAltStore: OptionAsAltStore { session.optionAsAltStore }
    private var notificationLifetimeStore: NotificationLifetimeStore { session.notificationLifetimeStore }
    private var allWorkspacesModeStore: AllWorkspacesModeStore { session.allWorkspacesModeStore }
    private var missionBottomLineStore: MissionBottomLineStore { session.missionBottomLineStore }
    private var overviewReturnStore: OverviewReturnStore { session.overviewReturnStore }
    private var overviewInclusionStore: OverviewInclusionStore { session.overviewInclusionStore }
    private var oneTitleStore: OneTitleStore { session.oneTitleStore }
    private var agentCloseWarningStore: AgentCloseWarningStore { session.agentCloseWarningStore }
    private var linkTrustStore: LinkTrustStore { session.linkTrustStore }
    private var workspaceIdentityStore: WorkspaceIdentityStore { session.workspaceIdentityStore }
    private var rearrangeAfterMoveStore: RearrangeAfterMoveStore { session.rearrangeAfterMoveStore }
    private var startingFolderStore: StartingFolderStore { session.startingFolderStore }
    private var scrollSpeedStore: ScrollSpeedStore { session.scrollSpeedStore }
    private var railWidthStore: RailWidthStore { session.railWidthStore }
    private var sectionCollapseStore: SectionCollapseStore { session.sectionCollapseStore }
    private var toastCenter: ToastCenter { session.toastCenter }
    private var chatStore: ChatStore { session.chatStore }
    private var herdrStore: HerdrStore { session.herdrStore }
    private var viewModel: SessionViewModel { session.viewModel }
    private var undoJournal: UndoJournal { session.undoJournal }
    private var rearrangeMode: RearrangeMode { session.rearrangeMode }
    private var dragCoordinator: DragCoordinator { session.dragCoordinator }
    private var dividerDragCoordinator: DividerDragCoordinator { session.dividerDragCoordinator }
    private var commandPalette: CommandPaletteState { session.commandPalette }
    private var paletteRecents: PaletteRecentsStore { session.paletteRecents }
    private var workspaceSwitcher: WorkspaceSwitcher { session.workspaceSwitcher }
    private var tabSwitcher: TabSwitcher { session.tabSwitcher }

    private var navigator: JumpNavigator {
        JumpNavigator(viewModel: viewModel, drag: dragCoordinator, mode: allWorkspacesModeStore)
    }

    /// The empty pin on screen in Workspaces, which ⌘T and the launch keys
    /// open; under Overview or Arrange none is.
    private var shownEmptyPin: PinID? {
        dragCoordinator.isGridShown ? nil : viewModel.shownEmptyPin
    }

    /// The folder the start screen opens its workspace in while it is on
    /// screen, which ⌘T, ⌘N and the launch keys then use; read as the key
    /// lands, since it touches the disk.
    private func startScreenFolder() -> String? {
        guard !dragCoordinator.isGridShown, viewModel.showsStartScreen else { return nil }
        return startingFolderStore.startScreenFolder(home: NSHomeDirectory())
    }

    /// Overview and Arrange show no strip or rail, so the keys that create,
    /// close or step between tabs and workspaces would act on a selection
    /// nothing draws.
    private var gridShown: Bool { dragCoordinator.isGridShown }

    /// Undo reverses changes Overview never shows.
    private var overviewShown: Bool { navigator.isInMissionControl }

    private var viewTabs: ViewTabNavigator {
        ViewTabNavigator(drag: dragCoordinator, mode: allWorkspacesModeStore)
    }

    private var notRunningCopy: NoHerdrScreen.Copy {
        let copy = NoHerdrScreen.notRunning(for: session.address, isOverride: controller.isLocked)
        guard let herdrStartFailure = session.herdrStartFailure else { return copy }
        return NoHerdrScreen.Copy(headline: copy.headline, body: copy.body, hint: herdrStartFailure)
    }

    /// Nil off a machine session. A machine profile's window says only this
    /// about its connection, and never offers to start a local server.
    private var machineNotice: MachineNotice? {
        guard session.isRemoteMachine, let tunnel = session.machineTunnel,
              let label = session.profile.machine?.label else { return nil }
        let removed = controller.profiles.currentMachineMissing
        guard let text = MachineConnectionCopy.notice(
            label: label, tunnel: tunnel.state, store: viewModel.connectionState,
            local: session.localHerdrVersion?.version, remote: viewModel.model?.herdrVersion, removed: removed,
            tunnelUpGraceActive: session.machineConnection?.graceActive ?? false
        ) else { return nil }
        guard removed else { return MachineNotice(text: text) }
        return MachineNotice(text: text, action: .init(title: "Switch to Default") {
            Task { await controller.switchTo(profileID: FlockProfile.defaultID) }
        })
    }

    /// The dot the rail's picker and the profile switcher show for the
    /// current profile.
    private var currentProfileDot: ProfileConnectionDot? {
        guard session.isRemoteMachine else { return nil }
        if case .notRunning = viewModel.connectionState { return .attention }
        return .forMachine(hasNotice: machineNotice != nil)
    }

    /// A machine's server is fixed by herdr, and an override pins the window
    /// to its socket.
    private var canChangeServer: Bool {
        !controller.isLocked && !controller.profiles.current.isMachine
    }

    /// What the switch loader reads: the target while a switch tears the old
    /// session down, the current session otherwise. A server change names the
    /// server throughout, a profile switch the profile.
    private var switchLoaderSnapshot: SwitchLoaderPresenter.Snapshot {
        if let target = controller.switchingToServer {
            return SwitchLoaderPresenter.Snapshot(
                input: SwitchLoaderInput(
                    label: HerdrServerAddress(socketPath: target, home: NSHomeDirectory()).label, isMachine: false,
                    isDefaultProfile: session.profile.id == FlockProfile.defaultID, store: .connecting
                ),
                switchPending: true, generation: controller.generation
            )
        }
        if let target = controller.switchingToProfile {
            return SwitchLoaderPresenter.Snapshot(
                input: SwitchLoaderInput(
                    label: target.machine?.label ?? target.name, isMachine: target.isMachine,
                    isDefaultProfile: target.id == FlockProfile.defaultID, tunnel: .connecting, store: .connecting
                ),
                switchPending: true, generation: controller.generation
            )
        }
        let profile = session.profile
        return SwitchLoaderPresenter.Snapshot(
            input: SwitchLoaderInput(
                label: SwitchLoaderPresenter.label(
                    for: profile, serverLabel: session.address.label,
                    isRemoteMachine: session.isRemoteMachine, lastChangeWasServer: controller.lastChangeWasServer
                ),
                isMachine: session.isRemoteMachine,
                isDefaultProfile: profile.id == FlockProfile.defaultID,
                tunnel: session.machineTunnel?.state ?? .stopped,
                store: herdrStore.connection,
                tunnelUpGraceActive: session.machineConnection?.graceActive ?? false,
                currentMachineMissing: controller.profiles.currentMachineMissing
            ),
            switchPending: false, generation: controller.generation
        )
    }

    private var loaderBlocksInput: Bool { switchLoader.blocksInput && !showsMissingHerdr }

    private var showsMissingHerdr: Bool {
        HerdrAvailability.shouldShowMissingScreen(
            herdrBinaryFound: herdrToolStore.isFound, installOnScreen: herdrBuildStore.missingInstall != nil
        )
    }

    /// What the switch loader covers, and what shows through as it fades. A
    /// machine's server is not this Mac's to start, so only a local session
    /// gets the not-running screen.
    @ViewBuilder private var sessionContent: some View {
        if showsMissingHerdr {
            MissingHerdrScreen(theme: themeStore.active, store: herdrBuildStore)
        } else if case .notRunning = viewModel.connectionState, !session.isRemoteMachine {
            NoHerdrScreen(
                theme: themeStore.active, copy: notRunningCopy,
                primaryAction: NoHerdrScreen.startTitle(
                    for: session.address, isOverride: controller.isLocked, isStarting: session.isStartingHerdr
                ).map {
                    .init(title: $0, isDisabled: session.isStartingHerdr, perform: startHerdr)
                }
            )
        } else {
            KeyWindowTracking {
                MainWindow(
                    viewModel: viewModel,
                    sessionLabel: session.address.label,
                    herdrBuildStore: herdrBuildStore,
                    machineNotice: machineNotice
                )
            }
            .environment(\.machineFolderLister, machineFolderLister)
        }
    }

    private var machineFolderLister: MachineFolderLister? {
        guard session.isRemoteMachine, let machine = session.profile.machine else { return nil }
        return MachineFolderLister(target: machine.target)
    }

    /// Nil for a picked custom path: herdr only attaches to a custom socket,
    /// so only an override (which binds `herdr server` to its path) starts one.
    /// Nil for a machine, whose server is not this Mac's to start.
    private var startTarget: HerdrServerLauncher.Target? {
        if controller.isLocked { return .overrideSocket(session.socketPath) }
        if session.isRemoteMachine { return nil }
        switch session.address {
        case .defaultServer: return .defaultServer
        case .named(let name): return .named(name)
        case .custom: return nil
        }
    }

    /// The store is already retrying the socket, so a server that comes up is
    /// picked up by it; this only lets the button be pressed again if none did.
    private func startHerdr() {
        guard let startTarget else { return }
        let session = self.session
        session.herdrStartFailure = nil
        switch HerdrServerLauncher.start(startTarget) {
        case .success:
            session.isStartingHerdr = true
            Task {
                try? await Task.sleep(for: .seconds(10))
                guard session.isStartingHerdr, case .notRunning = session.viewModel.connectionState else { return }
                session.isStartingHerdr = false
                session.herdrStartFailure = "herdr didn't come up. Try running herdr in a terminal to see why."
            }
        case .failure(let failure):
            session.herdrStartFailure = failure.message
        }
    }

    var body: some Scene {
        WindowGroup("Flock") {
            ZStack {
                if !switchLoader.coversWindow || showsMissingHerdr {
                    sessionContent
                        .allowsHitTesting(!loaderBlocksInput)
                        .environment(\.profilePickerPresentsPopover, !loaderBlocksInput)
                }
                if let run = switchLoader.run, !showsMissingHerdr {
                    SwitchLoaderScreen(
                        theme: themeStore.active, run: run, isSettled: switchLoader.isSettled,
                        onSwitchToDefault: { Task { await controller.switchTo(profileID: FlockProfile.defaultID) } }
                    )
                }
            }
                .background(WindowKeySink(isActive: loaderBlocksInput && !switchLoader.coversWindow))
                .onChange(of: switchLoaderSnapshot, initial: true) { _, snapshot in switchLoader.update(snapshot) }
                // The rail's picker goes under the loader, so an open popover
                // closes rather than staying over it.
                .onChange(of: loaderBlocksInput) { profilePicker.isOpen = false }
                .overlay {
                    ProfileSwitcherOverlay(
                        theme: themeStore.active, switcher: profileSwitcher, profiles: controller.profiles,
                        isLocked: controller.isLocked, currentDot: currentProfileDot,
                        blocked: { [controller, profilePicker, profileSwitcher] in
                            SwitcherBlockers.window(
                                session: controller.session, profilePicker: profilePicker, profiles: profileSwitcher
                            ).blocks(.profiles)
                        },
                        choose: { [profilePicker] in profilePicker.choose($0) }
                    )
                }
                .overlay {
                    ServerSwitcherOverlay(
                        theme: themeStore.active, switcher: session.serverSwitcher, picker: serverPicker,
                        canChangeServer: canChangeServer,
                        currentSocket: { [controller] in controller.socketPath },
                        blocked: { [controller, profilePicker, profileSwitcher] in
                            SwitcherBlockers.window(
                                session: controller.session, profilePicker: profilePicker, profiles: profileSwitcher
                            ).blocks(.servers)
                        }
                    )
                }
                // Inside the `.id` below, so a rebuild runs it too: a switch
                // made from anywhere ends a switcher still up.
                .onChange(of: controller.profiles.currentID, initial: true) { _, id in
                    profileSwitcher.cancel()
                    profileSwitcher.note(currentProfile: id)
                }
                .onChange(of: controller.socketPath, initial: true) { _, socket in
                    guard canChangeServer else { return }
                    session.serverSwitcher.note(currentSocket: socket, home: NSHomeDirectory())
                }
                // Inside the `.id` below as well: two sessions whose connections
                // read the same never fire the connection change further down.
                .onAppear { herdrBuildStore.checkServer() }
                .environment(themeStore)
                .environment(terminalTextSizeStore)
                .environment(rtModalSizeStore)
                .environment(topBarLabelStore)
                .environment(paneAppearanceStore)
                .environment(topBarOverlaySizeStore)
                .environment(rtModalTextSizeStore)
                .environment(optionAsAltStore)
                .environment(railWidthStore)
                .environment(sectionCollapseStore)
                .environment(boardStore)
                .environment(cswapStore)
                .environment(devBuildWatcher)
                .environment(herdrBuildStore)
                .environment(settingsTabSelection)
                .environment(profilePicker)
                .environment(devRebuild)
                .environment(herdProgressStore)
                .environment(toastCenter)
                .environment(startingFolderStore)
                .environment(chatStore)
                .environment(session.chatSidebarStore)
                .environment(undoJournal)
                .environment(rearrangeMode)
                .environment(dragCoordinator)
                .environment(allWorkspacesModeStore)
                .environment(missionBottomLineStore)
                .environment(overviewInclusionStore)
                .environment(workspaceIdentityStore)
                .environment(dividerDragCoordinator)
                .environment(commandPalette)
                .environment(paletteRecents)
                .environment(workspaceSwitcher)
                .environment(tabSwitcher)
                .environment(session.agentSwitcher)
                .environment(profileSwitcher)
                .environment(session.serverSwitcher)
                .background(RearrangeKeyMonitorHost(rearrangeMode: rearrangeMode))
                .id(controller.generation)
                .task {
                    guard !launchSettled else { return }
                    launchSettled = true
                    // A switch can land while settle waits on a quitting
                    // Flock, and it starts its own session.
                    let generation = controller.generation
                    await FlockClientGuard.settle(attachKey: controller.attachKey, defaultSocketPath: defaultSocketPath)
                    guard controller.generation == generation else { return }
                    await controller.session.start()
                }
                .task {
                    guard !machinesSynced, let machines = await MachineSources.list() else { return }
                    machinesSynced = true
                    controller.profiles.syncMachines(machines)
                }
                .task { await boardStore.refresh() }
                .task { await cswapStore.refresh() }
                .task { devBuildWatcher?.start() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                    viewModel.appLeftFront()
                }
                .onChange(of: viewModel.externalFocusMoves) { navigator.followExternalFocus() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    viewModel.appCameToFront()
                    Task { await boardStore.refresh() }
                    Task { await cswapStore.refresh() }
                    herdrBuildStore.refresh()
                    herdrToolStore.recheckIfMissing()
                    devBuildWatcher?.check()
                }
                // herdr replaced by hand changes the binary under a row that
                // would otherwise keep describing the old one.
                .onChange(of: viewModel.model?.herdrVersion) { herdrBuildStore.refresh() }
                .onChange(of: herdrStore.connection) {
                    herdrBuildStore.checkServer()
                    if case .notRunning = herdrStore.connection { return }
                    session.isStartingHerdr = false
                    session.herdrStartFailure = nil
                }
        }
        .windowStyle(.hiddenTitleBar)
        // Declarative opt-out of SwiftUI's own scene-restoration bookkeeping
        // for this scene, alongside the two lower-level opt-outs above.
        .restorationBehavior(.disabled)
        // flock runs one main window: each GhosttySession's surface view can
        // live in only one window, and a second window pulls them out of the
        // first. A scene that claims a URL opens a window for it, even with
        // one already open, so `flock://` goes to
        // `FlockAppDelegate.application(_:open:)` alone. The price: a launch
        // by a link presents no window, and `FlockLinkOpener` asks for it.
        .handlesExternalEvents(matching: [])
        .commands {
            #if FLOCK_SPARKLE
            CheckForUpdatesCommands(updater: updater)
            #endif
            PasteboardCommands()
            ProfileCommands(picker: profilePicker, selection: settingsTabSelection)
            // Declared ahead of Chat: command menus take the menu bar in
            // declaration order.
            CommandMenu("Pane") {
                // The pane's own right-click rows, reachable from the keyboard
                // and aimed at the canvas's focused pane rather than at the
                // pane under the pointer.
                ForEach(FocusedPaneCommand.paneMenu, id: \.title) { command in
                    focusedPaneButton(command)
                }
                Divider()
                Button(ViewCommand.showInWorkspaces.title) { navigator.showInWorkspaces() }
                    .keyboardShortcut(ViewCommand.showInWorkspaces.shortcut)
                    .disabled(!navigator.canShowInWorkspaces)
                    .accessibilityIdentifier(ViewCommand.showInWorkspaces.accessibilityIdentifier)
                Divider()
                // Move and swap compile the plan the equivalent drag would,
                // through the same planner; focus is a click on the neighbor.
                ForEach(PaneDirectionCommand.families, id: \.title) { family in
                    Menu(family.title) {
                        ForEach(PaneDirectionCommand.commands(for: family.kind), id: \.title) { command in
                            Button(command.directionName) {
                                Task {
                                    switch command.kind {
                                    case .focus: await viewModel.focusNeighbor(toward: command.direction)
                                    case .move: await viewModel.moveFocusedPane(toward: command.direction)
                                    case .swap: await viewModel.swapFocusedPane(toward: command.direction)
                                    }
                                }
                            }
                            .keyboardShortcut(command.key, modifiers: command.modifiers)
                            // herdr's focused pane, which the rt modal does not hold.
                            .disabled(!viewModel.focusedPaneHasNeighbor(toward: command.direction) || viewModel.modalIsUp)
                            .accessibilityIdentifier(command.accessibilityIdentifier)
                        }
                    }
                }
                Divider()
                // Disabled under an agent, where ⌘1 and on reach the pane's
                // program as they did before.
                let canLaunch = shownEmptyPin != nil || (!gridShown && viewModel.showsStartScreen)
                    || LauncherSlots.target(on: viewModel) != nil
                Menu("Launch") {
                    ForEach(Array(LauncherSlots.current().enumerated()), id: \.element.id) { index, entry in
                        Button(LauncherSlots.title(for: entry)) {
                            // Read before the Task: the current event moves on.
                            let path: LauncherSlots.LaunchPath = LauncherSlots.menuActionCameFromKey ? .key : .menu
                            let pin = shownEmptyPin
                            let folder = startScreenFolder()
                            // A key only borrows the launcher that is drawn:
                            // otherwise it would type into a line in progress.
                            if pin == nil, folder == nil, path == .key,
                               dragCoordinator.isGridShown || !viewModel.focusedPaneShowsLauncher {
                                return NSSound.beep()
                            }
                            Task {
                                await LauncherSlots.launch(entry, via: path, emptyPin: pin, startScreenFolder: folder, on: viewModel)
                            }
                        }
                        // The first three digits are the View menu's, which
                        // dispatch here while the launcher shows; slots past
                        // them carry their own key.
                        .keyboardShortcut(
                            index < DigitKeyDispatch.viewDigits
                                ? nil : KeyboardShortcut(LauncherSlots.key(at: index), modifiers: .command)
                        )
                        .disabled(!canLaunch)
                        .accessibilityIdentifier("flock.pane.launch.\(entry.id)")
                    }
                }
                Divider()
                Button(RightClickToggle.title(for: viewModel.focusedPaneRightClickMode)) {
                    viewModel.toggleFocusedPaneRightClicks()
                }
                .keyboardShortcut("m", modifiers: [.command, .option])
                .disabled(viewModel.focusedPaneRightClickMode == nil)
                .accessibilityIdentifier("flock.pane.toggleRightClicks")
            }
            ChatCommands(
                chatStore: chatStore, viewModel: viewModel,
                rows: ChatMenuModel.rows(
                    isAvailable: chatStore.isAvailable, hasFocusedPane: viewModel.resolvedFocusedPaneID != nil,
                    isSignedIn: viewModel.resolvedFocusedPaneID.flatMap { chatStore.status(for: $0) }?.signedIn ?? false,
                    signOutIsBlocked: viewModel.resolvedFocusedPaneID.map { chatStore.signOutIsBlocked(for: $0) } ?? false,
                    viewerDisabledReason: chatStore.viewerDisabledReason
                )
            )
            // Creation's macOS home. It is also the only always-visible route
            // to it: the strip and rail take a plain click on their own empty
            // space, and the tab menu carries New Tab, but neither the strip
            // nor the rail draws a control the chrome design never had, save
            // the empty rail's New Workspace row.
            CommandGroup(replacing: .newItem) {
                Button(ViewCommand.newTab.title) {
                    let path: LauncherSlots.LaunchPath = LauncherSlots.menuActionCameFromKey ? .key : .menu
                    if let pin = shownEmptyPin {
                        Task { await EmptyPinLaunch.start(pin, with: ShellEntry.entry, via: path, on: viewModel) }
                        return
                    }
                    if let folder = startScreenFolder() {
                        Task { await StartScreenLaunch.start(with: ShellEntry.entry, via: path, in: folder, on: viewModel) }
                        return
                    }
                    guard let workspace = viewModel.selectedWorkspaceID else { return }
                    Task { await viewModel.createTab(in: workspace) }
                }
                .keyboardShortcut(ViewCommand.newTab.shortcut)
                .disabled(
                    (viewModel.selectedWorkspaceID == nil && shownEmptyPin == nil && !viewModel.showsStartScreen)
                        || viewModel.topBarOverlay.openPin != nil || gridShown
                )
                .accessibilityIdentifier(ViewCommand.newTab.accessibilityIdentifier)
                Button(ViewCommand.newWorkspace.title) {
                    if let folder = startScreenFolder() {
                        let path: LauncherSlots.LaunchPath = LauncherSlots.menuActionCameFromKey ? .key : .menu
                        Task { await StartScreenLaunch.start(with: ShellEntry.entry, via: path, in: folder, on: viewModel) }
                        return
                    }
                    Task { await viewModel.createWorkspace() }
                }
                .keyboardShortcut(ViewCommand.newWorkspace.shortcut)
                .disabled(viewModel.topBarOverlay.openPin != nil || gridShown)
                .accessibilityIdentifier(ViewCommand.newWorkspace.accessibilityIdentifier)
            }
            // Takes the system Close's ⌘W, which would close flock's only
            // window. While a modal is up it closes the modal, never a pane:
            // the pane behind the rt modal is the one its items are linked to,
            // and closing it would take them all down.
            // In any other window (Settings) ⌘W closes that window, the Close
            // item this group replaced; the items stay enabled for it.
            CommandGroup(replacing: .saveItem) {
                Button(FocusedPaneCommand.closePane.title) {
                    guard FlockWindow.isContent(NSApp.keyWindow) else {
                        NSApp.keyWindow?.performClose(nil)
                        return
                    }
                    if viewModel.modalIsUp {
                        Task { await viewModel.closeShownModal() }
                        return
                    }
                    guard let pane = viewModel.shownFocusedPaneID else { return }
                    Task { await FocusedPaneCommand.closePane.action.perform(paneID: pane, on: viewModel) }
                }
                .keyboardShortcut(FocusedPaneCommand.closePane.shortcut)
                .accessibilityIdentifier(FocusedPaneCommand.closePane.accessibilityIdentifier)
                Button(ViewCommand.closeTab.title) {
                    guard FlockWindow.isContent(NSApp.keyWindow) else { return }
                    guard let tab = viewModel.selectedTabID else { return }
                    Task { await viewModel.closeTab(tab) }
                }
                .keyboardShortcut(ViewCommand.closeTab.shortcut)
                .disabled(viewModel.selectedTabID == nil || viewModel.modalIsUp || gridShown)
                .accessibilityIdentifier(ViewCommand.closeTab.accessibilityIdentifier)
                Button(ViewCommand.closeWorkspace.title) {
                    guard FlockWindow.isContent(NSApp.keyWindow) else { return }
                    guard let workspace = viewModel.selectedWorkspaceID else { return }
                    Task { await viewModel.closeWorkspace(workspace) }
                }
                .keyboardShortcut(ViewCommand.closeWorkspace.shortcut)
                .disabled(viewModel.selectedWorkspaceID == nil || viewModel.modalIsUp || gridShown)
                .accessibilityIdentifier(ViewCommand.closeWorkspace.accessibilityIdentifier)
            }
            CommandGroup(before: .windowArrangement) {
                let railRows = viewModel.railSections(board: boardStore.names, herdProgress: herdProgressStore.progress)
                    .map { $0.navigationOrder { sectionCollapseStore.isCollapsed($0) } } ?? []
                let tabs = viewModel.tabsForSelectedWorkspace
                ForEach(StepCommand.allCases, id: \.self) { command in
                    let tab = command.isTab ? viewModel.neighborTab(step: command.step) : nil
                    let workspace = command.isTab ? nil : WrappingStep.neighbor(
                        of: viewModel.selectedWorkspaceID, in: railRows.map(\.workspaceID), step: command.step
                    )
                    Button(command.title) {
                        if let tab { Task { await viewModel.jumpToHerdr(tab: tab) } }
                        if let workspace { Task { await viewModel.jumpToHerdr(workspace: workspace) } }
                    }
                    .keyboardShortcut(command.key, modifiers: command.modifiers)
                    .disabled((tab == nil && workspace == nil) || viewModel.modalIsUp || gridShown)
                    .accessibilityIdentifier(command.accessibilityIdentifier)
                    if command == .nextTab { Divider() }
                }
                Divider()
                Menu("Go to Tab") {
                    ForEach(Array(tabs.prefix(GoToCommand.limit).enumerated()), id: \.element.tabID) { index, tab in
                        Button(viewModel.model.map { TabSwitcher.title(for: tab, in: $0) } ?? tab.label) {
                            Task { await viewModel.jumpToHerdr(tab: tab.tabID) }
                        }
                            .keyboardShortcut(GoToCommand.key(at: index), modifiers: GoToCommand.tabModifiers)
                            .disabled(viewModel.modalIsUp || gridShown)
                    }
                }
                .disabled(tabs.isEmpty)
                Menu("Go to Workspace") {
                    ForEach(Array(railRows.prefix(GoToCommand.limit).enumerated()), id: \.element.workspaceID) { index, row in
                        Button(row.title) { Task { await viewModel.jumpToHerdr(workspace: row.workspaceID) } }
                            .keyboardShortcut(GoToCommand.key(at: index), modifiers: GoToCommand.workspaceModifiers)
                            .disabled(viewModel.modalIsUp || gridShown)
                    }
                }
                .disabled(railRows.isEmpty)
                Divider()
            }
            CommandGroup(after: .sidebar) {
                Button(ViewCommand.commandPalette.title) { commandPalette.toggle() }
                    .keyboardShortcut(ViewCommand.commandPalette.shortcut)
                    // The rename field keeps ⌘K while it is open.
                    .disabled(viewModel.renameEditorIsOnScreen || !navigator.paletteSurface.opensPalette)
                    .accessibilityIdentifier(ViewCommand.commandPalette.accessibilityIdentifier)
                Divider()
                ThemeMenu(themeStore: themeStore)
                TerminalTextSizeMenu(
                    panes: terminalTextSizeStore, modal: rtModalTextSizeStore, shownModalKind: { viewModel.rt.modalItem?.kind }
                )
                OptionAsAltMenu(store: optionAsAltStore)
                ScrollSpeedMenu(store: scrollSpeedStore)
                Divider()
                ForEach(Array(ViewTab.allCases.enumerated()), id: \.element) { index, tab in
                    let command = ViewCommand.show(tab)
                    Button {
                        // Decided as the key lands, never by moving the key
                        // equivalent: a pane offering the launcher borrows
                        // the digit, and SwiftUI's menu refresh is not in
                        // the loop. A mouse pick of a view always means it.
                        // Overview and Arrange hide the panes, so no launcher
                        // is on screen to borrow the digit.
                        switch DigitKeyDispatch.decide(
                            launcherShowing: shownEmptyPin != nil
                                || (!dragCoordinator.isGridShown && (viewModel.focusedPaneShowsLauncher || viewModel.showsStartScreen)),
                            cameFromKey: LauncherSlots.menuActionCameFromKey, index: index
                        ) {
                        case .launch(let slot):
                            let slots = LauncherSlots.current()
                            guard slot < slots.count else { return viewTabs.choose(tab) }
                            let pin = shownEmptyPin
                            let folder = startScreenFolder()
                            Task {
                                await LauncherSlots.launch(slots[slot], via: .key, emptyPin: pin, startScreenFolder: folder, on: viewModel)
                            }
                        case .view, .none:
                            viewTabs.choose(tab)
                        }
                    } label: {
                        if viewTabs.selected == tab {
                            Label(command.title, systemImage: "checkmark")
                        } else {
                            Text(command.title)
                        }
                    }
                    .keyboardShortcut(command.shortcut)
                    .accessibilityIdentifier(command.accessibilityIdentifier)
                }
                Divider()
                // The only key into rearrange mode, and the same switch this
                // item's checkmark reflects.
                Button {
                    rearrangeMode.toggle()
                } label: {
                    if rearrangeMode.isToggled {
                        Label(ViewCommand.rearrangeMode.title, systemImage: "checkmark")
                    } else {
                        Text(ViewCommand.rearrangeMode.title)
                    }
                }
                .keyboardShortcut(ViewCommand.rearrangeMode.shortcut)
                .accessibilityIdentifier(ViewCommand.rearrangeMode.accessibilityIdentifier)
                Button {
                    dragCoordinator.toggleGrid()
                } label: {
                    if dragCoordinator.isGridShown {
                        Label(ViewCommand.allWorkspaces.title, systemImage: "checkmark")
                    } else {
                        Text(ViewCommand.allWorkspaces.title)
                    }
                }
                .keyboardShortcut(ViewCommand.allWorkspaces.shortcut)
                .accessibilityIdentifier(ViewCommand.allWorkspaces.accessibilityIdentifier)
                Divider()
                Button(ViewCommand.openOldestNotification.title) { navigator.openOldest() }
                    .keyboardShortcut(ViewCommand.openOldestNotification.shortcut)
                    .disabled(viewModel.attentionToasts.isEmpty)
                    .accessibilityIdentifier(ViewCommand.openOldestNotification.accessibilityIdentifier)
                // Only while a pane is focused in Overview, where the
                // terminal keeps Esc and these are the way out and onward.
                Button(ViewCommand.backToOverview.title) { navigator.backToOverview() }
                    .keyboardShortcut(ViewCommand.backToOverview.shortcut)
                    .disabled(!navigator.isFocusedInOverview)
                    .accessibilityIdentifier(ViewCommand.backToOverview.accessibilityIdentifier)
                Button(ViewCommand.openNextCard.title) { navigator.openNext() }
                    .keyboardShortcut(ViewCommand.openNextCard.shortcut)
                    .disabled(navigator.nextCard == nil)
                    .accessibilityIdentifier(ViewCommand.openNextCard.accessibilityIdentifier)
                // The only way to clear a "needs input" toast without
                // answering the pane or dismissing each one by hand.
                Button(ViewCommand.clearNotifications.title) { viewModel.clearAttentionToasts() }
                    .keyboardShortcut(ViewCommand.clearNotifications.shortcut)
                    .disabled(viewModel.attentionToasts.isEmpty)
                    .accessibilityIdentifier(ViewCommand.clearNotifications.accessibilityIdentifier)
                // Closes the group: the system appends Enter Full Screen with
                // an icon, and an icon in a group indents every row in it.
                Divider()
            }
            // Rename's macOS home, and the only route to the editor that is
            // not a double-click on the thing itself. It renames the
            // innermost selection, which is the same thing a double-click on
            // that surface would have renamed.
            CommandGroup(after: .pasteboard) {
                Button("Rename") { viewModel.beginRenameFromShortcut() }
                    .keyboardShortcut(.f2, modifiers: [])
                    .disabled(viewModel.renameShortcutTarget == nil)
                    .accessibilityIdentifier("flock.edit.rename")
            }
            CommandGroup(replacing: .undoRedo) {
                Button(undoJournal.undoLabel.map { "Undo \($0)" } ?? "Undo") {
                    Task { await undoJournal.undo() }
                }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(!undoJournal.canUndo || undoJournal.isBusy || overviewShown)
                .accessibilityIdentifier("flock.edit.undo")
                Button(undoJournal.redoLabel.map { "Redo \($0)" } ?? "Redo") {
                    Task { await undoJournal.redo() }
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!undoJournal.canRedo || undoJournal.isBusy || overviewShown)
                .accessibilityIdentifier("flock.edit.redo")
            }
        }

        Settings {
            FlockSettingsView(
                herdrBuildStore: herdrBuildStore,
                notificationLifetimeStore: notificationLifetimeStore,
                missionBottomLineStore: missionBottomLineStore,
                overviewReturnStore: overviewReturnStore,
                overviewInclusionStore: overviewInclusionStore,
                oneTitleStore: oneTitleStore,
                agentCloseWarningStore: agentCloseWarningStore,
                linkTrustStore: linkTrustStore,
                topBarLabelStore: topBarLabelStore,
                rearrangeAfterMoveStore: rearrangeAfterMoveStore,
                paneAppearanceStore: paneAppearanceStore,
                startingFolderStore: startingFolderStore,
                rtModalTextSizeStore: rtModalTextSizeStore,
                commandLineToolStore: commandLineToolStore,
                herdrVersion: viewModel.model?.herdrVersion,
                serverPicker: serverPicker,
                profiles: controller.profiles,
                isLocked: controller.isLocked,
                switchProfile: { await controller.switchTo(profileID: $0) },
                changeServer: { await controller.changeServer(to: $0) },
                isRemoteMachine: session.isRemoteMachine,
                listMachines: { await MachineSources.list() },
                selection: settingsTabSelection
            )
        }
        .windowResizability(.contentSize)
    }

    private func focusedPaneButton(_ command: FocusedPaneCommand) -> some View {
        Button(command.title(zoomed: viewModel.canvasFocusedPaneIsZoomed)) {
            guard let pane = viewModel.canvasFocusedPaneID else { return }
            Task { await command.action.perform(paneID: pane, on: viewModel) }
        }
        .keyboardShortcut(command.shortcut)
        .disabled(viewModel.canvasFocusedPaneID == nil)
        .accessibilityIdentifier(command.accessibilityIdentifier)
    }

    /// The store's own re-snapshot backstop is minutes wide, which is longer
    /// than any test can wait to watch it fire; `FLOCK_RESNAPSHOT_SECONDS`
    /// narrows it. An absent, unparseable or non-positive value leaves the
    /// store's default in place rather than inventing a substitute.
    private static func resnapshotInterval(from environment: [String: String]) -> Duration? {
        guard let raw = environment["FLOCK_RESNAPSHOT_SECONDS"], let seconds = Double(raw), seconds > 0 else {
            return nil
        }
        return .seconds(seconds)
    }
}

/// Marks its window, per window, while it is not key, so typing that would
/// land elsewhere is visible.
private struct KeyWindowTracking<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(ThemeStore.self) private var themeStore
    @State private var isKey = true

    var body: some View {
        content
            .overlay {
                if !isKey {
                    NotFocusedCue(theme: themeStore.active).transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.15), value: isKey)
            .background(WindowKeyReporter { isKey = $0 })
    }
}
