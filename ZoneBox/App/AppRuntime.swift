import ApplicationServices
import AppKit
import ZoneBoxCore

@MainActor
final class AppRuntime {
    var settings: AppSettings = .default
    var document = StoreDocument()
    var pendingWindow: AXWindow?
    var pendingFrame: CGRect?
    var pendingStartedOnMoveChrome = false
    var pendingIdentity: WindowIdentity?

    var mode: RuntimeMode { mutations.mode }
    var isEditorOpen: Bool { mutations.mode == .editing }
    var isOrganizingWindows: Bool { mutations.mode == .organizing }

    let uiSession = UISession()
    let trust = TrustMonitor()
    let displays = DisplayWatcher()
    let overlay = OverlayController()
    let organizeFeedback = OrganizeFeedbackController()
    let catalog = WindowCatalog()
    let divider = DividerController()
    let engine = SnapEngine()
    let drag = DragMonitor()
    let hotkeys = HotkeyCenter()
    let workspace = WorkspaceCenter()
    let workspaceSwitcher = WorkspaceSwitcherController()
    let pins = PinCenter()
    let pinHover = PinHoverMonitor()
    let license = LicenseCenter()
    let updates = UpdateCenter()
    var ax: AccessibilityClientLive
    let query = CGWindowQuery()

    private let layoutStore = LayoutStore()
    private let settingsStore = SettingsStore()
    var menuBar: MenuBarController?
    private var settingsWindow: SettingsWindowController?
    var welcome: WelcomeWindowController?
    private var accessibilityGuide: AccessibilityGuideWindowController?
    private var editor: LayoutEditorController?
    private var shortcutPanel: ShortcutPanelController?
    private var quickSnapperUIActive = false
    private var previewHideWorkItem: DispatchWorkItem?
    private var pendingLayoutPreview: PendingLayoutPreview?
    private let mutations: WindowMutationEngine
    private let mutationAdapter: AXWindowMutator
    private var organizeBehaviorCache: [WindowIdentity: WindowOrganizeWindowBehavior] = [:]
    private var lastOrganizeSnapshot: [WindowIdentity: (window: AXWindow, frame: CGRect)] = [:]
    private var resolvedLayoutCache: [ResolvedLayoutCacheKey: [ResolvedZone]] = [:]
    private let snappableOwnWindowAllowlist = WindowNumberAllowlist()
    private var canPersistSettings = true
    private var canPersistLayouts = true

    init() {
        ax = AccessibilityClientLive(
            query: query,
            excluded: { AppSettings.default.excludedBundleIDs },
            snapDialogs: { false },
            trusted: { TrustMonitor.hasAccessibilityAccess() },
            allowedWindowNumbers: { [] }
        )
        mutationAdapter = AXWindowMutator()
        mutations = WindowMutationEngine(mutator: mutationAdapter)
        mutationAdapter.runtime = self
    }

    func start(resume: OnboardingPage? = nil, forceTour: Bool = false, suppressTour: Bool = false) {
        mutations.force(.idle)
        let settingsLoad = try? settingsStore.loadWithStatus()
        canPersistSettings = settingsLoad != nil
        settings = settingsLoad?.settings ?? .recoveryDefaults
        var recovery: LayoutStore.Recovery?
        canPersistLayouts = true
        do {
            let loaded = try layoutStore.loadWithRecovery()
            document = loaded.document
            recovery = loaded.recovery
        } catch {
            canPersistLayouts = false
            document = StoreDocument()
            Log.store.error("Layout load failed; preserving original and disabling saves error=\(error.localizedDescription, privacy: .public)")
        }
        ax = rebindAX()

        engine.runtime = self
        drag.runtime = self
        hotkeys.runtime = self
        workspace.runtime = self
        workspaceSwitcher.runtime = self
        pins.runtime = self
        pinHover.runtime = self
        divider.runtime = self

        displays.refresh(document: &document)
        overlay.rebuild(workAreas: displays.workAreas, screens: NSScreen.screens)
        divider.rebuild(workAreas: displays.workAreas, screens: NSScreen.screens)
        overlay.settings = settings
        overlay.primaryFlipHeight = displays.primaryFlipHeight
        let workAreasByDisplay = Dictionary(uniqueKeysWithValues: displays.workAreas.map { area in
            (
                area.display.id,
                CoordinateConverter.axRect(
                    fromAppKit: area.visibleFrameAppKit,
                    primaryFlipHeight: displays.primaryFlipHeight
                )
            )
        })
        document.profiles = WorkspaceProfileMigration.resolving(
            document.profiles,
            layouts: document.layouts,
            workAreasByDisplay: workAreasByDisplay,
            gutter: CGFloat(settings.gutterPoints)
        )
        persist()
        license.onChange = { [weak self] in
            self?.settingsWindow?.refreshLicenseStatus()
            self?.reloadMenu()
            self?.pinHover.settingsChanged()
        }
        license.start()
        updates.updateCheckFrequency = { [weak self] in self?.settings.updateCheckFrequency ?? .daily }
        updates.onChange = { [weak self] in
            self?.settingsWindow?.refreshUpdateStatus()
            self?.reloadMenu()
        }
        updates.start()

        LanguageCenter.shared.start()
        LanguageCenter.shared.applyPreference(settings.uiLanguage)
        NotificationCenter.default.addObserver(
            forName: LanguageCenter.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let runtime = self else { return }
            Task { @MainActor in runtime.applyLanguage() }
        }

        menuBar = MenuBarController(runtime: self)
        menuBar?.install()

        drag.start()
        hotkeys.start()
        workspace.start()
        pins.start()
        pinHover.start()
        divider.start()
        observeSystem()

        Log.trust.info(
            "Trust trusted=\(self.trust.isTrusted(), privacy: .public) path=\(TrustMonitor.currentBuildPath, privacy: .public)"
        )
        presentLaunchOnboarding(resume: resume, forceTour: forceTour, suppressTour: suppressTour)

        if recovery != nil || !canPersistLayouts {
            DispatchQueue.main.async { [weak self] in
                self?.showLayoutRecovery(recovery)
            }
        }
        Log.app.info("ZoneBox started")
    }

    private func rebindAX() -> AccessibilityClientLive {
        let allowlist = snappableOwnWindowAllowlist
        let client = AccessibilityClientLive(
            query: query,
            excluded: { [weak self] in self?.settings.excludedBundleIDs ?? AppSettings.default.excludedBundleIDs },
            snapDialogs: { [weak self] in self?.settings.snapDialogs ?? false },
            trusted: { TrustMonitor.hasAccessibilityAccess() },
            allowedWindowNumbers: { allowlist.current() }
        )
        mutationAdapter.ax = client
        mutationAdapter.runtime = self
        return client
    }

    func teardown() {
        license.invalidate()
        workspace.stop()
        workspaceSwitcher.hide()
        pinHover.stop()
        pins.stop()
        overlay.hideAll()
        divider.stop()
        organizeFeedback.dismiss()
        drag.stop()
        hotkeys.stop()
        previewHideWorkItem?.cancel()
        editor = nil
        shortcutPanel?.close()
        welcome?.close(markCompleted: false)
        accessibilityGuide?.close()
        settingsWindow?.close()
        updates.invalidate()
        menuBar?.remove()
        menuBar = nil
        Log.app.info("ZoneBox stopped")
    }

    func hideAllOverlays() {
        pinHover.hideImmediately()
        pins.hideBadges()
        overlay.hideAll()
        divider.hideAll()
        workspaceSwitcher.hide()
    }

    func openSettings() {
        presentSettings { $0.showWindow() }
    }

    func openWorkspaceSettings() {
        presentSettings { $0.showWorkspaces() }
    }

    func openLicenseSettings() {
        presentSettings { $0.showLicense() }
    }

    func openUpdateSettings(check: Bool) {
        presentSettings { $0.showGeneral() }
        if check {
            Task { await updates.checkNow() }
        }
    }

    func setUpdateCheckFrequency(_ frequency: UpdateCheckFrequency) {
        settings.updateCheckFrequency = frequency
        persistSettings()
        Task { await updates.checkIfDue() }
    }

    func openKeyboardSettings() {
        presentSettings { $0.showKeyboard() }
        // Close after this action returns. The shortcut panel currently owns
        // the click; tearing it down first drops the controller and can skip
        // the settings handoff.
        DispatchQueue.main.async { [weak self] in
            self?.shortcutPanel?.close()
        }
    }

    /// Lazily creates the settings window, enters the regular UI session on
    /// first open, then hands the controller to `show` for page selection.
    private func presentSettings(_ show: (SettingsWindowController) -> Void) {
        menuBar?.closeConsole()
        let controller: SettingsWindowController
        if let existing = settingsWindow {
            controller = existing
        } else {
            controller = SettingsWindowController(runtime: self)
            settingsWindow = controller
            uiSession.enterRegular()
        }
        NSApp.activate(ignoringOtherApps: true)
        show(controller)
    }

    func settingsDidClose() {
        guard settingsWindow != nil else { return }
        settingsWindow = nil
        persistSettings()
        hotkeys.reregister()
        menuBar?.reloadMenu()
        uiSession.leaveRegular()
    }

    func refreshWorkspaceSettings() {
        settingsWindow?.reloadWorkspaceProfiles()
    }

    func openEditor() {
        guard editor == nil else {
            editor?.activate()
            return
        }
        guard let target = pointerEditorTarget() else { return }
        openEditor(on: target)
    }

    func openEditorForFocusedWindow() {
        guard editor == nil else {
            editor?.activate()
            return
        }
        Task { @MainActor in
            if let focused = await focusedWindowTarget(),
               let target = editorTarget(for: focused.area)
            {
                openEditor(on: target)
                return
            }
            guard !trust.isTrusted(), let target = pointerEditorTarget() else {
                Log.hotkey.error("Editor shortcut could not resolve a focused-window target")
                return
            }
            Log.hotkey.info("Editor shortcut falling back to pointer display because Accessibility is unavailable")
            openEditor(on: target)
        }
    }

    func openEditor(for layout: Layout) {
        guard editor == nil else {
            editor?.activate()
            return
        }
        guard let target = pointerEditorTarget() else { return }
        beginEditing(layout, isNew: false, target: target)
    }

    private func openEditor(on target: EditorTarget) {
        guard editor == nil else {
            editor?.activate()
            return
        }
        let layout = document.layout(for: target.area.display.id)
            ?? document.layouts.first
            ?? LayoutTemplates.columns(2)
        beginEditing(layout, isNew: false, target: target)
    }

    func editorDidClose() {
        editor = nil
        end(.edit)
        menuBar?.reloadMenu()
        divider.refresh()
    }

    func cancelEditor() {
        editor?.cancelEditing()
    }

    var editorClaimsKeyboard: Bool {
        guard isEditorOpen else { return false }
        guard let key = NSApp.keyWindow else { return true }
        return editor?.owns(key) == true
    }

    var isEditorEditingMetrics: Bool { editor?.isEditingMetrics == true }

    @discardableResult
    func handleEditorKey(_ event: NSEvent) -> Bool {
        if editor?.isEditingMetrics == true { return false }
        let modifiers = KeyEventBridge.carbonModifiers(from: event.modifierFlags)
        if ShortcutCatalog.editorSaveChord.matches(
            keyCode: event.keyCode,
            carbonModifiers: modifiers
        ) {
            return editor?.handleLocalKey(event) ?? false
        }
        if ShortcutCatalog.isEditorUndoChord(
            keyCode: event.keyCode,
            carbonModifiers: modifiers
        ) {
            return editor?.handleLocalKey(event) ?? false
        }
        if ShortcutCatalog.isEditorRedoChord(
            keyCode: event.keyCode,
            carbonModifiers: modifiers
        ) {
            return editor?.handleLocalKey(event) ?? false
        }
        if ShortcutCatalog.editorDuplicateChord.matches(
            keyCode: event.keyCode,
            carbonModifiers: modifiers
        ) {
            return editor?.handleLocalKey(event) ?? false
        }
        if ShortcutCatalog.editorSelectAllChord.matches(
            keyCode: event.keyCode,
            carbonModifiers: modifiers
        ) {
            return editor?.handleLocalKey(event) ?? false
        }
        if ShortcutCatalog.editorSplitVerticalChord.matches(
            keyCode: event.keyCode,
            carbonModifiers: modifiers
        ) {
            return editor?.handleLocalKey(event) ?? false
        }
        if ShortcutCatalog.editorSplitHorizontalChord.matches(
            keyCode: event.keyCode,
            carbonModifiers: modifiers
        ) {
            return editor?.handleLocalKey(event) ?? false
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) || flags.contains(.control) { return false }
        return editor?.handleLocalKey(event) ?? false
    }

    func openShortcutPanel() {
        if let shortcutPanel {
            shortcutPanel.show()
            return
        }
        let panel = ShortcutPanelController(runtime: self)
        shortcutPanel = panel
        uiSession.enterRegular()
        panel.show()
    }

    func toggleShortcutPanel() {
        if shortcutPanel != nil {
            shortcutPanel?.close()
            return
        }
        openShortcutPanel()
    }

    var shortcutPanelIsKey: Bool { shortcutPanel?.isKey == true }
    var settingsIsKey: Bool { settingsWindow?.isKey == true }
    var onboardingIsKey: Bool { welcome?.isKey == true || accessibilityGuide?.isKey == true }
    var consoleIsVisible: Bool { menuBar?.isConsoleVisible == true }
    var isWorkspaceSwitcherShowing: Bool { workspaceSwitcher.isShowing }
    var isWorkspaceSwitcherNaming: Bool { workspaceSwitcher.isNaming }
    var isRecordingHotkey: Bool { settingsWindow?.isRecordingHotkey == true }

    func snappableOwnWindowNumbers() -> Set<CGWindowID> {
        snappableOwnWindowAllowlist.current()
    }

    func isSnappableOwnWindow(_ number: CGWindowID) -> Bool {
        snappableOwnWindowNumbers().contains(number)
    }

    func ownNSWindow(matching number: CGWindowID) -> NSWindow? {
        welcome?.nsWindow(matching: number)
    }

    func refreshSnappableOwnWindows() {
        snappableOwnWindowAllowlist.replace(Set([welcome?.windowNumber].compactMap { $0 }))
    }

    @discardableResult
    func closeShortcutPanelIfOpen() -> Bool {
        guard shortcutPanelIsKey else { return false }
        shortcutPanel?.close()
        return true
    }

    @discardableResult
    func closeSettingsIfOpen() -> Bool {
        guard settingsWindow != nil else { return false }
        settingsWindow?.close()
        return true
    }

    @discardableResult
    func closeOnboardingIfOpen() -> Bool {
        if welcome?.isKey == true {
            welcome?.close()
            return true
        }
        if accessibilityGuide?.isKey == true {
            accessibilityGuide?.close()
            return true
        }
        return false
    }

    @discardableResult
    func closeConsoleIfOpen() -> Bool {
        guard consoleIsVisible else { return false }
        menuBar?.closeConsole()
        return true
    }

    @discardableResult
    func closeSwitcherIfOpen() -> Bool {
        workspaceSwitcher.hideIfShowing()
    }

    func handleWorkspaceSwitcher(_ event: WorkspaceSwitcherEvent) {
        workspaceSwitcher.handle(event)
    }

    func dismissWorkspaceSwitcher() {
        workspaceSwitcher.hide()
    }

    func applicationInfo(bundleID: String) -> (name: String, icon: NSImage?) {
        WorkspaceApplicationInfo.info(bundleID: bundleID)
    }

    @discardableResult
    func cancelHotkeyRecordingIfNeeded() -> Bool {
        settingsWindow?.cancelHotkeyRecording() == true
    }

    func shortcutPanelDidClose() {
        guard shortcutPanel != nil else { return }
        shortcutPanel = nil
        uiSession.leaveRegular()
        if settingsWindow != nil {
            NSApp.activate(ignoringOtherApps: true)
            settingsWindow?.showWindow()
        } else if isEditorOpen {
            editor?.activate()
        }
    }

    @discardableResult
    func saveLayout(_ layout: Layout, to displayID: DisplayIdentity.ID) -> Bool {
        guard displays.isActive(displayID: displayID) else { return false }
        var next = document
        next.upsertAndAssign(layout, to: displayID)
        next.markLayoutUsed(layout.id)
        guard saveDocument(next) else { return false }
        menuBar?.reloadMenu()
        return true
    }

    func selectLayout(_ layout: Layout) {
        let area = displays.area(containingAppKit: NSEvent.mouseLocation)
            ?? displays.workAreas.first
        guard let area, displays.isActive(displayID: area.display.id) else {
            Log.overlay.error("Layout preview skipped because no active display was available")
            return
        }
        selectLayout(layout, on: area.display.id)
    }

    @discardableResult
    func selectLayout(_ layout: Layout, on displayID: DisplayIdentity.ID) -> Bool {
        guard displays.isActive(displayID: displayID),
              let area = displays.workAreas.first(where: { $0.display.id == displayID })
        else {
            Log.overlay.error("Layout preview skipped because no active display was available")
            return false
        }
        var next = document
        next.assign(layoutID: layout.id, to: displayID)
        next.markLayoutUsed(layout.id)
        guard saveDocument(next) else { return false }
        menuBar?.reloadMenu()
        previewAssignedLayoutIfNeeded(layout, on: area)
        return true
    }

    @discardableResult
    func deleteLayout(_ layout: Layout) -> Bool {
        var next = document
        guard next.deleteLayout(id: layout.id), saveDocument(next) else { return false }
        menuBar?.reloadMenu()
        refreshWorkspaceSettings()
        if editor?.originalLayoutID == layout.id {
            editor?.cancelEditing()
        }
        return true
    }

    func newCanvasLayout() {
        newLayout(kind: .canvas)
    }

    func newGridLayout() {
        newLayout(kind: .grid)
    }

    private func newLayout(kind: LayoutKind) {
        guard editor == nil else {
            editor?.activate()
            return
        }
        guard let target = pointerEditorTarget() else { return }
        let count = document.layouts.count + 1
        if kind == .grid {
            let name = LayoutEditTransaction.uniqueName(
                base: "Grid \(count)",
                existingNames: document.layouts.map(\.name)
            )
            beginEditing(GridEditing.empty(name: name), isNew: true, target: target)
        } else {
            let name = LayoutEditTransaction.uniqueName(
                base: "Canvas \(count)",
                existingNames: document.layouts.map(\.name)
            )
            beginEditing(LayoutTemplates.emptyCanvas(name: name), isNew: true, target: target)
        }
    }

    private typealias EditorTarget = (screen: NSScreen, area: WorkArea)

    private func pointerEditorTarget() -> EditorTarget? {
        let point = NSEvent.mouseLocation
        guard let area = displays.area(containingAppKit: point) else { return nil }
        return editorTarget(for: area)
    }

    private func editorTarget(for area: WorkArea) -> EditorTarget? {
        guard let screen = displays.screen(for: area.display.id) else { return nil }
        return (screen, area)
    }

    func focusedWindowTarget() async -> (window: AXWindow, frameAX: CGRect, area: WorkArea)? {
        guard let window = await ax.focusedWindow(),
              let frameAX = await ax.frame(of: window),
              let area = DisplayTargetResolver.workArea(
                  containingWindowFrameAX: frameAX,
                  from: displays.workAreas,
                  primaryFlipHeight: displays.primaryFlipHeight
              ),
              displays.isActive(displayID: area.display.id)
        else { return nil }
        return (window, frameAX, area)
    }

    private func beginEditing(_ layout: Layout, isNew: Bool, target: EditorTarget) {
        guard begin(.edit) else {
            Log.app.notice("Editor opening blocked by runtime mode: \(String(describing: self.mode), privacy: .public)")
            return
        }
        pinHover.hideImmediately()
        pins.hideBadges()
        divider.hideAll()
        let controller = LayoutEditorController(
            runtime: self,
            layout: layout,
            targetDisplayID: target.area.display.id,
            isNew: isNew
        )
        editor = controller
        controller.show(on: target.screen)
    }

    func organizeWindowsFromPointer() {
        guard WindowOrganize.isPubliclyAvailable else { return }
        guard beginWindowTransaction() else { return }
        let area = displays.area(containingAppKit: NSEvent.mouseLocation)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { finishWindowTransaction() }
            await organizeWindows(on: area)
        }
    }

    func organizeWindowsFromHotkey() {
        guard WindowOrganize.isPubliclyAvailable else { return }
        guard beginWindowTransaction() else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { finishWindowTransaction() }
            guard let target = await focusedWindowTarget() else {
                NSSound.beep()
                return
            }
            await organizeWindows(on: target.area)
        }
    }

    func beginWindowTransaction() -> Bool {
        guard begin(.organize) else {
            Log.ax.info("Organize ignored because another transaction is running")
            return false
        }
        pinHover.hideImmediately()
        divider.hideAll()
        menuBar?.reloadMenu()
        return true
    }

    func finishWindowTransaction() {
        end(.organize)
        menuBar?.reloadMenu()
        divider.refresh()
    }

    func previewZones(duration: TimeInterval = 1.6) {
        guard let area = displays.area(containingAppKit: NSEvent.mouseLocation),
              let layout = document.layout(for: area.display.id)
        else { return }
        flashZones(area: area, layout: layout, duration: duration, asPreview: true)
    }

    func previewZones(on displayID: DisplayIdentity.ID, duration: TimeInterval = 1.6) {
        guard let area = displays.workAreas.first(where: { $0.display.id == displayID }),
              let layout = document.layout(for: displayID)
        else { return }
        flashZones(area: area, layout: layout, duration: duration, asPreview: true)
    }

    private func previewAssignedLayoutIfNeeded(_ layout: Layout, on area: WorkArea) {
        guard settings.previewLayoutOnSelect else { return }
        pendingLayoutPreview = PendingLayoutPreview(layout: layout, area: area)
        if engine.isSnapGestureActive {
            return
        }
        presentPendingLayoutPreview()
    }

    func noteSnapSessionBecameIdle() {
        presentPendingLayoutPreview()
    }

    private func presentPendingLayoutPreview() {
        guard let pending = pendingLayoutPreview else { return }
        pendingLayoutPreview = nil
        flashZones(area: pending.area, layout: pending.layout, duration: 0.5, showName: true)
    }

    private func organizeWindows(on area: WorkArea?) async {
        if isEditorOpen {
            NSSound.beep()
            return
        }
        guard trust.isTrusted() else {
            openAccessibility()
            return
        }
        guard let area, displays.isActive(displayID: area.display.id) else {
            NSSound.beep()
            return
        }

        let focused = await ax.focusedWindow()
        let focusedIdentity = focused?.identity
        let candidates = await snappableWindows(on: area)
        let ranked = WindowOrganize.rankedIdentities(
            candidates: candidates.map(\.identity),
            focused: focusedIdentity
        )
        let byIdentity = Dictionary(uniqueKeysWithValues: candidates.map { ($0.identity, $0) })
        let orderedWindows = ranked.compactMap { identity -> (identity: WindowIdentity, handle: AXWindow)? in
            guard let window = byIdentity[identity] else { return nil }
            return (identity, window)
        }
        var issues: [WindowOrganizeIssue] = []
        var knownFixed: [WindowOrganizeIssue] = []
        var knownConstrained: [WindowOrganizeIssue] = []
        var activeWindows: [(identity: WindowIdentity, handle: AXWindow)] = []
        for entry in orderedWindows {
            switch organizeBehaviorCache[entry.identity] {
            case .sizeConstrained:
                guard let frame = await ax.frame(of: entry.handle) else { continue }
                knownConstrained.append(
                    WindowOrganizeIssue(
                        identity: entry.identity,
                        behavior: .sizeConstrained,
                        obstacleFrameAX: frame,
                        observedFrameAX: frame
                    )
                )
                activeWindows.append(entry)
            case .positionConstrained, .immutable, .unstable:
                guard let frame = await ax.frame(of: entry.handle) else { continue }
                knownFixed.append(
                    WindowOrganizeIssue(
                        identity: entry.identity,
                        behavior: organizeBehaviorCache[entry.identity] ?? .immutable,
                        obstacleFrameAX: frame,
                        observedFrameAX: frame
                    )
                )
            default:
                activeWindows.append(entry)
            }
        }
        issues = knownFixed + knownConstrained
        lastOrganizeSnapshot = [:]
        previewHideWorkItem?.cancel()
        overlay.hideAll()
        let result = await WindowOrganizeExecutor.execute(
            windows: activeWindows,
            initialSkipped: knownFixed.map(\.identity),
            makePlan: { [weak self] identities in
                guard let self else { return nil }
                let fixed = issues.filter { $0.behavior != .sizeConstrained }
                if !knownConstrained.isEmpty,
                   let plan = WindowOrganize.fallbackPlan(forWindowCount: identities.count)
                {
                    let ranked = WindowOrganize.fallbackRanking(
                        candidates: identities,
                        rejected: knownConstrained.map(\.identity)
                    )
                    return organizeAttemptPlan(for: ranked, using: plan, avoiding: fixed, on: area)
                }
                return organizeAttemptPlan(for: identities, avoiding: fixed, on: area)
            },
            makeFallbackPlan: { [weak self] identities, observed in
                self?.organizeFallbackPlan(for: identities, issues: knownFixed + observed, on: area)
            },
            readFrame: { [ax] window in await ax.frame(of: window) },
            applyFrame: { [weak self] frame, window in
                guard let self else {
                    return WindowOrganizeApplication(actualFrameAX: nil, behavior: .immutable)
                }
                return await applyOrganizeFrame(frame, to: window)
            },
            onIssues: { observed in
                for issue in observed {
                    issues.removeAll { $0.identity == issue.identity }
                    issues.append(issue)
                }
            }
        )

        for issue in issues {
            organizeBehaviorCache[issue.identity] = issue.behavior
        }

        switch result {
        case .success(let plan, let moves, let skipped):
            lastOrganizeSnapshot = Dictionary(uniqueKeysWithValues: moves.compactMap { move in
                guard let window = byIdentity[move.identity] else { return nil }
                return (move.identity, (window, move.originalFrameAX))
            })
            for move in moves {
                catalog.record(
                    UnsnapRecord(
                        identity: move.identity,
                        originalFrameAX: move.originalFrameAX,
                        snappedFrameAX: move.appliedFrameAX,
                        zoneIDs: []
                    ),
                    displayID: area.display.id
                )
            }
            if let identity = plan.placements.first?.identity, let moved = byIdentity[identity] {
                await ax.raise(moved)
                NSRunningApplication(processIdentifier: moved.identity.pid)?.activate()
            }
            if !skipped.isEmpty {
                Log.ax.info("Organize completed after skipping \(skipped.count, privacy: .public) windows")
            }
            if !issues.isEmpty || !skipped.isEmpty {
                showOrganizeFeedback(issues: issues, skipped: skipped, failed: false, area: area)
            } else {
                flashZones(area: area, layout: plan.layout, duration: 1.2, workAreaAX: plan.workAreaAX)
            }

        case .noMovableWindows(let skipped):
            Log.ax.info("Organize found no movable windows skipped=\(skipped.count, privacy: .public)")
            NSSound.beep()
            showOrganizeFeedback(issues: issues, skipped: skipped, failed: true, area: area)

        case .failed(let skipped, let rollbackFailed):
            Log.ax.error(
                "Organize failed skipped=\(skipped.count, privacy: .public) rollbackFailed=\(rollbackFailed.count, privacy: .public)"
            )
            NSSound.beep()
            showOrganizeFeedback(
                issues: issues,
                skipped: skipped,
                failed: true,
                rollbackFailed: rollbackFailed,
                area: area
            )
        }
    }

    private func organizeAttemptPlan(
        for identities: [WindowIdentity],
        using requestedPlan: WindowOrganizePlan? = nil,
        avoiding issues: [WindowOrganizeIssue] = [],
        on area: WorkArea
    ) -> WindowOrganizeAttemptPlan? {
        guard displays.isActive(displayID: area.display.id),
              let plan = requestedPlan ?? WindowOrganize.plan(forWindowCount: identities.count)
        else { return nil }
        let layout = WindowOrganize.layout(for: plan)
        var workAX = CoordinateConverter.axRect(
            fromAppKit: area.visibleFrameAppKit,
            primaryFlipHeight: displays.primaryFlipHeight
        )
        if !issues.isEmpty {
            guard let available = WindowOrganize.largestAvailableRect(
                in: workAX,
                avoiding: issues.map(\.obstacleFrameAX)
            ) else { return nil }
            workAX = available
        }
        guard let zones = try? resolveLayout(
            layout,
            workAreaAX: workAX,
            gutter: CGFloat(settings.gutterPoints)
        ) else { return nil }
        let frames = WindowOrganize.frames(for: plan, windowCount: identities.count, zones: zones)
        guard frames.count == identities.count else { return nil }
        return WindowOrganizeAttemptPlan(
            layout: layout,
            placements: zip(identities, frames).map {
                WindowOrganizePlacement(identity: $0.0, targetFrameAX: $0.1)
            },
            workAreaAX: workAX
        )
    }

    private func organizeFallbackPlan(
        for identities: [WindowIdentity],
        issues: [WindowOrganizeIssue],
        on area: WorkArea
    ) -> WindowOrganizeAttemptPlan? {
        guard let plan = WindowOrganize.fallbackPlan(forWindowCount: identities.count) else { return nil }
        let constrained = issues.filter { $0.behavior == .sizeConstrained }.map(\.identity)
        guard !constrained.isEmpty else { return nil }
        let ranked = WindowOrganize.fallbackRanking(candidates: identities, rejected: constrained)
        Log.ax.info(
            "Organize retrying constrained layout windows=\(identities.count, privacy: .public) issues=\(issues.count, privacy: .public)"
        )
        let fixed = issues.filter { $0.behavior != .sizeConstrained }
        return organizeAttemptPlan(for: ranked, using: plan, avoiding: fixed, on: area)
    }

    private func applyOrganizeFrame(_ target: CGRect, to window: AXWindow, sessionID: UUID = UUID(), generation: Int = 1) async -> WindowOrganizeApplication {
        _ = await applyFrame(target, of: window, sessionID: sessionID, generation: generation)
        try? await Task.sleep(nanoseconds: 120_000_000)
        let first = await ax.frame(of: window)
        try? await Task.sleep(nanoseconds: 120_000_000)
        let second = await ax.frame(of: window)
        let stable = framesMatch(first, second, tolerance: 2)
        return WindowOrganizeApplication(
            actualFrameAX: second ?? first,
            behavior: WindowOrganize.behavior(actual: second ?? first, target: target, stable: stable)
        )
    }

    func applyWorkspaceFrame(_ target: CGRect, to window: AXWindow, sessionID: UUID = UUID(), generation: Int = 1) async -> WindowOrganizeApplication {
        await applyOrganizeFrame(target, to: window, sessionID: sessionID, generation: generation)
    }

    func applyFrame(_ frame: CGRect, of window: AXWindow, sessionID: UUID, generation: Int) async -> CGRect? {
        mutationAdapter.remember(window)
        mutationAdapter.ax = ax
        return await mutations.applyFrame(frame, of: window.identity, sessionID: sessionID, generation: generation)
    }

    func showSnapResult(actual: CGRect?, requested: CGRect, identity: WindowIdentity) {
        let outcome = AXFrameMutation.outcome(actual: actual, requested: requested)
        guard outcome != .applied,
              let area = DisplayTargetResolver.workArea(
                  containingWindowFrameAX: requested,
                  from: workAreas,
                  primaryFlipHeight: primaryFlipHeight
              ), let screen = screen(for: area.display.id)
        else { return }
        let name = applicationName(for: identity)
        let title: String
        let detail: String
        switch outcome {
        case .applied:
            return
        case .sizeLimited:
            guard let actual else { return }
            title = L10n.text(.snapSizeLimitedTitle)
            detail = L10n.snapSizeLimited(name, requested: requested.size, actual: actual.size)
        case .positionLimited:
            title = L10n.text(.snapIncompleteTitle)
            detail = L10n.snapPositionLimited(name)
        case .unavailable:
            title = L10n.text(.snapIncompleteTitle)
            detail = L10n.snapUnavailable(name)
        }
        organizeFeedback.show(
            OrganizeFeedback(
                tone: outcome == .unavailable ? .error : .warning,
                title: title,
                detail: detail,
                displayDuration: outcome == .sizeLimited ? 2 : 7,
                detailLineLimit: 0
            ),
            on: screen
        )
    }

    func raise(_ window: AXWindow, sessionID: UUID, generation: Int) async -> AXError {
        mutationAdapter.remember(window)
        mutationAdapter.ax = ax
        let succeeded = await mutations.raise(window.identity, sessionID: sessionID, generation: generation)
        return succeeded ? .success : .cannotComplete
    }

    func cancelMutations(sessionID: UUID) {
        mutations.cancel(sessionID: sessionID)
    }

    func finishMutations(sessionID: UUID) {
        mutations.finish(sessionID: sessionID)
    }

    func hideLiveOverlays() {
        hideAllOverlays()
    }

    func refreshDivider() {
        divider.refresh()
    }

    func reloadMenu() {
        menuBar?.reloadMenu()
    }

    func closeConsole() {
        menuBar?.closeConsole()
    }

    func cachedOrganizeBehavior(for identity: WindowIdentity) -> WindowOrganizeWindowBehavior? {
        organizeBehaviorCache[identity]
    }

    func cacheOrganizeBehavior(_ behavior: WindowOrganizeWindowBehavior, for identity: WindowIdentity) {
        organizeBehaviorCache[identity] = behavior
    }

    private func framesMatch(_ lhs: CGRect?, _ rhs: CGRect?, tolerance: CGFloat) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return abs(lhs.minX - rhs.minX) <= tolerance
            && abs(lhs.minY - rhs.minY) <= tolerance
            && abs(lhs.width - rhs.width) <= tolerance
            && abs(lhs.height - rhs.height) <= tolerance
    }

    private func showOrganizeFeedback(
        issues: [WindowOrganizeIssue],
        skipped: [WindowIdentity],
        failed: Bool,
        rollbackFailed: [WindowIdentity] = [],
        area: WorkArea
    ) {
        guard let screen = displays.screen(for: area.display.id) else { return }
        let namedIssues = uniqueFeedbackIssues(issues)
        let primaryIssue = namedIssues.first
        let appName = primaryIssue.map { applicationName(for: $0.identity) }
        let title: String
        let detail: String

        if !rollbackFailed.isEmpty {
            title = L10n.text(.organizeFailedTitle)
            detail = L10n.text(.organizeRestoreFailedDetail)
        } else if failed {
            title = L10n.text(skipped.isEmpty ? .organizeFailedTitle : .organizeNoWindowsTitle)
            detail = feedbackDetail(for: namedIssues) ?? L10n.text(.organizeRestoredDetail)
        } else if !namedIssues.isEmpty {
            let hasFixed = namedIssues.contains { $0.behavior != .sizeConstrained }
            title = hasFixed ? L10n.text(.organizePartialTitle) : L10n.text(.organizeAdjustedTitle)
            detail = feedbackDetail(for: namedIssues) ?? L10n.organizeSkipped(skipped.count)
        } else {
            title = L10n.text(.organizePartialTitle)
            detail = L10n.organizeSkipped(skipped.count)
        }

        let ignoredBundle = primaryIssue?.identity.bundleID
        organizeFeedback.show(
            OrganizeFeedback(
                tone: failed || !rollbackFailed.isEmpty ? .error : .warning,
                title: title,
                detail: detail,
                restoreTitle: lastOrganizeSnapshot.isEmpty ? nil : L10n.text(.organizeRestoreAction),
                ignoreTitle: ignoredBundle == nil || appName == nil ? nil : L10n.organizeIgnore(appName!),
                onRestore: lastOrganizeSnapshot.isEmpty ? nil : { [weak self] in
                    Task { @MainActor in await self?.restoreLastOrganize(on: area) }
                },
                onIgnore: ignoredBundle.map { bundleID in
                    { [weak self] in self?.ignoreApplication(bundleID, name: appName ?? bundleID, on: area) }
                }
            ),
            on: screen
        )
    }

    private func issueDetail(_ issue: WindowOrganizeIssue, appName: String) -> String {
        switch issue.behavior {
        case .sizeConstrained:
            L10n.organizeNeedsSpace(appName)
        case .positionConstrained, .immutable, .unstable, .compliant:
            L10n.organizeKeptInPlace(appName)
        }
    }

    private func uniqueFeedbackIssues(_ issues: [WindowOrganizeIssue]) -> [WindowOrganizeIssue] {
        var seen = Set<String>()
        return issues.filter { issue in
            let name = applicationName(for: issue.identity)
            return seen.insert("\(issue.behavior.rawValue)|\(name)").inserted
        }
    }

    private func feedbackDetail(for issues: [WindowOrganizeIssue]) -> String? {
        let parts = issues.map { issueDetail($0, appName: applicationName(for: $0.identity)) }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    func applicationName(for identity: WindowIdentity) -> String {
        NSRunningApplication(processIdentifier: identity.pid)?.localizedName
            ?? identity.bundleID
            ?? L10n.text(.organizeNoWindowsTitle)
    }

    private func restoreLastOrganize(on area: WorkArea) async {
        let snapshot = lastOrganizeSnapshot
        lastOrganizeSnapshot = [:]
        var failed = false
        for entry in snapshot.values {
            let restored = await applyOrganizeFrame(entry.frame, to: entry.window)
            if restored.behavior != .compliant { failed = true }
        }
        guard let screen = displays.screen(for: area.display.id) else { return }
        organizeFeedback.show(
            OrganizeFeedback(
                tone: failed ? .error : .warning,
                title: L10n.text(failed ? .organizeFailedTitle : .organizeRestoredTitle),
                detail: L10n.text(failed ? .organizeRestoreFailedDetail : .organizeRestoredDetail)
            ),
            on: screen
        )
    }

    private func ignoreApplication(_ bundleID: String, name: String, on area: WorkArea) {
        guard !settings.excludedBundleIDs.contains(bundleID) else { return }
        settings.excludedBundleIDs.append(bundleID)
        persistSettings()
        organizeBehaviorCache = organizeBehaviorCache.filter { $0.key.bundleID != bundleID }
        guard let screen = displays.screen(for: area.display.id) else { return }
        organizeFeedback.show(
            OrganizeFeedback(
                tone: .warning,
                title: L10n.text(.organizeIgnoredTitle),
                detail: L10n.organizeIgnored(name)
            ),
            on: screen
        )
    }

    private func snappableWindows(on area: WorkArea) async -> [AXWindow] {
        var seen = Set<WindowIdentity>()
        var windows: [AXWindow] = []
        for ref in query.windows(excludingPID: ProcessInfo.processInfo.processIdentifier) {
            guard let window = await ax.resolveAsync(ref: ref) else { continue }
            guard !seen.contains(window.identity) else { continue }
            guard let frameAX = await ax.frame(of: window) else { continue }
            guard let owner = DisplayTargetResolver.workArea(
                containingWindowFrameAX: frameAX,
                from: displays.workAreas,
                primaryFlipHeight: displays.primaryFlipHeight
            ), owner.display.id == area.display.id else { continue }
            seen.insert(window.identity)
            windows.append(window)
        }
        return windows
    }

    private func flashZones(
        area: WorkArea,
        layout: Layout,
        duration: TimeInterval,
        workAreaAX: CGRect? = nil,
        showName: Bool = false,
        asPreview: Bool = false
    ) {
        let workAX = workAreaAX ?? CoordinateConverter.axRect(
            fromAppKit: area.visibleFrameAppKit,
            primaryFlipHeight: displays.primaryFlipHeight
        )
        let zones = (try? resolveLayout(layout, workAreaAX: workAX, gutter: CGFloat(settings.gutterPoints))) ?? []
        flash(
            zones: zones,
            on: area.display.id,
            duration: duration,
            asPreview: showName || asPreview,
            layoutName: showName ? L10n.layoutDisplayName(layout.name) : nil,
            showNumbers: nil
        )
    }

    private func flash(
        zones: [ResolvedZone],
        on displayID: DisplayIdentity.ID,
        duration: TimeInterval,
        asPreview: Bool,
        layoutName: String?,
        showNumbers: Bool?
    ) {
        previewHideWorkItem?.cancel()
        previewHideWorkItem = nil
        overlay.settings = settings
        overlay.primaryFlipHeight = displays.primaryFlipHeight
        let presentation = OverlayPresentation(layoutName: layoutName)
        let present: () -> Void = { [weak self] in
            guard let self else { return }
            self.divider.hideAll()
            if asPreview {
                self.overlay.showPreview(
                    displayID: displayID,
                    zones: zones,
                    presentation: presentation
                )
            } else {
                self.overlay.show(
                    displayID: displayID,
                    zones: zones,
                    highlight: .none,
                    presentation: presentation,
                    showNumbers: showNumbers
                )
            }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.previewHideWorkItem = nil
                let shouldHide = asPreview ? self.overlay.isPreviewVisible : !self.engine.isSessionActive
                guard shouldHide else {
                    self.divider.refresh()
                    return
                }
                self.overlay.fadeOutAll { [weak self] in
                    self?.divider.refresh()
                }
            }
            self.previewHideWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
        }
        if asPreview {
            DispatchQueue.main.async { present() }
        } else {
            present()
        }
    }

    /// Confirms a workspace restore by outlining the restored frames themselves.
    /// They are windows, not zones, so zone numbers stay off.
    func flashWorkspaceFrames(area: WorkArea, framesAX: [CGRect]) {
        guard !framesAX.isEmpty else { return }
        let zones = framesAX.enumerated().map { index, frame in
            ResolvedZone(zoneID: UUID(), number: index + 1, frameAX: frame)
        }
        flash(
            zones: zones,
            on: area.display.id,
            duration: 1.2,
            asPreview: false,
            layoutName: nil,
            showNumbers: false
        )
    }

    func openAccessibility() {
        if welcome != nil {
            if welcome?.jumpToAccessibilityPage() == true {
                return
            }
        }
        if accessibilityGuide == nil {
            accessibilityGuide = AccessibilityGuideWindowController(runtime: self)
        }
        accessibilityGuide?.show()
    }

    func accessibilityGranted() {
        drag.stop()
        drag.start()
        hotkeys.reregister()
        refreshTrustChrome()
        Log.trust.info("Accessibility granted")
    }

    func accessibilityGuideClosed() {
        accessibilityGuide = nil
        refreshTrustChrome()
    }

    func refreshTrustChrome() {
        menuBar?.reloadMenu()
        menuBar?.updateTrustAppearance()
        settingsWindow?.refreshAccessStatus()
    }

    func noteQuickSnapperUI(showing: Bool) {
        if showing, !quickSnapperUIActive {
            quickSnapperUIActive = true
            uiSession.enterRegular()
        } else if !showing, quickSnapperUIActive {
            quickSnapperUIActive = false
            uiSession.leaveRegular()
        }
    }

    func noteWorkspaceSwitcherUI(showing: Bool) {
        // Nonactivating HUD. Quick Snapper's UI session calls NSApp.activate.
    }

    func resolvedZones(for area: WorkArea?) -> [ResolvedZone] {
        resolvedZones(for: area, layoutOverride: nil)
    }

    func gridCoverage(for area: WorkArea?) -> (cells: [GridCell], gutter: CGFloat, workAreaAX: CGRect) {
        gridCoverage(for: area, layoutOverride: nil)
    }

    func resolvedZones(for area: WorkArea?, layoutOverride: Layout.ID?) -> [ResolvedZone] {
        guard let area, let layout = layout(for: area, override: layoutOverride) else { return [] }
        return cachedResolvedZones(layout: layout, area: area)
    }

    func gridCoverage(
        for area: WorkArea?,
        layoutOverride: Layout.ID?
    ) -> (cells: [GridCell], gutter: CGFloat, workAreaAX: CGRect) {
        let gutter = CGFloat(settings.gutterPoints)
        guard let area else { return ([], gutter, .null) }
        guard let layout = layout(for: area, override: layoutOverride),
              layout.kind == .grid,
              let spec = layout.grid
        else {
            return ([], gutter, .null)
        }
        let workAX = CoordinateConverter.axRect(
            fromAppKit: area.visibleFrameAppKit,
            primaryFlipHeight: displays.primaryFlipHeight
        )
        return (GridCoverage.cells(spec: spec, workAreaAX: workAX), gutter, workAX)
    }

    func allResolvedLayouts(for area: WorkArea?) -> [(layout: Layout, zones: [ResolvedZone])] {
        guard let area else { return [] }
        let assignedID = document.layout(for: area.display.id)?.id
        return document.orderedLayouts(assignedID: assignedID).compactMap { layout in
            let zones = cachedResolvedZones(layout: layout, area: area)
            guard !zones.isEmpty else { return nil }
            return (layout, zones)
        }
    }

    func setShowLayoutStrip(_ enabled: Bool) {
        settings.showLayoutStrip = enabled
        persistSettings()
    }

    func setCaptureFullyOccludedWindows(_ enabled: Bool) {
        guard settings.captureFullyOccludedWindows != enabled else { return }
        settings.captureFullyOccludedWindows = enabled
        // Save only — skip persistSettings()/reloadMenu() so the switch animation
        // is not interrupted by preview refresh and a full console rebuild.
        if canPersistSettings { try? settingsStore.save(settings) }
        settingsWindow?.refreshWorkspaceCaptureSetting()
        menuBar?.refreshWorkspaceCaptureSetting()
    }

    /// Master switch for every snap entry point (drag, Quick Snapper, hotkeys).
    /// Turning it off mid-drag cancels the live session so no overlay or
    /// pending write outlives the setting.
    func setSnapEnabled(_ enabled: Bool) {
        guard settings.snapEnabled != enabled else { return }
        settings.snapEnabled = enabled
        persistSettings()
        if !enabled, engine.isSessionActive {
            engine.cancelSession()
        }
    }

    func setPreviewLayoutOnSelect(_ enabled: Bool) {
        settings.previewLayoutOnSelect = enabled
        persistSettings()
        if !enabled {
            previewHideWorkItem?.cancel()
            previewHideWorkItem = nil
            if !engine.isSessionActive {
                overlay.hideAll()
                divider.refresh()
            }
        }
    }

    func invalidateResolvedLayoutCache() {
        resolvedLayoutCache.removeAll()
    }

    private func layout(for area: WorkArea, override: Layout.ID?) -> Layout? {
        if let override {
            return document.layouts.first(where: { $0.id == override })
        }
        return document.layout(for: area.display.id)
    }

    private func cachedResolvedZones(layout: Layout, area: WorkArea) -> [ResolvedZone] {
        let workAX = CoordinateConverter.axRect(
            fromAppKit: area.visibleFrameAppKit,
            primaryFlipHeight: displays.primaryFlipHeight
        )
        let key = ResolvedLayoutCacheKey(
            layoutID: layout.id,
            displayID: area.display.id,
            gutter: settings.gutterPoints,
            width: Int(workAX.width.rounded()),
            height: Int(workAX.height.rounded()),
            updatedAt: layout.updatedAt.timeIntervalSinceReferenceDate
        )
        if let cached = resolvedLayoutCache[key] {
            return cached
        }
        let zones = (try? resolveLayout(layout, workAreaAX: workAX, gutter: CGFloat(settings.gutterPoints))) ?? []
        resolvedLayoutCache[key] = zones
        return zones
    }

    func resolvedZones(layout: Layout, area: WorkArea) -> [ResolvedZone] {
        cachedResolvedZones(layout: layout, area: area)
    }

    var allowsProFeatures: Bool { license.allowsPro }

    @discardableResult
    func requestProAccess(for feature: LicenseFeature) -> Bool {
        if license.allowsPro { return true }
        presentProPaywall(for: feature)
        return false
    }

    func handleOpenURLs(_ urls: [URL]) {
        for url in urls {
            license.handleOpenURL(url)
        }
        if urls.contains(where: { $0.scheme?.lowercased() == "zonebox" }) {
            openLicenseSettings()
        }
    }

    private func presentProPaywall(for feature: LicenseFeature) {
        let alert = NSAlert()
        alert.messageText = L10n.text(.licensePaywallTitle)
        switch feature {
        case .workspace: alert.informativeText = L10n.text(.licensePaywallWorkspace)
        case .pin: alert.informativeText = L10n.text(.licensePaywallPin)
        case .quickSnapper: alert.informativeText = L10n.text(.licensePaywallQuickSnapper)
        }
        alert.addButton(withTitle: L10n.text(.licensePaywallBuy))
        alert.addButton(withTitle: L10n.text(.licensePaywallEnter))
        alert.addButton(withTitle: L10n.text(.licensePaywallLater))
        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            NSWorkspace.shared.open(LicenseConfig.checkoutURL)
        case .alertSecondButtonReturn:
            openLicenseSettings()
        default:
            break
        }
    }

    private func showLayoutRecovery(_ recovery: LayoutStore.Recovery?) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        if let recovery {
            alert.messageText = L10n.text(recovery.restoredBackup ? .storeRecoveredTitle : .storeResetTitle)
            alert.informativeText = L10n.text(recovery.restoredBackup ? .storeRecoveredDetail : .storeResetDetail)
        } else {
            alert.messageText = L10n.text(.storeUnavailableTitle)
            alert.informativeText = L10n.text(.storeUnavailableDetail)
        }
        alert.addButton(withTitle: L10n.text(.storeRecoveryContinue))
        alert.addButton(withTitle: L10n.text(.storeRecoveryReveal))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting([recovery?.originalFile ?? layoutStore.fileURL])
        }
    }

    /// Startup and screen-change reconciliation may continue with a read-only document.
    private func persist() {
        if canPersistLayouts {
            do { try layoutStore.save(document) }
            catch { Log.store.error("Layout save failed: \(error.localizedDescription, privacy: .public)") }
        }
        refreshAfterDocumentChange()
    }

    func saveDocument(_ candidate: StoreDocument) -> Bool {
        guard canPersistLayouts else {
            showSaveFailure(.storeSaveFailedTitle, reason: L10n.text(.storeUnavailableDetail))
            return false
        }
        do {
            try layoutStore.save(candidate)
        } catch {
            Log.store.error("Layout save failed: \(error.localizedDescription, privacy: .public)")
            showSaveFailure(.storeSaveFailedTitle, reason: error.localizedDescription)
            return false
        }
        document = candidate
        refreshAfterDocumentChange()
        return true
    }

    private func showSaveFailure(_ title: L10nKey, reason: String) {
        guard let screen = displays.area(containingAppKit: NSEvent.mouseLocation)
            .flatMap({ displays.screen(for: $0.display.id) }) ?? NSScreen.main else { return }
        organizeFeedback.show(
            OrganizeFeedback(tone: .error, title: L10n.text(title), detail: reason,
                             displayDuration: 8, detailLineLimit: 0),
            on: screen
        )
    }

    private func refreshAfterDocumentChange() {
        invalidateResolvedLayoutCache()
        persistSettings()
        divider.refresh()
    }

    func persistSettings() {
        if canPersistSettings { try? settingsStore.save(settings) }
        overlay.settings = settings
        overlay.primaryFlipHeight = displays.primaryFlipHeight
        if overlay.isVisible {
            overlay.refreshVisible()
        }
        editor?.applySettings(settings)
        settingsWindow?.refreshPreview()
    }

    func presentLaunchOnboarding(
        resume: OnboardingPage? = nil,
        forceTour: Bool = false,
        suppressTour: Bool = false
    ) {
        let decision = OnboardingPolicy.launchDecision(
            OnboardingLaunchInput(
                completedVersion: settings.onboardingCompletedVersion,
                currentVersion: OnboardingPolicy.currentVersion,
                trusted: trust.isTrusted(),
                forceTour: forceTour,
                suppressTour: suppressTour,
                resumePage: resume
            )
        )
        switch decision {
        case .welcomeTour:
            openWelcomeTour(resume: resume)
        case .accessibilityGuide:
            openAccessibility()
        case .none:
            break
        }
    }

    func openWelcomeTour(resume: OnboardingPage? = nil) {
        accessibilityGuide?.close()
        if let welcome {
            welcome.show()
            return
        }
        welcome = WelcomeWindowController(runtime: self, resume: resume)
        welcome?.show()
    }

    func welcomeDidClose() {
        welcome = nil
        refreshSnappableOwnWindows()
    }

    func markOnboardingCompleted() {
        settings.onboardingCompletedVersion = OnboardingPolicy.currentVersion
        persistSettings()
    }

    func noteUserSnapCompleted() {
        welcome?.handle(.snapCompleted)
    }

    func welcomeDisplayID() -> DisplayIdentity.ID? {
        welcome?.targetDisplayID()
    }

    func settingsWindowDidChangeLoginItem() {
        settingsWindow?.refreshLoginSwitch()
    }

    func setHoverPinEnabled(_ enabled: Bool) {
        settings.hoverPinEnabled = enabled
        persistSettings()
        pinHover.settingsChanged()
        if !enabled { pinHover.hideImmediately() }
    }

    func setHotkeyRecording(_ recording: Bool) {
        hotkeys.setRecordingPaused(recording)
    }

    func updateHotkey(_ id: ShortcutCustomizationID, to chord: KeyChord) -> ShortcutBindingIssue? {
        if let issue = ShortcutCatalog.validate(chord, replacing: id, in: settings) {
            return issue
        }
        settings = ShortcutCatalog.applying(chord, to: id, in: settings)
        persistSettings()
        hotkeys.reregister()
        shortcutPanel?.applyLanguage()
        return nil
    }

    func resetHotkey(_ id: ShortcutCustomizationID) -> ShortcutBindingIssue? {
        updateHotkey(id, to: ShortcutCatalog.chord(for: id, in: .default))
    }

    func resetAllHotkeys() {
        settings = ShortcutCatalog.resettingAll(in: settings)
        persistSettings()
        hotkeys.reregister()
        shortcutPanel?.applyLanguage()
        workspaceSwitcher.applyLanguage()
    }

    func applyLanguage() {
        menuBar?.reloadMenu()
        menuBar?.updateTrustAppearance()
        pins.refreshAppearance()
        pinHover.refreshAppearance()
        settingsWindow?.applyLanguage()
        welcome?.applyLanguage()
        accessibilityGuide?.applyLanguage()
        editor?.applyLanguage()
        shortcutPanel?.applyLanguage()
        workspaceSwitcher.applyLanguage()
    }

    func setUILanguage(_ preference: AppLanguagePreference) {
        settings.uiLanguage = preference
        persistSettings()
        LanguageCenter.shared.applyPreference(preference)
    }

    private func observeSystem() {
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            guard let runtime = self else { return }
            Task { @MainActor in
                runtime.displays.refresh(document: &runtime.document)
                runtime.overlay.rebuild(workAreas: runtime.displays.workAreas, screens: NSScreen.screens)
                runtime.divider.rebuild(workAreas: runtime.displays.workAreas, screens: NSScreen.screens)
                runtime.invalidateResolvedLayoutCache()
                runtime.persist()
                runtime.workspace.displaysDidChange()
                runtime.workspaceSwitcher.displaysDidChange()
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            guard let runtime = self else { return }
            Task { @MainActor in
                if let pid {
                    runtime.catalog.drop(pid: pid)
                    runtime.pins.drop(pid: pid)
                    let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                    runtime.workspace.applicationDidTerminate(pid: pid, bundleID: app?.bundleIdentifier)
                    runtime.divider.refresh()
                }
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let runtime = self else { return }
            Task { @MainActor in
                runtime.hideAllOverlays()
                runtime.workspace.pause()
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let runtime = self else { return }
            Task { @MainActor in runtime.workspace.resume() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            guard let runtime = self else { return }
            Task { @MainActor in
                runtime.hideAllOverlays()
                runtime.workspace.pause()
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let runtime = self else { return }
            Task { @MainActor in runtime.workspace.resume() }
        }
#if DEBUG
        observeDebugTriggers()
#endif
    }

#if DEBUG
    func openMenuBarConsoleForDebug() {
        menuBar?.showConsole()
    }

    /// Debug builds accept workspace commands over distributed notifications so
    /// capture/restore can be exercised from a script without synthesizing
    /// hotkeys (which needs Accessibility for the sending process):
    ///   `com.fancyzone.app.debug.applyWorkspace`    object: profile UUID or nil
    ///   `com.fancyzone.app.debug.captureWorkspace`  object: profile name or nil
    ///   `com.fancyzone.app.debug.workspaceSwitcher` object: invoke | beginSave |
    ///     toggleCaptureScope | save | dismiss
    private func observeDebugTriggers() {
        let center = DistributedNotificationCenter.default()
        center.addObserver(
            forName: Notification.Name("\(AppIdentity.bundleID).workspaceSwitcher"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let runtime = self,
                  let event = Self.debugSwitcherEvent(named: note.object as? String)
            else { return }
            Task { @MainActor in runtime.handleWorkspaceSwitcher(event) }
        }
        center.addObserver(
            forName: Notification.Name("\(AppIdentity.bundleID).applyWorkspace"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let runtime = self else { return }
            let id = (note.object as? String).flatMap(UUID.init(uuidString:))
            Task { @MainActor in
                if let id {
                    runtime.workspace.apply(profileID: id)
                } else {
                    runtime.workspace.applyCurrentOrMostRecent()
                }
            }
        }
        center.addObserver(
            forName: Notification.Name("\(AppIdentity.bundleID).captureWorkspace"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let runtime = self else { return }
            let name = note.object as? String
            Task { @MainActor in
                runtime.workspace.capture(name: name ?? runtime.workspace.suggestedCaptureName())
            }
        }
    }

    private static func debugSwitcherEvent(named name: String?) -> WorkspaceSwitcherEvent? {
        switch name {
        case "invoke": .invoke
        case "beginSave": .beginSave
        case "toggleCaptureScope": .toggleCaptureScope
        case "save": .save
        case "dismiss": .dismiss
        default: nil
        }
    }
#endif
}

private struct ResolvedLayoutCacheKey: Hashable {
    var layoutID: Layout.ID
    var displayID: DisplayIdentity.ID
    var gutter: Int
    var width: Int
    var height: Int
    var updatedAt: TimeInterval
}

private struct PendingLayoutPreview {
    var layout: Layout
    var area: WorkArea
}


extension AppRuntime: SnapRuntimeHosting {}
extension AppRuntime: DragRuntimeHosting {}
extension AppRuntime: DividerRuntimeHosting {}
extension AppRuntime: PinRuntimeHosting {}
extension AppRuntime: PinHoverRuntimeHosting {}
extension AppRuntime: WorkspaceRuntimeHosting {}
extension AppRuntime: HotkeyRuntimeHosting {}

extension AppRuntime: RuntimeModeOwning {
    func allows(_ capability: RuntimeCapability) -> Bool { mutations.allows(capability) }
    func begin(_ request: RuntimeModeRequest) -> Bool { mutations.begin(request) }
    func end(_ request: RuntimeModeRequest) { mutations.end(request) }
}

extension AppRuntime: RuntimeTrusting {
    func isTrusted() -> Bool { trust.isTrusted() }
}

extension AppRuntime: RuntimeDisplayCatalog {
    var workAreas: [WorkArea] { displays.workAreas }
    var primaryFlipHeight: CGFloat { displays.primaryFlipHeight }
    func area(containingAppKit point: CGPoint) -> WorkArea? { displays.area(containingAppKit: point) }
    func isActive(displayID: DisplayIdentity.ID) -> Bool { displays.isActive(displayID: displayID) }
    func screen(for displayID: DisplayIdentity.ID) -> NSScreen? { displays.screen(for: displayID) }
}

extension AppRuntime: WorkspaceSwitcherHosting {}
