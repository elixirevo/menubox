// SPDX-License-Identifier: GPL-3.0-only
// MenuBox project-owned code. See LICENSE and TRADEMARKS.md for GPL section 7 terms.

import AppKit
import MacAppSettings
import MacAppOnboarding
import MacAppCore
import MacAppMainMenu
import ApplicationServices
import Carbon
import Combine
import CoreGraphics

private enum StatusItemLength {
    static let shown = NSStatusItem.squareLength
    static let hidden: CGFloat = 10_000
}

private enum HiddenBoxLayout {
    static let maxCaptureWidth: CGFloat = 520
    static let captureDelayNanoseconds: UInt64 = 120_000_000
    static let clickForwardInitialDelayNanoseconds: UInt64 = 280_000_000
    static let clickForwardRetryDelayNanoseconds: UInt64 = 100_000_000
    static let clickForwardMaxAttempts = 12
}

private enum ProxyTargetCacheTiming {
    static let launchWarmupDelays: [TimeInterval] = [0.35, 1, 2, 4, 8, 15]
    static let appChangeRefreshDelays: [TimeInterval] = [0.75, 2, 5, 10, 20]
    static let environmentRefreshDelays: [TimeInterval] = [1, 3]
    static let periodicRefreshInterval: TimeInterval = 5
}

private enum ApplicationActivationTiming {
    static let windowCheckDelays: [TimeInterval] = [0.08, 0.22, 0.4]
}

private enum MenuBoxHotKey {
    static let signature: OSType = 0x4D4E4258 // MNBX
    static let menuBarIconID: UInt32 = 1
    static let boxUIID: UInt32 = 2
}

private struct ApplicationWindowActivationResult {
    let hasWindows: Bool
    let didRaiseWindow: Bool
}

private func menuBoxHotKeyHandler(
    _ nextHandler: EventHandlerCallRef?,
    _ eventRef: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let eventRef, let userData else { return noErr }

    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        eventRef,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr, hotKeyID.signature == MenuBoxHotKey.signature else {
        return status
    }

    let controller = Unmanaged<MenuBoxController>.fromOpaque(userData).takeUnretainedValue()
    DispatchQueue.main.async {
        controller.handleKeyboardShortcut(id: hotKeyID.id)
    }
    return noErr
}

final class MenuBoxController: NSObject {
    private let updates: UpdateSettingsModel
    private let crashPreference: CrashReportingPreference?
    private var mainMenu: MainMenuController?
    private let store = SettingsStore()
    private let permissions = PermissionStore()
    private var hideWhenPermissionsReady = false
    private lazy var overlayManager = OverlayManager(store: store)

    private lazy var boxWindowController = BoxWindowController(settingsStore: store)
    private var settingsWindowController: SettingsWindowController?
    private var onboarding: MenuBoxOnboarding?
    private let agreement: TermsAgreementModel
    private let onReady: () -> Void
    private var didStart = false
    private var hasPresentedSetup = false
    private var suppressInitialPermissionSetup = false

    private var statusItem: NSStatusItem?
    private var tapeItem: NSStatusItem?
    private var markerPresentation: StatusItemMarkerPresentation?
    private var replicaRecovery = StatusItemReplicaRecovery()
    private var boxDisplayID: String?
    private var markerFrame: NSRect? {
        markerPresentation?.isHidden == true ? markerPresentation?.expandedFrame : tapeItem?.button?.window?.frame
    }
    private var isWorkspaceSuspended = false
    private var autoHideConfiguration: (enabled: Bool, delay: TimeInterval)?
    private lazy var autoHideScheduler = AutoHideScheduler(canHide: { [weak self] in
        guard let self else { return false }
        self.menuBarInteractions.refresh()
        return !self.isStopping && !self.isWorkspaceSuspended &&
            (!self.usesNativeHiding || !self.nativeHiding.isRestoring)
    }, hide: { [weak self] in self?.hideHiddenIcons() })
    private lazy var menuBarInteractions: MenuBarInteractionMonitor = {
        let monitor = MenuBarInteractionMonitor()
        monitor.targetAtPoint = { [weak self] in self?.directInteractionTarget(at: $0) }
        monitor.boxFrame = { [weak self] in self?.boxWindowController.interactionFrame }
        monitor.onChange = { [weak self] in self?.autoHideScheduler.setInteraction("pointer-and-popup", active: $0) }
        return monitor
    }()
    private var captureTask: Task<Void, Never>?
    private var hiddenMenuTask: Task<Void, Never>?
    private var pendingMenuPlacementRestore: (token: UUID, target: MenuBarProxyTarget, display: CGRect)?
    private var isHidden = false
    private var lastHidingNoticeID: String?
    private var usesNativeHiding: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27
    }
    private lazy var nativeHiding: NativeMenuBarHiding = {
        let hiding = NativeMenuBarHiding()
        hiding.setMarkerHidden = { [weak self] hidden in
            self?.markerPresentation?.setHidden(hidden)
        }
        hiding.onChange = { [weak self] hidden, error in
            guard let self else { return }
            self.isHidden = hidden
            if hidden, error == nil { self.lastHidingNoticeID = nil }
            self.statusItem?.button?.toolTip = error ?? "MenuBox"
            if let error { self.showHidingError(error) }
            if error == nil {
                self.renderCachedProxyTargetsIfBoxVisible()
                // The verified plan may now include an app whose icon appeared
                // after launch. Its AX inventory can be read while still hidden.
                self.refreshProxyTargetCache(updateVisibleBox: self.boxWindowController.isShowing)
            }
        }
        return hiding
    }()
    private var settingsCancellable: AnyCancellable?
    private var hotKeyEventHandler: EventHandlerRef?
    private var menuBarIconHotKey: EventHotKeyRef?
    private var boxUIHotKey: EventHotKeyRef?
    private var isRecordingShortcut = false
    private var proxyTargetScanTask: Task<Void, Never>?
    private var proxyTargetWarmupWorkItem: DispatchWorkItem?
    private var proxyTargetRefreshWorkItems: [DispatchWorkItem] = []
    private var proxyTargetPeriodicRefreshTimer: Timer?
    private var proxyTargetWarmupAttempt = 0
    private var targetInventory = MenuBarTargetInventory()
    private var cachedProxyTargets: [MenuBarProxyTarget] { targetInventory.targets }
    private var cachedProxyTargetsLoadedAt: Date?
    private var isStopping = false

    @MainActor
    init(updates: UpdateSettingsModel, agreement: TermsAgreementModel,
         crashPreference: CrashReportingPreference? = nil, onReady: @escaping () -> Void) {
        self.updates = updates
        self.agreement = agreement
        self.onReady = onReady
        self.crashPreference = crashPreference
        super.init()
    }

    deinit {
        hiddenMenuTask?.cancel()
        proxyTargetScanTask?.cancel()
        proxyTargetWarmupWorkItem?.cancel()
        proxyTargetRefreshWorkItems.forEach { $0.cancel() }
        proxyTargetPeriodicRefreshTimer?.invalidate()
        uninstallKeyboardShortcuts()
    }

    @MainActor
    func prepareForLaunch() {
        if showOnboardingIfNeeded() { hasPresentedSetup = true }
        else if agreement.allowsAppUse { onReady() }
    }

    @MainActor
    func start() {
        guard agreement.allowsAppUse, !didStart else { return }
        didStart = true
        NSLog("[MenuBox] Accessibility trusted=%d", ClickForwarder.accessibilityTrusted)
        boxWindowController.onForwardedClick = { [weak self] click, button in
            self?.handleBoxIconClick(click: click, button: button)
        }
        boxWindowController.onClose = { [weak self] in
            self?.hiddenMenuTask?.cancel()
        }
        boxWindowController.onMenuInteractionStarted = { [weak self] in
            self?.autoHideScheduler.setInteraction("box-menu", active: true)
        }
        boxWindowController.onMenuInteractionEnded = { [weak self] in
            self?.autoHideScheduler.setInteraction("box-menu", active: false)
            Task { @MainActor [weak self] in
                await self?.waitForMenuPlacementRestoration()
                self?.renderCachedProxyTargetsIfBoxVisible()
            }
        }

        do {
            mainMenu = try MainMenuController(configuration: .init(
                appName: "MenuBox",
                settings: { [weak self] in self?.openSettings() },
                about: { [weak self] in self?.openSettings(tab: .about) },
                help: { [weak self] in self?.openSettings(tab: .support) },
                sidebar: .sidebar(
                    isVisible: { [weak self] in self?.settingsWindowController?.navigation.isSidebarVisible ?? true },
                    isEnabled: { [weak self] in self?.settingsWindowController?.host.window?.isVisible == true },
                    toggle: { [weak self] in self?.settingsWindowController?.navigation.toggleSidebar() }
                )
            ))
            mainMenu?.install()
        } catch { NSLog("[MenuBox] Main menu unavailable: %@", error.localizedDescription) }
        configureMainStatusItem()
        configureTapeStatusItem()
        installKeyboardShortcuts()
        menuBarInteractions.start()
        updateAutoHideSettings()

        settingsCancellable = store.$settings
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.refreshKeyboardShortcuts()
                self?.updateAutoHideSettings()
            }

        // Setup has finished or was deferred after agreement; features may now start.
        startAutomaticHiding()

        startProxyTargetCacheWarmup()
        startProxyTargetPeriodicRefresh()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(applicationActivated),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(activeSpaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(runningApplicationsChanged),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil
        )

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(runningApplicationTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
        for notification in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(workspaceWillSleep(_:)),
                                                              name: notification, object: nil)
        }
        for notification in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                             NSWorkspace.sessionDidBecomeActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(workspaceDidWake(_:)),
                                                              name: notification, object: nil)
        }
        permissions.onNeedsSetup = { [weak self] in
            guard let self else { return }
            if !self.permissions.snapshot.isReady, self.usesNativeHiding, self.nativeHiding.wantsHidden {
                self.hideWhenPermissionsReady = true
            }
            self.hiddenMenuTask?.cancel()
            self.autoHideScheduler.cancel()
            self.menuBarInteractions.setEnabled(false)
            self.boxWindowController.close()
            if !self.suppressInitialPermissionSetup, self.onboarding?.isVisible != true {
                self.openSettings(tab: .permissions)
            }
        }
        permissions.onAccessRestored = { [weak self] in
            guard let self else { return }
            self.menuBarInteractions.setEnabled(self.store.settings.autoHideEnabled && !self.isWorkspaceSuspended)
            self.startProxyTargetCacheWarmup()
            if self.hideWhenPermissionsReady { self.hideHiddenIcons() }
        }
        suppressInitialPermissionSetup = hasPresentedSetup
        permissions.start()
        suppressInitialPermissionSetup = false
    }

    private func startAutomaticHiding() {
        if MenuBarHidingCompatibility.supportsSpacer {
            DispatchQueue.main.async { [weak self] in self?.hideHiddenIcons() }
        } else if usesNativeHiding {
            hideWhenPermissionsReady = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.hideWhenPermissionsReady else { return }
                self.permissions.refresh()
                if self.permissions.snapshot.isReady { self.hideHiddenIcons() }
            }
        }
    }

    private func configureMainStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: StatusItemLength.shown)
        item.autosaveName = "com.elixirevo.MenuBox.main"
        item.isVisible = true
        item.length = StatusItemLength.shown
        if let button = item.button {
            button.setAccessibilityIdentifier("MenuBox.main")
            button.image = StatusIconFactory.boxIcon()
            button.title = ""
            button.toolTip = "MenuBox"
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
    }

    private func configureTapeStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: StatusItemLength.shown)
        item.autosaveName = "com.elixirevo.MenuBox.tape"
        item.isVisible = true
        item.length = StatusItemLength.shown
        if let button = item.button {
            button.setAccessibilityIdentifier("MenuBox.marker")
            button.image = StatusIconFactory.tapeIcon()
            button.title = ""
            button.imagePosition = .imageOnly
            button.toolTip = "MenuBox marker: Command-drag to move, right-click to open menu"
            button.target = self
            button.action = #selector(tapeItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        tapeItem = item
        markerPresentation = StatusItemMarkerPresentation(item: item)
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            performBoxIconAction(store.settings.boxIconLeftClickAction)
            return
        }

        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            performBoxIconAction(store.settings.boxIconRightClickAction)
        } else if event.modifierFlags.contains(.option) {
            performBoxIconAction(.showBoxUI)
        } else {
            performBoxIconAction(store.settings.boxIconLeftClickAction)
        }
    }

    @objc private func tapeItemClicked(_ sender: NSStatusBarButton) {
        guard markerPresentation?.isHidden != true else { return }
        guard let event = NSApp.currentEvent else {
            return
        }

        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showContextMenu(from: sender)
        }
    }

    private func toggleHiddenIcons() {
        if isHidden || (usesNativeHiding && (nativeHiding.wantsHidden || nativeHiding.isRestoring)) {
            showHiddenIcons()
        } else {
            hideHiddenIcons()
        }
    }

    private func performBoxIconAction(_ action: BoxIconAction) {
        switch action {
        case .toggleHiddenIcons:
            toggleHiddenIcons()
        case .showBoxUI:
            showHiddenIconsBox()
        case .showHiddenIcons:
            showHiddenIcons()
        case .hideHiddenIcons:
            hideHiddenIcons()
        case .openSettings:
            openSettings()
        case .none:
            break
        }
    }

    fileprivate func handleKeyboardShortcut(id: UInt32) {
        guard didStart, store.settings.shortcutsEnabled else { return }

        switch id {
        case MenuBoxHotKey.menuBarIconID:
            toggleHiddenIcons()
        case MenuBoxHotKey.boxUIID:
            toggleHiddenIconsBox()
        default:
            break
        }
    }

    private func toggleHiddenIconsBox() {
        if boxWindowController.isShowing {
            boxWindowController.close()
        } else {
            showHiddenIconsBox()
        }
    }

    private func showHiddenIcons() {
        revealHiddenIcons()
        scheduleAutoHideIfNeeded()
    }

    private func revealHiddenIcons() {
        autoHideScheduler.cancel()
        menuBarInteractions.reset()
        captureTask?.cancel()
        captureTask = nil
        boxWindowController.close()

        revealMenuBarIcons()
    }

    private func revealMenuBarIcons() {
        lastHidingNoticeID = nil
        hiddenMenuTask?.cancel()
        try? NativeMenuBarPlacement.restore()
        hideWhenPermissionsReady = false
        if usesNativeHiding, !nativeHiding.show() { return }
        tapeItem?.length = StatusItemLength.shown
        isHidden = false
    }

    private func hideHiddenIcons() {
        lastHidingNoticeID = nil
        autoHideScheduler.cancel()
        menuBarInteractions.reset()
        captureTask?.cancel()
        captureTask = nil
        boxWindowController.close()
        try? NativeMenuBarPlacement.restore()

        if usesNativeHiding {
            permissions.refresh()
            guard permissions.snapshot.isReady else {
                hideWhenPermissionsReady = true
                openSettings(tab: .permissions)
                return
            }
            hideWhenPermissionsReady = false
            nativeHiding.hide()
            return
        }
        guard MenuBarHidingCompatibility.supportsSpacer else {
            revealMenuBarIcons()
            statusItem?.button?.toolTip = MenuBarHidingCompatibility.unavailableMessage
            if let frame = statusItem?.button?.window?.frame,
               let screen = MenuBarGeometry.screen(containing: NSPoint(x: frame.midX, y: frame.midY)) {
                boxWindowController.showProxyTargets(
                    anchorFrame: frame, screen: screen, proxyTargets: [],
                    statusText: MenuBarHidingCompatibility.unavailableMessage
                )
            }
            return
        }
        tapeItem?.length = StatusItemLength.hidden
        isHidden = true
    }

    func stop() {
        guard didStart else { return }
        isStopping = true
        autoHideScheduler.cancel()
        menuBarInteractions.stop()
        hiddenMenuTask?.cancel()
        try? NativeMenuBarPlacement.restore()
        proxyTargetScanTask?.cancel()
        proxyTargetPeriodicRefreshTimer?.invalidate()
        proxyTargetWarmupWorkItem?.cancel()
        proxyTargetRefreshWorkItems.forEach { $0.cancel() }
        permissions.stop()
        if usesNativeHiding { nativeHiding.stop() }
        tapeItem?.length = StatusItemLength.shown
    }

    private func scheduleAutoHideIfNeeded() {
        guard !isStopping, !isWorkspaceSuspended,
              (MenuBarHidingCompatibility.supportsSpacer || usesNativeHiding),
              store.settings.autoHideEnabled else { autoHideScheduler.cancel(); return }
        autoHideScheduler.arm(after: store.settings.autoHideDelaySeconds)
    }

    private func updateAutoHideSettings() {
        let enabled = store.settings.autoHideEnabled, delay = store.settings.autoHideDelaySeconds
        guard autoHideConfiguration?.enabled != enabled || autoHideConfiguration?.delay != delay else { return }
        autoHideConfiguration = (enabled, delay)
        menuBarInteractions.setEnabled(enabled && !isWorkspaceSuspended && ClickForwarder.accessibilityTrusted)
        if enabled, !isHidden || boxWindowController.isShowing { scheduleAutoHideIfNeeded() }
        else { autoHideScheduler.cancel() }
    }

    private func directInteractionTarget(at point: NSPoint) -> MenuBarProxyTarget? {
        guard !isHidden || boxWindowController.isShowing,
              let screen = MenuBarGeometry.screen(containing: point),
              let target = MenuBarProxyScanner.statusItem(at: point, in: MenuBarGeometry.menuBarRect(for: screen)),
              target.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        // The inventory contains the revealed section's owners. Limit direct
        // observation to those apps and shared menu-bar hosts, not arbitrary
        // desktop controls or the user's general application windows.
        guard cachedProxyTargets.contains(where: { $0.bundleIdentifier == target.bundleIdentifier }) ||
            NativeMenuBarPreferences.sharedSystemHosts.contains(target.bundleIdentifier) ||
            MenuBarProxyScanner.belongsToExtrasMenuBar(target) ||
            (usesNativeHiding && StatusItemEventRouter.visibleHostDestination(for: target,
                on: MenuBarGeometry.cgDisplayBounds(for: screen)) != nil) else { return nil }
        return target
    }

    private func installKeyboardShortcuts() {
        guard hotKeyEventHandler == nil else {
            refreshKeyboardShortcuts()
            return
        }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            menuBoxHotKeyHandler,
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &hotKeyEventHandler
        )
        if status != noErr {
            NSLog("[MenuBox] Failed to install hotkey handler: %d", status)
        }
        refreshKeyboardShortcuts()
    }

    private func refreshKeyboardShortcuts() {
        unregisterKeyboardShortcuts()
        guard hotKeyEventHandler != nil,
              !isRecordingShortcut,
              store.settings.shortcutsEnabled else {
            return
        }

        let menuBarShortcut = store.settings.menuBarIconShortcut
        let boxUIShortcut = store.settings.boxUIShortcut

        menuBarIconHotKey = registerKeyboardShortcut(
            menuBarShortcut,
            id: MenuBoxHotKey.menuBarIconID
        )

        if boxUIShortcut == menuBarShortcut {
            NSLog("[MenuBox] Box UI shortcut matches menu bar shortcut; skipping duplicate registration")
        } else {
            boxUIHotKey = registerKeyboardShortcut(
                boxUIShortcut,
                id: MenuBoxHotKey.boxUIID
            )
        }
    }

    private func setShortcutRecordingActive(_ active: Bool) {
        isRecordingShortcut = active
        if active {
            unregisterKeyboardShortcuts()
        } else {
            refreshKeyboardShortcuts()
        }
    }

    private func registerKeyboardShortcut(
        _ shortcut: KeyboardShortcutSetting,
        id: UInt32
    ) -> EventHotKeyRef? {
        var hotKeyRef: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: MenuBoxHotKey.signature, id: id)
        let status = RegisterEventHotKey(
            shortcut.keyCode,
            carbonModifierFlags(for: shortcut.modifiers),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if status != noErr {
            NSLog("[MenuBox] Failed to register shortcut %@: %d", shortcut.displayTitle, status)
            return nil
        }
        return hotKeyRef
    }

    private func unregisterKeyboardShortcuts() {
        if let hotKey = menuBarIconHotKey {
            UnregisterEventHotKey(hotKey)
            menuBarIconHotKey = nil
        }
        if let hotKey = boxUIHotKey {
            UnregisterEventHotKey(hotKey)
            boxUIHotKey = nil
        }
    }

    private func uninstallKeyboardShortcuts() {
        unregisterKeyboardShortcuts()
        if let handler = hotKeyEventHandler {
            RemoveEventHandler(handler)
            hotKeyEventHandler = nil
        }
    }

    private func carbonModifierFlags(for modifiers: ShortcutModifiers) -> UInt32 {
        var flags: UInt32 = 0
        if modifiers.contains(.command) {
            flags |= UInt32(cmdKey)
        }
        if modifiers.contains(.option) {
            flags |= UInt32(optionKey)
        }
        if modifiers.contains(.control) {
            flags |= UInt32(controlKey)
        }
        if modifiers.contains(.shift) {
            flags |= UInt32(shiftKey)
        }
        return flags
    }

    private lazy var contextMenu: NSMenu = {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(NSMenuItem(title: menuBoxLocalized("Open Settings"), action: #selector(openSettingsMenuAction), keyEquivalent: ","))
        let update = NSMenuItem(title: menuBoxLocalized("Check for Updates..."), action: #selector(checkForUpdatesMenuAction), keyEquivalent: "")
        update.identifier = NSUserInterfaceItemIdentifier("updates")
        menu.addItem(update)
        let automaticUpdates = NSMenuItem(title: menuBoxLocalized("Automatically Check for Updates"),
            action: #selector(toggleAutomaticUpdatesMenuAction), keyEquivalent: "")
        automaticUpdates.identifier = NSUserInterfaceItemIdentifier("automaticUpdates")
        menu.addItem(automaticUpdates)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: menuBoxLocalized("Quit MenuBox"), action: #selector(quitMenuAction), keyEquivalent: "q"))
        for item in menu.items where !item.isSeparatorItem { item.target = self }
        return menu
    }()

    private func showContextMenu(from button: NSStatusBarButton) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.updates.refreshAvailability()
            self.updates.refreshAutomaticChecks()
            self.contextMenu.items.first { $0.identifier?.rawValue == "updates" }?.isEnabled = self.updates.canCheckForUpdates
            if let automaticUpdates = self.contextMenu.items.first(where: { $0.identifier?.rawValue == "automaticUpdates" }) {
                automaticUpdates.isEnabled = self.updates.canChangeAutomaticChecks
                automaticUpdates.state = self.updates.automaticChecksEnabled == true ? .on : .off
            }
            self.contextMenu.popUp(positioning: nil, at: self.contextMenuAnchorPoint(for: button), in: button)
        }
    }

    private func contextMenuAnchorPoint(for button: NSStatusBarButton) -> NSPoint {
        guard let window = button.window else {
            return NSPoint(x: button.bounds.midX, y: button.bounds.minY - 4)
        }

        let windowFrame = window.frame
        let windowCenter = NSPoint(x: windowFrame.midX, y: windowFrame.midY)
        let screen = MenuBarGeometry.screen(containing: windowCenter)
        let menuBarBottom = screen.map { MenuBarGeometry.menuBarRect(for: $0).minY } ?? windowFrame.minY
        let screenPoint = NSPoint(x: windowFrame.midX, y: menuBarBottom - 3)
        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        let buttonPoint = button.convert(windowPoint, from: nil)

        return NSPoint(
            x: max(button.bounds.minX, min(button.bounds.maxX, buttonPoint.x)),
            y: buttonPoint.y
        )
    }

    @objc private func showHiddenIconsMenuAction() {
        showHiddenIcons()
    }

    @objc private func hideHiddenIconsMenuAction() {
        hideHiddenIcons()
    }

    @objc private func showHiddenIconsBoxMenuAction() {
        showHiddenIconsBox()
    }

    @objc private func refreshRangeMenuAction() {
        hideHiddenIcons()
    }

    @objc private func openSettingsMenuAction() {
        openSettings()
    }

    @objc private func checkForUpdatesMenuAction() {
        Task { @MainActor in await updates.checkForUpdates() }
    }

    @objc private func toggleAutomaticUpdatesMenuAction() {
        Task { @MainActor in
            // Apply after menu tracking; the model rechecks updater availability
            // and reads back the stored value if Sparkle rejects the change.
            updates.toggleAutomaticChecks()
            if updates.automaticChecksError != nil { openSettings(tab: .updates) }
        }
    }

    @objc private func quitMenuAction() {
        DispatchQueue.main.async { NSApplication.shared.terminate(nil) }
    }

    func openSettings(tab: SettingsTab? = nil) {
        Task { @MainActor [weak self] in self?.presentSettings(tab: tab) }
    }

    @MainActor
    private func presentSettings(tab: SettingsTab?) {
        guard didStart, agreement.allowsAppUse else { prepareForLaunch(); return }
        ensureSettingsController().show(tab: tab)
    }

    @MainActor
    func reopen() {
        guard didStart else { prepareForLaunch(); return }
        if !showOnboardingIfNeeded() { presentSettings(tab: nil) }
    }

    @MainActor @discardableResult
    private func showOnboardingIfNeeded(replay: Bool = false) -> Bool {
        if onboarding == nil {
            onboarding = MenuBoxOnboarding(permissions: ensureSettingsController().permissionModel,
                                          agreement: agreement, crashPreference: crashPreference,
                                          onClose: { [weak self] in
                guard let self, self.agreement.allowsAppUse else { return }
                self.onReady()
            })
        }
        return onboarding?.showIfNeeded(replay: replay) == true
    }

    @MainActor
    private func ensureSettingsController() -> SettingsWindowController {
        if settingsWindowController == nil {
            let actions = SettingsActions(
                showHiddenIcons: { [weak self] in self?.showHiddenIcons() },
                hideHiddenIcons: { [weak self] in self?.hideHiddenIcons() },
                setShortcutRecordingActive: { [weak self] active in
                    self?.setShortcutRecordingActive(active)
                },
                writeShortcut: { [weak self] target, shortcut in
                    guard let self else { throw MenuBoxSettingsError.unavailable }
                    try self.writeShortcut(shortcut, target: target)
                }
            )
            settingsWindowController = SettingsWindowController(
                store: store, permissions: permissions, updates: updates, actions: actions,
                crashPreference: crashPreference,
                showOnboarding: { [weak self] in self?.showOnboardingIfNeeded(replay: true) }
            )
        }
        return settingsWindowController!
    }

    private func writeShortcut(_ shortcut: KeyboardShortcutSetting, target: MenuBoxShortcutTarget) throws {
        // Probe Carbon before saving. Recording suspends the real registrations;
        // a failure leaves the old stored shortcut available when recording ends.
        unregisterKeyboardShortcuts()
        defer { refreshKeyboardShortcuts() }
        guard hotKeyEventHandler != nil,
              let candidate = registerKeyboardShortcut(shortcut, id: target == .menuBarIcon
                  ? MenuBoxHotKey.menuBarIconID : MenuBoxHotKey.boxUIID) else {
            throw MenuBoxSettingsError.shortcutUnavailable
        }
        UnregisterEventHotKey(candidate)
        store.update { settings in
            switch target {
            case .menuBarIcon: settings.menuBarIconShortcut = shortcut
            case .boxUI: settings.boxUIShortcut = shortcut
            }
        }
    }

    private func showHiddenIconsBox() {
        guard store.settings.boxUIEnabled else {
            return
        }

        guard ClickForwarder.accessibilityTrusted else {
            permissions.refresh()
            openSettings(tab: .permissions)
            return
        }

        boxDisplayID = MenuBarGeometry.screen(containing: NSEvent.mouseLocation)?.menuBoxDisplayId
        guard let anchorFrame = boxAnchorFrame,
              let tapeFrame = markerFrame,
              let screen = MenuBarGeometry.screen(containing: NSPoint(x: anchorFrame.midX, y: anchorFrame.midY)) else {
            return
        }

        autoHideScheduler.cancel()
        captureTask?.cancel()

        let cachedTargets = cachedProxyTargets(before: tapeFrame)
        let hasLoadedCache = cachedProxyTargetsLoadedAt != nil
        boxWindowController.showProxyTargets(
            anchorFrame: anchorFrame,
            screen: screen,
            proxyTargets: cachedTargets,
            statusText: hasLoadedCache ? nil : "Loading"
        )
        scheduleAutoHideIfNeeded()
        refreshProxyTargetCache(
            updateVisibleBox: true,
            retryWarmupIfEmpty: true
        )
        if usesNativeHiding { nativeHiding.environmentChanged(reason: "Box opened") }
    }

    private func startProxyTargetCacheWarmup() {
        proxyTargetWarmupWorkItem?.cancel()
        proxyTargetWarmupAttempt = 0
        scheduleProxyTargetCacheWarmupAttempt()
    }

    private func startProxyTargetPeriodicRefresh() {
        proxyTargetPeriodicRefreshTimer?.invalidate()
        let timer = Timer(timeInterval: ProxyTargetCacheTiming.periodicRefreshInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.repairMissingStatusItemReplicas()
            if self.usesNativeHiding { self.nativeHiding.environmentChanged(reason: "status item inventory") }
            self.refreshProxyTargetCache(
                updateVisibleBox: self.boxWindowController.isShowing,
                retryWarmupIfEmpty: true
            )
        }
        timer.tolerance = 1
        proxyTargetPeriodicRefreshTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func repairMissingStatusItemReplicas() {
        guard !isStopping, usesNativeHiding, nativeHiding.canRepairStatusItems,
              !boxWindowController.isMenuInteractionActive,
              !NSEvent.modifierFlags.contains(.command),
              let raw = try? NativeMenuBarSnapshot.captureUnresolved() else {
            replicaRecovery.resetObservation()
            return
        }
        guard let repair = replicaRecovery.repair(bars: raw.bars,
                  markerHidden: markerPresentation?.isHidden == true,
                  now: ProcessInfo.processInfo.systemUptime) else { return }
        if repair == .refreshIdentifiers {
            statusItem?.button?.setAccessibilityIdentifier("MenuBox.main")
            tapeItem?.button?.setAccessibilityIdentifier("MenuBox.marker")
            nativeHiding.recordMenuInteraction("refresh missing MenuBox control identifiers")
            nativeHiding.environmentChanged(reason: "status item identifiers refreshed")
            return
        }
        let markerHidden = markerPresentation?.isHidden == true
        let hostsByDisplay = raw.bars.sorted { $0.frame.minX < $1.frame.minX }.map { bar in
            "\(bar.id)=\(bar.items.filter { $0.bundle == NativeMenuBarPreferences.ownBundle }.count)"
        }.joined(separator: "; ")
        nativeHiding.recordMenuInteraction("repair unresolved MenuBox display replicas; markerHidden=\(markerHidden); hosts: " + hostsByDisplay)
        // Re-register only our own items, retaining their autosave names and
        // current collapsed state. Do not restart the system menu bar agent or
        // reveal any of the user's hidden applications.
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        if let tapeItem { NSStatusBar.system.removeStatusItem(tapeItem) }
        configureMainStatusItem()
        configureTapeStatusItem()
        markerPresentation?.setHidden(markerHidden)
        nativeHiding.environmentChanged(reason: "status item replicas repaired")
    }

    private var boxAnchorFrame: NSRect? {
        guard usesNativeHiding, let boxDisplayID,
              let screen = MenuBarGeometry.screen(displayId: boxDisplayID),
              let raw = try? NativeMenuBarSnapshot.captureUnresolved(),
              let bars = try? NativeMenuBarSnapshot.resolveControls(raw.bars,
                  markerHidden: markerPresentation?.isHidden == true),
              let frame = bars.flatMap(\.items).first(where: { item in
                  item.id == "MenuBox.main" && screen.frame.contains(
                      MenuBarGeometry.appKitPoint(fromQuartzPoint: CGPoint(x: item.frame.midX, y: item.frame.midY)))
              })?.frame else { return statusItem?.button?.window?.frame }
        let origin = MenuBarGeometry.appKitPoint(fromQuartzPoint: CGPoint(x: frame.minX, y: frame.maxY))
        return NSRect(origin: origin, size: frame.size)
    }

    private func scheduleProxyTargetCacheWarmupAttempt() {
        proxyTargetWarmupWorkItem?.cancel()
        guard proxyTargetCacheNeedsWarmup,
              proxyTargetWarmupAttempt < ProxyTargetCacheTiming.launchWarmupDelays.count else {
            return
        }

        let delay = ProxyTargetCacheTiming.launchWarmupDelays[proxyTargetWarmupAttempt]
        proxyTargetWarmupAttempt += 1

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.proxyTargetCacheNeedsWarmup else { return }
            self.refreshProxyTargetCache(
                updateVisibleBox: false,
                retryWarmupIfEmpty: true
            )
        }
        proxyTargetWarmupWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func scheduleProxyTargetCacheRefreshes(delays: [TimeInterval]) {
        proxyTargetRefreshWorkItems.forEach { $0.cancel() }
        proxyTargetRefreshWorkItems = delays.map { delay in
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if self.usesNativeHiding { self.nativeHiding.environmentChanged(reason: "delayed item registration") }
                self.refreshProxyTargetCache(
                    updateVisibleBox: self.boxWindowController.isShowing,
                    retryWarmupIfEmpty: true
                )
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
            return workItem
        }
    }

    private func refreshProxyTargetCache(
        updateVisibleBox: Bool,
        retryWarmupIfEmpty: Bool = false
    ) {
        guard !isStopping, proxyTargetScanTask == nil, ClickForwarder.accessibilityTrusted else {
            return
        }
        let excludedPID = ProcessInfo.processInfo.processIdentifier
        let runningApplications = MenuBarProxyScanner.runningApplicationInfo(
            excludingProcessIdentifier: excludedPID
        )
        let startedAt = Date()

        proxyTargetScanTask = Task { [weak self] in
            let worker = Task.detached(priority: updateVisibleBox ? .userInitiated : .utility) {
                MenuBarProxyScanner.scanStatusItems(
                    runningApplications: runningApplications
                )
            }
            let scan = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })

            guard !Task.isCancelled else { return }

            await MainActor.run { [weak self] in
                guard let self, !self.isStopping else { return }
                self.proxyTargetScanTask = nil
                let owners = RunningApplicationIndex.make(
                    MenuBarProxyScanner.runningApplicationInfo(excludingProcessIdentifier: excludedPID),
                    pid: { $0.processIdentifier }, bundle: { $0.bundleIdentifier }).mapValues(\.bundleIdentifier)
                self.targetInventory.merge(scan.targets, runningOwners: owners, completeOwners: scan.completeOwners,
                    preservingApplications: self.usesNativeHiding ? self.nativeHiding.hiddenApplications : [])
                self.cachedProxyTargetsLoadedAt = Date()
                NSLog(
                    "[MenuBox] Proxy inventory scanned %ld targets; retained %ld in %.1fms",
                    scan.targets.count, self.cachedProxyTargets.count,
                    Date().timeIntervalSince(startedAt) * 1000
                )

                if retryWarmupIfEmpty {
                    if self.proxyTargetCacheNeedsWarmup {
                        self.scheduleProxyTargetCacheWarmupAttempt()
                    } else {
                        self.proxyTargetWarmupWorkItem?.cancel()
                    }
                }

                // Resolve membership and the anchor now, not from coordinates
                // captured before this asynchronous scan or a display change.
                self.renderCachedProxyTargetsIfBoxVisible()
            }
        }
    }

    private func cachedProxyTargets(before tapeFrame: NSRect) -> [MenuBarProxyTarget] {
        if usesNativeHiding {
            if nativeHiding.isHidden || nativeHiding.isRestoring {
                return targetInventory.selected(applications: nativeHiding.hiddenApplications)
            }
            // Share the same hosted section and multi-display validation as the
            // hiding backend. Overflow AX coordinates cannot classify membership.
            guard !nativeHiding.isTransitioning,
                  let snapshot = try? NativeMenuBarSnapshot.capture(),
                  let plan = try? snapshot.plan() else { return [] }
            return targetInventory.selected(applications: plan.applicationKeys)
        }
        return cachedProxyTargets
            .filter { $0.appKitFrame.maxX <= tapeFrame.minX + 1 }
            .sorted { $0.appKitFrame.minX < $1.appKitFrame.minX }
    }

    private func removeProxyTargets(processIdentifier: pid_t) {
        guard processIdentifier > 0 else { return }
        let oldCount = cachedProxyTargets.count
        targetInventory.remove(processIdentifier: processIdentifier)
        guard cachedProxyTargets.count != oldCount else { return }

        cachedProxyTargetsLoadedAt = Date()
        renderCachedProxyTargetsIfBoxVisible()
    }

    private func renderCachedProxyTargetsIfBoxVisible() {
        guard !isStopping, boxWindowController.isShowing,
              pendingMenuPlacementRestore == nil,
              !boxWindowController.isMenuInteractionActive,
              let anchorFrame = boxAnchorFrame,
              let tapeFrame = markerFrame,
              let screen = MenuBarGeometry.screen(containing: NSPoint(x: anchorFrame.midX, y: anchorFrame.midY)) else {
            return
        }

        boxWindowController.refreshProxyTargets(
            anchorFrame: anchorFrame,
            screen: screen,
            proxyTargets: cachedProxyTargets(before: tapeFrame)
        )
    }

    private var proxyTargetCacheNeedsWarmup: Bool {
        if cachedProxyTargets.isEmpty { return true }
        guard usesNativeHiding, nativeHiding.isHidden else { return false }
        return !nativeHiding.hiddenApplications.isSubset(of: Set(cachedProxyTargets.map(\.bundleIdentifier)))
    }

    private func isQuitMenuSelection(_ selection: MenuBarProxyMenuSelection) -> Bool {
        let titles = (selection.path + [selection.item.title])
            .map { normalizedMenuCommandTitle($0) }
            .filter { !$0.isEmpty }

        return titles.contains { title in
            let localizedQuit = "\u{C885}\u{B8CC}"
            let localizedClose = "\u{B05D}\u{B0B4}\u{AE30}"
            return title == "quit" ||
                title.hasPrefix("quit ") ||
                title == "exit" ||
                title.hasPrefix("exit ") ||
                title == localizedQuit ||
                title.hasSuffix(" \(localizedQuit)") ||
                title == localizedClose ||
                title.hasSuffix(" \(localizedClose)")
        }
    }

    private func normalizedMenuCommandTitle(_ title: String) -> String {
        title
            .replacingOccurrences(of: "\u{2026}", with: "")
            .replacingOccurrences(of: "...", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private func hiddenIconsCaptureRect(tapeFrame: NSRect, screen: NSScreen) -> NSRect {
        let menu = MenuBarGeometry.menuBarRect(for: screen)
        let right = max(menu.minX, min(menu.maxX, tapeFrame.minX - 2))
        let left = max(menu.minX, right - HiddenBoxLayout.maxCaptureWidth)
        return NSRect(x: left, y: menu.minY, width: max(1, right - left), height: menu.height)
    }

    private func handleBoxIconClick(click: MenuBarProxyClick, button: CGMouseButton) {
        switch button {
        case .left:
            guard let target = click.target else {
                boxWindowController.showStatus(menuBoxLocalized("No icon was selected. Please try again."))
                scheduleAutoHideIfNeeded()
                return
            }
            activateTargetApplication(target)
        case .right:
            forwardClickToMenuBar(click: click, button: button)
        default:
            forwardClickToMenuBar(click: click, button: button)
        }
    }

    private func forwardClickToMenuBar(click: MenuBarProxyClick, button: CGMouseButton) {
        if let target = click.target { menuBarInteractions.observe(target) }
        guard ClickForwarder.accessibilityTrusted else {
            permissions.refresh()
            openSettings(tab: .permissions)
            return
        }

        autoHideScheduler.cancel()

        if usesNativeHiding || !click.revealBeforeForwarding {
            guard let target = click.target else {
                boxWindowController.showStatus(menuBoxLocalized("No icon was selected. Please try again."))
                scheduleAutoHideIfNeeded()
                return
            }

            openHiddenStatusItemMenu(for: target, anchorPoint: click.menuAnchorPoint)
            return
        }

        revealMenuBarIcons()

        captureTask?.cancel()
        captureTask = Task { [weak self] in
            guard let self else { return }
            var target: MenuBarProxyTarget?

            for attempt in 0..<HiddenBoxLayout.clickForwardMaxAttempts {
                let delay = attempt == 0
                    ? HiddenBoxLayout.clickForwardInitialDelayNanoseconds
                    : HiddenBoxLayout.clickForwardRetryDelayNanoseconds
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled else { return }

                target = await MainActor.run {
                    self.liveTarget(for: click)
                }

                if target != nil {
                    break
                }
            }

            let resolvedTarget = target
            _ = await MainActor.run {
                let targetForClick = resolvedTarget ?? self.visibleFallbackTarget(for: click)
                let point = targetForClick?.appKitClickPoint ?? click.appKitPoint
                guard self.isVisibleMenuBarPoint(point) else {
                    NSLog("[MenuBox] Proxy click target is not visible after reveal point=%@", NSStringFromPoint(point))
                    self.boxWindowController.showStatus(menuBoxLocalized("The selected icon could not be found. Please try again."))
                    return ClickForwarder.ForwardResult.failed
                }

                if let targetForClick {
                    self.menuBarInteractions.observe(targetForClick)
                    NSLog("[MenuBox] Forwarding native proxy click to target role=%@ title=%@ description=%@ point=%@", targetForClick.role, targetForClick.title, targetForClick.description, NSStringFromPoint(point))
                } else {
                    NSLog("[MenuBox] Forwarding native proxy click without AX target point=%@", NSStringFromPoint(point))
                }

                let result = ClickForwarder.postClick(at: point, button: button, target: targetForClick)
                let targetName = targetForClick?.displayName ?? "Point"
                self.boxWindowController.showStatus("\(result.title): \(targetName)")
                return result
            }

            await MainActor.run {
                self.scheduleAutoHideIfNeeded()
            }
        }
    }

    private func openHiddenStatusItemMenu(for target: MenuBarProxyTarget, anchorPoint: NSPoint?) {
        menuBarInteractions.observe(target)
        autoHideScheduler.cancel()
        let previous = hiddenMenuTask
        previous?.cancel()
        boxWindowController.beginMenuInteraction()
        boxWindowController.showStatus(String(format: menuBoxLocalized("Opening menu: %@"), target.displayName))
        hiddenMenuTask = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            await self.waitForMenuPlacementRestoration()
            guard !Task.isCancelled else { return }
            self.boxWindowController.beginMenuInteraction()
            defer {
                if !Task.isCancelled { self.scheduleAutoHideIfNeeded() }
            }
            guard let liveTarget = MenuBarProxyScanner.refreshedStatusItemTarget(from: target) else {
                self.boxWindowController.showUnavailableMenu(for: target, anchorPoint: anchorPoint)
                self.boxWindowController.endMenuInteraction()
                return
            }
            if let opened = await self.requestHiddenStatusItemMenu(for: liveTarget) {
                if let presentation = opened.presentation,
                   opened.keepsNativePresentation(usesNativeHiding: self.usesNativeHiding,
                       isBesideBox: self.boxWindowController.canUseNativeMenu(presentation, anchorPoint: anchorPoint)) {
                    self.nativeHiding.recordMenuInteraction("native presentation: \(liveTarget.bundleIdentifier), kind=\(opened.kind), window=\(presentation.windowID)")
                    await NativeStatusItemMenu.keepVisibleUntilClosed(opened, isVisible: { presentation.isVisible })
                    self.nativeHiding.recordMenuInteraction("native presentation ended: \(liveTarget.bundleIdentifier)")
                    if !Task.isCancelled {
                        self.boxWindowController.endMenuInteraction()
                        self.scheduleAutoHideIfNeeded()
                    }
                    return
                }
                if self.usesNativeHiding {
                    self.nativeHiding.recordMenuInteraction("proxy presentation: \(liveTarget.bundleIdentifier), nativeFrame=\(opened.presentation.map { NSStringFromRect($0.frame) } ?? "unavailable")")
                }
                // The native popup is anchored to an offscreen icon. Display its
                // live contents in Box UI, then reacquire the native item at selection.
                opened.cancel()
                guard !Task.isCancelled, self.boxWindowController.isShowing else { return }
                self.boxWindowController.showProxyMenu(
                    for: liveTarget, items: opened.items, anchorPoint: anchorPoint
                ) { [weak self] selection in
                    self?.selectHiddenStatusItemMenu(selection, target: liveTarget)
                }
            } else if !Task.isCancelled, self.boxWindowController.isShowing {
                let items = MenuBarProxyScanner.immediateProxyMenuItems(for: liveTarget)
                if !self.showProxyMenuIfAvailable(for: liveTarget, items: items, anchorPoint: anchorPoint) {
                    self.boxWindowController.showUnavailableMenu(for: liveTarget, anchorPoint: anchorPoint)
                }
            }
            if !Task.isCancelled {
                self.boxWindowController.endMenuInteraction()
                self.scheduleAutoHideIfNeeded()
            }
        }
    }

    @MainActor
    private func requestHiddenStatusItemMenu(for target: MenuBarProxyTarget) async -> OpenedStatusItemMenu? {
        let menu = await NativeStatusItemMenu.read(for: target,
            displayBounds: usesNativeHiding ? boxWindowController.menuDisplayBounds : nil) { reason in
            if self.usesNativeHiding {
                self.nativeHiding.recordMenuInteraction("request: \(target.bundleIdentifier), \(reason)")
            }
        }
        if usesNativeHiding {
            nativeHiding.recordMenuInteraction("read: \(target.bundleIdentifier), items=\(menu?.items.count ?? 0)")
        }
        if let menu { return menu }
        guard !Task.isCancelled, usesNativeHiding else { return nil }
        // Only recover an unavailable click route. An addressable app that did
        // not open a menu must not be moved or clicked again as a side effect.
        guard StatusItemEventRouter.visibleHostDestination(for: target,
            on: boxWindowController.menuDisplayBounds) == nil else { return nil }
        return await requestTemporarilyVisibleMenu(for: target)
    }

    @MainActor
    private func requestTemporarilyVisibleMenu(for target: MenuBarProxyTarget) async -> OpenedStatusItemMenu? {
        var visibilityLease: UUID?
        var placement: NativeMenuBarPlacement.Change?
        var menuOwnsLease = false
        let display = boxWindowController.menuDisplayBounds
        defer {
            if !menuOwnsLease {
                finishTemporaryMenu(placement: placement, visibilityLease: visibilityLease, target: target, display: display)
            }
        }
        do {
            let started = ProcessInfo.processInfo.systemUptime
            try await nativeHiding.prepareMenuPlacementRecovery()
            try Task.checkCancellation()
            if nativeHiding.isHidden {
                guard nativeHiding.hiddenApplications.contains(target.bundleIdentifier) else { return nil }
                visibilityLease = try nativeHiding.beginTemporaryReveal(target.bundleIdentifier)
            }
            var revealReady = visibilityLease == nil
            boxWindowController.showStatus(String(format: menuBoxLocalized("Opening menu: %@"), target.displayName))
            // Wait for the host to publish the selected app at its real position.
            // A hidden AX frame can remain readable but points at the overflow
            // placeholder, so it must not be used as an event destination.
            while ProcessInfo.processInfo.systemUptime - started < 3 {
                try Task.checkCancellation()
                if !revealReady, let visibilityLease {
                    revealReady = (try? nativeHiding.temporaryRevealIsReady(visibilityLease)) == true
                }
                if revealReady, let live = MenuBarProxyScanner.refreshedStatusItemTarget(from: target) {
                    guard let destination = StatusItemEventRouter.visibleHostDestination(for: live, on: display) else {
                        if placement == nil {
                            guard display != nil else { throw NativeMenuBarPlacement.Failure.ambiguous }
                            placement = try NativeMenuBarPlacement.begin(bundle: target.bundleIdentifier, identifier: target.identifier)
                            nativeHiding.recordMenuInteraction("temporary placement: \(target.bundleIdentifier), \(placement!.original) -> \(placement!.temporary)")
                        }
                        try await Task.sleep(nanoseconds: 16_000_000)
                        continue
                    }
                    let opened = await NativeStatusItemMenu.read(for: live, destination: destination, displayBounds: display) { reason in
                        self.nativeHiding.recordMenuInteraction("temporary request: \(target.bundleIdentifier), \(reason)")
                    }
                    guard !Task.isCancelled, let opened else {
                        opened?.cancel()
                        return nil
                    }
                    let milliseconds = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                    nativeHiding.recordMenuInteraction("temporary read: \(target.bundleIdentifier), items=\(opened.items.count), elapsed=\(milliseconds)ms")
                    // The caller dismisses immediately for Box presentation,
                    // but keeps the live menu through command execution on
                    // selection. Rehiding earlier can invalidate dynamic items.
                    menuOwnsLease = true
                    return .init(items: opened.items, roots: opened.roots, presentation: opened.presentation,
                                 kind: opened.kind) { [weak self] in
                        self?.finishTemporaryMenu(placement: placement, visibilityLease: visibilityLease,
                                                  target: target, display: display)
                    }
                }
                try await Task.sleep(nanoseconds: 16_000_000)
            }
            nativeHiding.recordMenuInteraction("temporary route unavailable: " + target.bundleIdentifier)
        } catch is CancellationError {
            return nil
        } catch {
            nativeHiding.recordMenuInteraction("temporary reveal refused: " + error.localizedDescription)
        }
        return nil
    }

    private func finishTemporaryMenu(placement: NativeMenuBarPlacement.Change?, visibilityLease: UUID?,
                                     target: MenuBarProxyTarget, display: CGRect?) {
        if let placement {
            do {
                try NativeMenuBarPlacement.restore(token: placement.token)
                nativeHiding.recordMenuInteraction("temporary placement restored: \(target.bundleIdentifier)")
                if let display { pendingMenuPlacementRestore = (placement.token, target, display) }
            } catch {
                nativeHiding.recordMenuInteraction("position restoration pending: \(error.localizedDescription)")
                boxWindowController.showStatus(menuBoxLocalized("Could not restore the icon position"), force: true)
            }
        }
        if let visibilityLease { nativeHiding.endTemporaryReveal(visibilityLease) }
    }

    @MainActor private func waitForMenuPlacementRestoration() async {
        guard let pending = pendingMenuPlacementRestore else { return }
        let deadline = ProcessInfo.processInfo.systemUptime + 1.5
        // The original target was unaddressable on this display. Wait for the
        // restored overflow/hidden layout before recomputing Box membership.
        while !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline {
            guard let target = MenuBarProxyScanner.refreshedStatusItemTarget(from: pending.target),
                  StatusItemEventRouter.visibleHostDestination(for: target, on: pending.display) != nil else { break }
            try? await Task.sleep(nanoseconds: 16_000_000)
        }
        if pendingMenuPlacementRestore?.token == pending.token { pendingMenuPlacementRestore = nil }
    }

    private func selectHiddenStatusItemMenu(_ selection: MenuBarProxyMenuSelection, target: MenuBarProxyTarget) {
        let previous = hiddenMenuTask
        previous?.cancel()
        boxWindowController.beginMenuInteraction()
        hiddenMenuTask = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            await self.waitForMenuPlacementRestoration()
            guard !Task.isCancelled else { return }
            self.boxWindowController.beginMenuInteraction()
            defer { self.boxWindowController.endMenuInteraction() }
            guard let currentTarget = MenuBarProxyScanner.refreshedStatusItemTarget(from: target),
                  let opened = await self.requestHiddenStatusItemMenu(for: currentTarget) else {
                self.boxWindowController.showStatus(String(format: menuBoxLocalized("Menu unavailable: %@"), target.displayName))
                self.scheduleAutoHideIfNeeded()
                return
            }
            defer { opened.cancel() }
            guard !Task.isCancelled else { return }
            guard let item = MenuBarProxyScanner.currentMenuItem(matching: selection, in: opened.items) else {
                self.boxWindowController.showStatus(menuBoxLocalized("Menu changed: Open it again"))
                self.scheduleAutoHideIfNeeded()
                return
            }
            let result = ClickForwarder.performProxyMenuItem(item)
            if self.usesNativeHiding {
                self.nativeHiding.recordMenuInteraction("selection: \(target.bundleIdentifier), forwarded=\(result.didForward)")
            }
            self.boxWindowController.showStatus("\(result.title): \(item.title)")
            if result.didForward, self.isQuitMenuSelection(selection) {
                self.removeProxyTargets(processIdentifier: target.processIdentifier)
            }
            self.scheduleAutoHideIfNeeded()
        }
    }

    private func activateTargetApplication(_ target: MenuBarProxyTarget) {
        menuBarInteractions.observe(target)
        autoHideScheduler.cancel()

        guard let app = runningApplication(for: target) else {
            boxWindowController.showStatus(String(format: menuBoxLocalized("Unsupported app: %@"), target.displayName))
            scheduleAutoHideIfNeeded()
            return
        }

        DispatchQueue.main.async { [weak self] in
            self?.performTargetApplicationActivation(app, target: target)
        }
    }

    private func performTargetApplicationActivation(_ app: NSRunningApplication, target: MenuBarProxyTarget) {
        if app.isHidden {
            app.unhide()
        }

        _ = app.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
        let windowActivation = raiseApplicationWindows(processIdentifier: app.processIdentifier)
        if windowActivation.didRaiseWindow {
            boxWindowController.close()
            scheduleAutoHideIfNeeded()
            return
        }

        if windowActivation.hasWindows {
            boxWindowController.close()
            scheduleAutoHideIfNeeded()
            return
        }

        reopenApplicationBundle(app, target: target)
    }

    private func runningApplication(for target: MenuBarProxyTarget) -> NSRunningApplication? {
        if let app = NSRunningApplication(processIdentifier: target.processIdentifier) {
            return app
        }

        if !target.bundleIdentifier.isEmpty,
           let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == target.bundleIdentifier }) {
            return app
        }

        guard !target.appName.isEmpty else { return nil }
        return NSWorkspace.shared.runningApplications.first { $0.localizedName == target.appName }
    }

    private func raiseApplicationWindows(processIdentifier pid: pid_t) -> ApplicationWindowActivationResult {
        guard ClickForwarder.accessibilityTrusted else {
            return ApplicationWindowActivationResult(hasWindows: false, didRaiseWindow: false)
        }

        let axApp = AXUIElementCreateApplication(pid)
        var windowsValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsValue) == .success,
              let windows = windowsValue as? [AXUIElement],
              !windows.isEmpty else {
            return ApplicationWindowActivationResult(hasWindows: false, didRaiseWindow: false)
        }

        var didRaiseWindow = false
        for window in windows {
            var minimizedValue: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimizedValue) == .success,
               (minimizedValue as? Bool) == true {
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }

            if AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success {
                didRaiseWindow = true
            }
            AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }

        return ApplicationWindowActivationResult(hasWindows: true, didRaiseWindow: didRaiseWindow)
    }

    private func reopenApplicationBundle(_ app: NSRunningApplication, target: MenuBarProxyTarget) {
        guard let bundleURL = app.bundleURL else {
            NSLog("[MenuBox] Failed to activate app without bundle URL: %@", target.displayName)
            markTargetApplicationUnsupported(target)
            return
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration) { [weak self] reopenedApp, error in
            DispatchQueue.main.async {
                guard let self else { return }

                if let error {
                    NSLog("[MenuBox] Failed to reopen %@: %@", target.displayName, error.localizedDescription)
                    self.markTargetApplicationUnsupported(target)
                    return
                }

                let appToRaise = reopenedApp ?? app
                _ = appToRaise.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
                self.verifyTargetApplicationWindow(
                    app: appToRaise,
                    target: target,
                    delays: ApplicationActivationTiming.windowCheckDelays
                )
            }
        }
    }

    private func verifyTargetApplicationWindow(
        app: NSRunningApplication,
        target: MenuBarProxyTarget,
        delays: [TimeInterval]
    ) {
        guard let delay = delays.first else {
            markTargetApplicationUnsupported(target)
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }

            _ = app.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
            let windowActivation = self.raiseApplicationWindows(processIdentifier: app.processIdentifier)
            if windowActivation.hasWindows || windowActivation.didRaiseWindow {
                self.boxWindowController.close()
                self.scheduleAutoHideIfNeeded()
                return
            }

            self.verifyTargetApplicationWindow(
                app: app,
                target: target,
                delays: Array(delays.dropFirst())
            )
        }
    }

    private func markTargetApplicationUnsupported(_ target: MenuBarProxyTarget) {
        boxWindowController.showStatus(String(format: menuBoxLocalized("Unsupported app: %@"), target.displayName))
        scheduleAutoHideIfNeeded()
    }

    private func showProxyMenuIfAvailable(
        for target: MenuBarProxyTarget,
        items: [MenuBarProxyMenuItem],
        anchorPoint: NSPoint?
    ) -> Bool {
        guard items.contains(where: { !$0.isSeparator }) else {
            return false
        }

        boxWindowController.showProxyMenu(
            for: target,
            items: items,
            anchorPoint: anchorPoint
        ) { [weak self] selection in
            guard let self else { return }
            let result = ClickForwarder.performProxyMenuSelection(selection, target: target)
            self.boxWindowController.showStatus("\(result.title): \(selection.item.title)")
            if result.didForward, self.isQuitMenuSelection(selection) {
                self.removeProxyTargets(processIdentifier: target.processIdentifier)
            }
            self.scheduleAutoHideIfNeeded()
        }
        scheduleAutoHideIfNeeded()
        return true
    }

    private func liveTarget(for click: MenuBarProxyClick) -> MenuBarProxyTarget? {
        if let original = click.target,
           let refreshed = MenuBarProxyScanner.refreshedTarget(from: original),
           isVisibleMenuBarPoint(refreshed.appKitClickPoint) {
            return refreshed
        }

        if let original = click.target,
           let searchRect = currentVisibleHiddenIconsSearchRect(),
           let matched = MenuBarProxyScanner.matchingTarget(for: original, in: searchRect),
           isVisibleMenuBarPoint(matched.appKitClickPoint) {
            return matched
        }

        if click.searchRect.width > 0,
           click.searchRect.height > 0,
           let nearby = MenuBarProxyScanner.bestTarget(near: click.appKitPoint, in: click.searchRect),
           isVisibleMenuBarPoint(nearby.appKitClickPoint) {
            return nearby
        }

        return nil
    }

    private func visibleFallbackTarget(for click: MenuBarProxyClick) -> MenuBarProxyTarget? {
        guard let target = click.target,
              isVisibleMenuBarPoint(target.appKitClickPoint) else {
            return nil
        }
        return target
    }

    private func currentVisibleHiddenIconsSearchRect() -> NSRect? {
        guard let tapeFrame = markerFrame,
              let screen = MenuBarGeometry.screen(containing: NSPoint(x: tapeFrame.midX, y: tapeFrame.midY)) else {
            return nil
        }

        return hiddenIconsCaptureRect(tapeFrame: tapeFrame, screen: screen).insetBy(dx: -12, dy: -6)
    }

    private func isVisibleMenuBarPoint(_ point: NSPoint) -> Bool {
        NSScreen.screens.contains { screen in
            MenuBarGeometry.menuBarRect(for: screen)
                .insetBy(dx: -2, dy: -8)
                .contains(point)
        }
    }

    @objc private func screenParametersChanged() {
        replicaRecovery.resetObservation()
        store.refreshDisplays()
        if usesNativeHiding { nativeHiding.environmentChanged(reason: "display parameters") }
        if isHidden {
            hideHiddenIcons()
        }
        scheduleProxyTargetCacheRefreshes(delays: ProxyTargetCacheTiming.environmentRefreshDelays)
    }

    @objc private func activeSpaceChanged() {
        replicaRecovery.resetObservation()
        if usesNativeHiding { nativeHiding.environmentChanged(reason: "active Space") }
        if isHidden {
            hideHiddenIcons()
        }
        scheduleProxyTargetCacheRefreshes(delays: ProxyTargetCacheTiming.environmentRefreshDelays)
    }

    @objc private func runningApplicationsChanged() {
        if usesNativeHiding { nativeHiding.environmentChanged(reason: "application launched") }
        scheduleProxyTargetCacheRefreshes(delays: ProxyTargetCacheTiming.appChangeRefreshDelays)
    }

    @objc private func runningApplicationTerminated(_ notification: Notification) {
        if usesNativeHiding { nativeHiding.environmentChanged(reason: "application terminated") }
        if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
            removeProxyTargets(processIdentifier: app.processIdentifier)
        } else if let app = notification.object as? NSRunningApplication {
            removeProxyTargets(processIdentifier: app.processIdentifier)
        }
        scheduleProxyTargetCacheRefreshes(delays: ProxyTargetCacheTiming.appChangeRefreshDelays)
    }

    @objc private func applicationActivated() {
        guard usesNativeHiding else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.nativeHiding.verifyAfterFocusChange()
        }
    }

    @objc private func workspaceWillSleep(_ notification: Notification) {
        isWorkspaceSuspended = true
        autoHideScheduler.cancel()
        menuBarInteractions.setEnabled(false)
        guard usesNativeHiding else { return }
        replicaRecovery.resetObservation()
        hiddenMenuTask?.cancel()
        try? NativeMenuBarPlacement.restore()
        nativeHiding.suspend()
    }

    @objc private func workspaceDidWake(_ notification: Notification) {
        isWorkspaceSuspended = false
        menuBarInteractions.setEnabled(store.settings.autoHideEnabled && ClickForwarder.accessibilityTrusted)
        replicaRecovery.resetObservation()
        if usesNativeHiding { nativeHiding.resume(reason: notification.name.rawValue) }
        else if isHidden { hideHiddenIcons() }
        if !isHidden || boxWindowController.isShowing { scheduleAutoHideIfNeeded() }
        scheduleProxyTargetCacheRefreshes(delays: ProxyTargetCacheTiming.environmentRefreshDelays)
    }

    private func showHidingError(_ message: String) {
        permissions.refresh()
        // Missing access has its own actionable settings page, not a transient
        // Box error. PermissionStore presents it once per loss of access.
        let identifier = nativeHiding.noticeIdentifier ?? HidingNoticeIdentity.message(title: nativeHiding.noticeTitle, message: message)
        guard permissions.snapshot.isReady, identifier != lastHidingNoticeID,
              let screen = MenuBarGeometry.screen(containing: NSEvent.mouseLocation) else { return }
        boxDisplayID = screen.menuBoxDisplayId
        let frame = boxAnchorFrame ?? MenuBarGeometry.menuBarRect(for: screen)
        lastHidingNoticeID = identifier
        if boxWindowController.showHidingError(message, title: nativeHiding.noticeTitle, noticeIdentifier: identifier,
                                               anchorFrame: frame, screen: screen) {
            HidingIssueLog.shared.record("shown | \(nativeHiding.noticeTitle) | \(nativeHiding.noticeCause)")
        }
    }
}
