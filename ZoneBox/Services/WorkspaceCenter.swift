import AppKit
import ZoneBoxCore

@MainActor
final class WorkspaceCenter {
    unowned var runtime: WorkspaceRuntimeHosting!

    private struct WindowCandidate {
        var sample: ProfileCapture.WindowSample
        var handle: AXWindow
        var windowServerIndex: Int?
        var isMinimized = false
        var isHiddenApp = false
    }

    private struct CandidateSet {
        var candidates: [WindowCandidate] = []
        /// Running saved apps whose standard windows exist but cannot be
        /// reached from this Space (another Space or native full screen).
        /// Reopening them would yank the user to that Space, so restore only
        /// reports them.
        var unreachableBundleIDs: Set<String> = []
    }

    /// Cold launches of heavy apps (editors, Electron shells) routinely take
    /// longer than 15s before their first standard window appears.
    static let launchTimeout: TimeInterval = WorkspaceRestore.launchTimeout

    /// After `NSRunningApplication.unhide()` the app's windows re-enter the
    /// CGWindowList a frame or two later; re-querying immediately misses them.
    private static let unhideSettleNanoseconds: UInt64 = 300_000_000

    /// Unminimize animates; the AX frame is not final until it lands.
    private static let unminimizeSettleNanoseconds: UInt64 = 400_000_000

    /// A cold Simulator launch starts its device boot on its own. Give it
    /// time to appear as Booting before deciding whether to boot one ourselves.
    private static let simulatorBootProbeNanoseconds: UInt64 = 1_500_000_000

    /// Census cadence while placements are pending. One second keeps AX
    /// traffic low but still catches a window within a launch's first frames.
    private static let censusIntervalNanoseconds: UInt64 = 1_000_000_000

    private struct PendingPlacement: Identifiable {
        var id = UUID()
        var bundleID: String
        /// Saved frame relative to the display's work area; resolved against
        /// the live work area when the window finally appears.
        var frame: NormalizedRect
        var displayID: DisplayIdentity.ID
        var expiresAt: Date
    }

    private struct ObservedWindow {
        var pendingID: UUID?
        var target: PendingPlacement
        var lastFrame: CGRect
        var stableSamples: Int
        var rejectedAttempts = 0
    }

    private var pending: [PendingPlacement] = []
    private var observed: [WindowIdentity: ObservedWindow] = [:]
    private var baseline: Set<WindowIdentity> = []
    private var censusTask: Task<Void, Never>?
    private var paused = false
    /// Splash / chrome windows that failed placement. They must not keep
    /// reserving a zone, but a later resize can revive the same identity.
    private var ignoredWindows: [WindowIdentity: CGRect] = [:]

    func start() {
        resetBaseline()
        updateCensus()
    }

    func stop() {
        censusTask?.cancel()
        censusTask = nil
        pending.removeAll()
        observed.removeAll()
        baseline.removeAll()
        ignoredWindows.removeAll()
    }

    func pause() {
        paused = true
        censusTask?.cancel()
        censusTask = nil
    }

    func resume() {
        paused = false
        resetBaseline()
        updateCensus()
    }

    func displaysDidChange() {
        observed.removeAll()
        ignoredWindows.removeAll()
        resetBaseline()
        updateCensus()
    }

    func applicationDidTerminate(pid: pid_t, bundleID: String?) {
        observed = observed.filter { $0.key.pid != pid }
        ignoredWindows = ignoredWindows.filter { $0.key.pid != pid }
        updateCensus()
        guard let bundleID else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.nanoseconds(WorkspaceRestore.terminationRecheckDelay))
            guard let self else { return }
            let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
            if WorkspaceRestore.shouldDropPendingOnTermination(
                bundleID: bundleID,
                remainingRunningBundleIDs: running
            ) {
                pending.removeAll { $0.bundleID == bundleID }
                Log.workspace.info("Apply pending dropped after exit app=\(bundleID, privacy: .public)")
            } else {
                Log.workspace.info("Apply pending kept after helper exit app=\(bundleID, privacy: .public)")
            }
            updateCensus()
        }
    }

    func capture(
        name: String,
        replacing profileID: WorkspaceProfile.ID? = nil,
        displayID: DisplayIdentity.ID? = nil
    ) {
        guard runtime.requestProAccess(for: .workspace) else { return }
        Task { @MainActor [weak self] in
            await self?.captureNow(name: name, replacing: profileID, displayID: displayID)
        }
    }

    func captureImmediately(onCreated: ((WorkspaceProfile.ID) -> Void)? = nil) {
        guard runtime.requestProAccess(for: .workspace) else { return }
        Task { @MainActor [weak self] in
            await self?.captureNow(
                name: self?.suggestedCaptureName() ?? L10n.text(.workspaceDefaultName),
                replacing: nil,
                preferExistingArrangement: true,
                includeHotkeyHint: true,
                onCreated: onCreated
            )
        }
    }

    func capturePreview() -> (applicationCount: Int, displayCount: Int) {
        let sections = captureSections(from: collectVisibleSamples())
        return (Self.applicationCount(of: sections), sections.count)
    }

    /// What a save would record right now, for both the whole desk and, when
    /// a scope choice is offered, the pointer's display alone. One window
    /// enumeration feeds every field so the switcher can call this per key.
    func captureSummary() -> WorkspaceCaptureSummary {
        let samples = collectVisibleSamples()
        let sections = captureSections(from: samples)
        let context = capturePromptContext(sections: sections)
        var thisDisplay: WorkspaceCaptureSummary.DisplayScope?
        if context.offersDisplayChoice, let displayID = context.thisDisplayID {
            let scoped = ProfileCapture.sections(sections, limitedTo: displayID)
            thisDisplay = WorkspaceCaptureSummary.DisplayScope(
                id: displayID,
                name: context.thisDisplayName,
                applicationCount: Self.applicationCount(of: scoped),
                suggestedName: suggestedName(sections: scoped, samples: samples)
            )
        }
        return WorkspaceCaptureSummary(
            applicationCount: Self.applicationCount(of: sections),
            displayCount: sections.count,
            suggestedName: suggestedName(sections: sections, samples: samples),
            thisDisplay: thisDisplay
        )
    }

    func updateProfileFromCurrent(id: WorkspaceProfile.ID) {
        guard runtime.requestProAccess(for: .workspace) else { return }
        guard let existing = runtime.document.profiles.first(where: { $0.id == id }) else {
            NSSound.beep()
            return
        }
        Task { @MainActor [weak self] in
            await self?.captureNow(
                name: existing.name,
                replacing: existing.id,
                undoSnapshot: existing
            )
        }
    }

    func capturePromptContext() -> WorkspaceCapturePromptContext {
        capturePromptContext(sections: captureSections(from: collectVisibleSamples()))
    }

    private func capturePromptContext(sections: [ProfileSection]) -> WorkspaceCapturePromptContext {
        let area = runtime.area(containingAppKit: NSEvent.mouseLocation)
        let pointerID = area?.display.id
        let offers = ProfileCapture.offersThisDisplayScope(sections: sections, pointerDisplayID: pointerID)
        return WorkspaceCapturePromptContext(
            contentDisplayCount: sections.count,
            thisDisplayID: offers ? pointerID : nil,
            thisDisplayName: offers ? (area?.display.localizedName ?? "") : ""
        )
    }

    func suggestedCaptureName(displayID: DisplayIdentity.ID? = nil) -> String {
        let samples = collectVisibleSamples()
        let sections = ProfileCapture.sections(captureSections(from: samples), limitedTo: displayID)
        return suggestedName(sections: sections, samples: samples)
    }

    private func suggestedName(
        sections: [ProfileSection],
        samples: [ProfileCapture.WindowSample]
    ) -> String {
        let names = sections.flatMap { section in
            AppPlacementRule.readingOrder(section.rules).map { rule -> String in
                if let sample = samples.first(where: { $0.identity.bundleID == rule.bundleID }) {
                    return applicationName(for: sample.identity)
                }
                return applicationName(forBundleID: rule.bundleID)
            }
        }
        return WorkspaceProfile.suggestedName(appNames: names, fallback: L10n.text(.workspaceDefaultName))
    }

    private static func applicationCount(of sections: [ProfileSection]) -> Int {
        Set(sections.flatMap(\.rules).map(\.bundleID)).count
    }

    func apply(profileID: WorkspaceProfile.ID) {
        guard runtime.requestProAccess(for: .workspace) else { return }
        guard let profile = runtime.document.profiles.first(where: { $0.id == profileID }) else {
            NSSound.beep()
            return
        }
        guard runtime.beginWindowTransaction() else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { runtime.finishWindowTransaction() }
            await applyNow(profile)
        }
    }

    func applyCurrentOrMostRecent() {
        let profile = runtime.document.activeProfileID
            .flatMap { id in runtime.document.profiles.first(where: { $0.id == id }) }
            ?? runtime.document.profiles.max(by: { $0.updatedAt < $1.updatedAt })
        guard let profile else {
            NSSound.beep()
            return
        }
        apply(profileID: profile.id)
    }

    func updateProfile(_ profile: WorkspaceProfile) {
        var copy = profile
        copy.updatedAt = Date()
        var next = runtime.document
        next.upsertProfile(copy)
        guard runtime.saveDocument(next) else {
            runtime.refreshWorkspaceSettings()
            return
        }
        runtime.reloadMenu()
        runtime.refreshWorkspaceSettings()
        updateCensus()
    }

    func deleteProfile(id: WorkspaceProfile.ID) {
        var next = runtime.document
        guard next.deleteProfile(id: id), runtime.saveDocument(next) else { return }
        pending.removeAll()
        observed.removeAll()
        ignoredWindows.removeAll()
        runtime.reloadMenu()
        runtime.refreshWorkspaceSettings()
        updateCensus()
    }

    private func captureNow(
        name: String,
        replacing profileID: WorkspaceProfile.ID?,
        displayID: DisplayIdentity.ID? = nil,
        preferExistingArrangement: Bool = false,
        includeHotkeyHint: Bool = false,
        undoSnapshot: WorkspaceProfile? = nil,
        onCreated: ((WorkspaceProfile.ID) -> Void)? = nil
    ) async {
        guard runtime.allows(.censusWindows), runtime.mode == .idle else {
            NSSound.beep()
            return
        }
        guard runtime.isTrusted() else {
            runtime.openAccessibility()
            return
        }
        let candidates = await collectCandidates(visibleOnly: true).candidates.filter {
            isEligibleForWorkspaceCapture($0.sample.identity)
        }
        var sections = captureSections(from: candidates.map(\.sample))
        let existing = profileID.flatMap { id in runtime.document.profiles.first(where: { $0.id == id }) }
        if let existing {
            let available = Set(runtime.workAreas.map(\.display.id))
            guard let merged = ProfileCapture.mergedRecaptureSections(
                existing: existing.sections,
                captured: sections,
                availableDisplayIDs: available
            ) else {
                NSSound.beep()
                showFeedback(
                    title: L10n.text(.workspaceCaptureEmptyTitle),
                    detail: L10n.text(.workspaceCaptureEmptyDetail),
                    tone: .error
                )
                return
            }
            sections = merged
        } else {
            sections = ProfileCapture.sections(sections, limitedTo: displayID)
        }
        Log.workspace.info(
            "Capture visibleWindows=\(candidates.count, privacy: .public) sections=\(sections.count, privacy: .public) rules=\(sections.reduce(0) { $0 + $1.rules.count }, privacy: .public)"
        )
        for section in sections {
            for rule in section.rules {
                Log.workspace.info(
                    "Capture rule display=\(section.space.displayID.uuidString.prefix(8), privacy: .public) frame=\(Self.describe(rule.frame), privacy: .public) app=\(rule.bundleID, privacy: .public)"
                )
            }
        }
        guard !sections.isEmpty else {
            NSSound.beep()
            showFeedback(
                title: L10n.text(.workspaceCaptureEmptyTitle),
                detail: L10n.text(.workspaceCaptureEmptyDetail),
                tone: .error
            )
            return
        }

        if preferExistingArrangement, profileID == nil,
           var existingMatch = runtime.document.profiles.first(where: { $0.hasSameArrangement(as: sections) })
        {
            existingMatch.updatedAt = Date()
            guard saveActiveProfile(existingMatch) else { return }
            runtime.reloadMenu()
            runtime.refreshWorkspaceSettings()
            resetBaseline()
            updateCensus()
            showFeedback(
                title: String(format: L10n.text(.workspaceAlreadySavedTitle), existingMatch.name),
                detail: "",
                tone: .success
            )
            return
        }

        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let desiredName = trimmed.isEmpty ? L10n.text(.workspaceDefaultName) : trimmed
        let now = Date()
        let profile = WorkspaceProfile(
            id: existing?.id ?? UUID(),
            name: LayoutEditTransaction.uniqueName(
                base: desiredName,
                existingNames: runtime.document.profiles.filter { $0.id != profileID }.map(\.name)
            ),
            sections: sections,
            launchMissingApps: existing?.launchMissingApps ?? true,
            createdAt: existing?.createdAt ?? now,
            updatedAt: now
        )
        guard saveActiveProfile(profile) else { return }
        runtime.reloadMenu()
        runtime.refreshWorkspaceSettings()
        resetBaseline()
        updateCensus()
        if existing == nil {
            onCreated?(profile.id)
        }
        var detail = L10n.workspaceCapturedDetail(
            name: profile.name,
            displayCount: profile.sections.count,
            applicationCount: profile.applicationCount
        )
        if includeHotkeyHint, existing == nil {
            let chord = runtime.settings.applyWorkspaceHotkey.displayCaps.joined()
            detail += " · " + String(format: L10n.text(.workspaceCapturedHotkeyDetail), chord)
        }
        let snapshotForUndo = existing == nil ? nil : undoSnapshot
        showFeedback(
            title: L10n.text(existing == nil ? .workspaceCapturedTitle : .workspaceUpdatedTitle),
            detail: detail,
            tone: .success,
            restoreTitle: snapshotForUndo == nil ? nil : L10n.text(.workspaceUndoAction),
            onRestore: snapshotForUndo.map { snapshot in
                { [weak self] in self?.restoreUndoSnapshot(snapshot) }
            }
        )
    }

    private func saveActiveProfile(_ profile: WorkspaceProfile) -> Bool {
        var next = runtime.document
        next.upsertProfile(profile)
        next.activeProfileID = profile.id
        return runtime.saveDocument(next)
    }

    private func restoreUndoSnapshot(_ snapshot: WorkspaceProfile) {
        guard saveActiveProfile(snapshot) else { return }
        runtime.reloadMenu()
        runtime.refreshWorkspaceSettings()
        updateCensus()
    }

    private func applyNow(_ profile: WorkspaceProfile) async {
        if !runtime.allows(.mutateWindows) || runtime.isEditorOpen || runtime.mode == .snapping {
            NSSound.beep()
            return
        }
        guard runtime.isTrusted() else {
            runtime.openAccessibility()
            return
        }

        var profile = profile
        let fallbackDisplayID = runtime.area(containingAppKit: NSEvent.mouseLocation)?.display.id
            ?? runtime.workAreas.first?.display.id
        profile.sections = WorkspaceRestore.remappedSections(
            profile.sections,
            availableDisplayIDs: Set(runtime.workAreas.map(\.display.id)),
            fallbackDisplayID: fallbackDisplayID
        )

        pending.removeAll()
        observed.removeAll()
        ignoredWindows.removeAll()
        var workAreasBySection: [DisplayIdentity.ID: CGRect] = [:]
        for section in profile.sections {
            guard let area = runtime.workAreas.first(where: { $0.display.id == section.space.displayID }) else {
                continue
            }
            workAreasBySection[section.space.displayID] = workAreaAX(for: area)
        }
        profile = WorkspaceProfileMigration.resolving(
            profile,
            layouts: runtime.document.layouts,
            workAreasByDisplay: workAreasBySection,
            gutter: CGFloat(runtime.settings.gutterPoints)
        )
        let restorableBundleIDs = ProfilePlan.restorableBundleIDs(
            profile: profile,
            availableDisplayIDs: Set(workAreasBySection.keys)
        )
        let collected = await collectCandidates(restorableBundleIDs: restorableBundleIDs)
        let candidates = collected.candidates
        let handles = Dictionary(uniqueKeysWithValues: candidates.map { ($0.sample.identity, $0.handle) })
        let candidatesByIdentity = Dictionary(uniqueKeysWithValues: candidates.map { ($0.sample.identity, $0) })
        let outcome = ProfilePlan.make(
            profile: profile,
            workAreasBySection: workAreasBySection,
            candidates: candidates.map(\.sample)
        )
        Log.workspace.info(
            "Apply profile=\(profile.name, privacy: .public) candidates=\(candidates.count, privacy: .public) placements=\(outcome.sections.reduce(0) { $0 + $1.placements.count }, privacy: .public) missing=\(outcome.missingBundleIDs.joined(separator: ","), privacy: .public) unreachable=\(collected.unreachableBundleIDs.sorted().joined(separator: ","), privacy: .public) skippedDisplays=\(outcome.skippedDisplayIDs.count, privacy: .public)"
        )

        await revealPlannedWindows(outcome: outcome, candidates: candidatesByIdentity)

        var issues: [WindowOrganizeIssue] = []
        var skippedWindows: [WindowIdentity] = []
        var restoredWindows: [AXWindow] = []
        var movedWindows: [WindowIdentity] = []

        for sectionPlan in outcome.sections {
            // The executor carries a layout for Organize's sake; workspace
            // placements are explicit frames, so the display's current layout
            // is passed through untouched and never assigned.
            guard runtime.isActive(displayID: sectionPlan.displayID),
                  let area = runtime.workAreas.first(where: { $0.display.id == sectionPlan.displayID }),
                  let layout = runtime.document.layout(for: sectionPlan.displayID)
            else { continue }
            let initialSkipped = sectionPlan.placements.map(\.identity).filter { handles[$0] == nil }
            let entries = sectionPlan.placements.compactMap { placement -> (identity: WindowIdentity, handle: AXWindow)? in
                return handles[placement.identity].map { (placement.identity, $0) }
            }
            let placements = Dictionary(uniqueKeysWithValues: sectionPlan.placements.map { ($0.identity, $0) })
            let workAX = sectionPlan.workAreaAX
            let zones = runtime.resolvedZones(layout: layout, area: area)
            let result = await WindowOrganizeExecutor.execute(
                windows: entries,
                initialSkipped: initialSkipped,
                acceptance: .placement,
                makePlan: { identities in
                    let filtered = identities.compactMap { placements[$0] }
                    guard filtered.count == identities.count else { return nil }
                    return WindowOrganizeAttemptPlan(layout: layout, placements: filtered, workAreaAX: workAX)
                },
                readFrame: { [weak self] window in await self?.runtime.ax.frame(of: window) },
                applyFrame: { [weak self] frame, window in
                    guard let self else {
                        return WindowOrganizeApplication(actualFrameAX: nil, behavior: .immutable)
                    }
                    return await self.runtime.applyWorkspaceFrame(frame, to: window, sessionID: UUID(), generation: 1)
                },
                onIssues: { observedIssues in
                    for issue in observedIssues {
                        issues.removeAll { $0.identity == issue.identity }
                        issues.append(issue)
                        self.runtime.cacheOrganizeBehavior(issue.behavior, for: issue.identity)
                    }
                }
            )
            switch result {
            case .success(_, let moves, let skipped):
                Log.workspace.info(
                    "Apply section display=\(sectionPlan.displayID.uuidString.prefix(8), privacy: .public) moved=\(moves.count, privacy: .public) skipped=\(skipped.count, privacy: .public)"
                )
                appendUnique(moves.map { $0.identity }, to: &movedWindows)
                appendUnique(skipped, to: &skippedWindows)
                for move in moves {
                    runtime.catalog.record(
                        UnsnapRecord(
                            identity: move.identity,
                            originalFrameAX: move.originalFrameAX,
                            snappedFrameAX: move.appliedFrameAX,
                            zoneIDs: Self.zoneMembership(for: move.appliedFrameAX, in: zones)
                        ),
                        displayID: sectionPlan.displayID
                    )
                    if let window = handles[move.identity] {
                        restoredWindows.append(window)
                    }
                }
                runtime.flashWorkspaceFrames(area: area, framesAX: sectionPlan.targetFramesAX)
            case .noMovableWindows(let skipped):
                Log.workspace.info(
                    "Apply section display=\(sectionPlan.displayID.uuidString.prefix(8), privacy: .public) no movable windows skipped=\(skipped.count, privacy: .public)"
                )
                appendUnique(skipped, to: &skippedWindows)
                // Every window may still be launching; show where they will land.
                runtime.flashWorkspaceFrames(area: area, framesAX: sectionPlan.targetFramesAX)
            case .failed(let skipped, let rollbackFailed):
                Log.workspace.error(
                    "Apply section display=\(sectionPlan.displayID.uuidString.prefix(8), privacy: .public) failed skipped=\(skipped.count, privacy: .public) rollbackFailed=\(rollbackFailed.count, privacy: .public)"
                )
                appendUnique(skipped, to: &skippedWindows)
                appendUnique(rollbackFailed, to: &skippedWindows)
            }
        }
        for issue in issues {
            Log.workspace.info(
                "Apply issue app=\(issue.identity.bundleID ?? "?", privacy: .public) window=\(issue.identity.windowNumber, privacy: .public) behavior=\(issue.behavior.rawValue, privacy: .public)"
            )
        }

        // Frame changes do not affect WindowServer ordering. AXRaise also stays
        // inside the owning app, so unrelated apps can keep covering the result.
        // Select and activate each saved window back-to-front so an interleaved
        // A/B/A stack stays interleaved without activating windows on other Spaces.
        var foregroundWindows: [AXWindow] = []
        var seenForeground = Set<WindowIdentity>()
        for sectionPlan in outcome.sections {
            for placement in sectionPlan.placements {
                guard let window = handles[placement.identity],
                      seenForeground.insert(placement.identity).inserted
                else { continue }
                foregroundWindows.append(window)
            }
        }
        for window in restoredWindows where seenForeground.insert(window.identity).inserted {
            foregroundWindows.append(window)
        }
        await bringRestoredWorkspaceToFront(windows: foregroundWindows)

        var next = runtime.document
        next.activeProfileID = profile.id
        let savedActiveProfile = runtime.saveDocument(next)
        runtime.reloadMenu()
        runtime.refreshWorkspaceSettings()
        resetBaseline()
        prepareMissingPlacements(
            profile: profile,
            outcome: outcome,
            unreachableBundleIDs: collected.unreachableBundleIDs
        )
        updateCensus()

        let launchingCount = Set(pending.map(\.bundleID)).count
        let unresolvedMissingCount = max(0, outcome.missingBundleIDs.count - launchingCount)
        let feedback = WorkspaceApplyFeedback.make(
            moved: movedWindows,
            issues: issues,
            skipped: skippedWindows,
            missingCount: unresolvedMissingCount,
            launchingCount: launchingCount,
            disconnectedCount: outcome.skippedDisplayIDs.count,
            applicationName: applicationName(for:)
        )
        if savedActiveProfile, !feedback.detail.isEmpty {
            showFeedback(
                title: L10n.text(feedback.titleKey),
                detail: feedback.detail,
                tone: feedback.isError
                    ? .error
                    : feedback.titleKey == .workspaceApplyPartialTitle ? .warning : .success
            )
        }
    }

    private func collectVisibleSamples() -> [ProfileCapture.WindowSample] {
        let refs = runtime.query.windows(excludingPID: ProcessInfo.processInfo.processIdentifier)
        let visible = capturableIdentities(from: refs)
        return refs.compactMap { ref in
            guard visible.contains(ref.identity),
                  let bundleID = ref.bundleID,
                  !bundleID.isEmpty,
                  isEligibleForWorkspaceCapture(ref.identity)
            else { return nil }
            return ProfileCapture.WindowSample(identity: ref.identity, frameAX: ref.boundsAX)
        }
    }

    /// Save, recapture, preview, and summary share this occlusion filter.
    private func capturableIdentities(from refs: [WindowRef]) -> Set<WindowIdentity> {
        ProfileCapture.capturableWindowIdentities(
            frontToBack: refs.map {
                ProfileCapture.VisibilitySample(
                    identity: $0.identity,
                    frameAX: $0.boundsAX,
                    opacity: $0.alpha,
                    isOpaqueOccluder: $0.layer == 0 && $0.alpha >= 0.99
                )
            },
            includeFullyOccluded: runtime.settings.captureFullyOccludedWindows,
            displayFramesAX: runtime.workAreas.map {
                CoordinateConverter.axRect(
                    fromAppKit: $0.frameAppKit,
                    primaryFlipHeight: runtime.primaryFlipHeight
                )
            }
        )
    }

    /// Windows are grouped by the display that holds most of them and saved
    /// where they are, relative to that display's work area.
    private func captureSections(from samples: [ProfileCapture.WindowSample]) -> [ProfileSection] {
        var sections: [ProfileSection] = []
        for area in runtime.workAreas {
            let owned = samples.filter { sample in
                DisplayTargetResolver.workArea(
                    containingWindowFrameAX: sample.frameAX,
                    from: runtime.workAreas,
                    primaryFlipHeight: runtime.primaryFlipHeight
                )?.display.id == area.display.id
            }
            let rules = ProfileCapture.rules(windows: owned, workAreaAX: workAreaAX(for: area))
            if !rules.isEmpty {
                sections.append(ProfileSection(space: SpaceKey(displayID: area.display.id), rules: rules))
            }
        }
        return sections
    }

    private func workAreaAX(for area: WorkArea) -> CGRect {
        CoordinateConverter.axRect(
            fromAppKit: area.visibleFrameAppKit,
            primaryFlipHeight: runtime.primaryFlipHeight
        )
    }

    /// Restored frames that coincide with a zone of the display's current
    /// layout join that zone in the catalog, so unsnap and zone cycling keep
    /// working for them. Frames that match no zone simply have no membership.
    private static func zoneMembership(for frameAX: CGRect, in zones: [ResolvedZone]) -> [UUID] {
        ZoneOccupancy.preferredZone(for: frameAX, in: zones).map { [$0.zoneID] } ?? []
    }

    private static func describe(_ frame: NormalizedRect?) -> String {
        guard let frame else { return "unresolved" }
        return String(
            format: "%.2f,%.2f %.2fx%.2f",
            frame.x, frame.y, frame.width, frame.height
        )
    }

    /// On-screen windows in WindowServer z-order, resolved through one AX
    /// enumeration per application. Apps named in `restorableBundleIDs` also
    /// contribute their minimized windows and, when the app is hidden, the
    /// windows CGWindowList cannot see; those are appended after the visible
    /// ones so a visible window is always consumed first.
    private func collectCandidates(
        visibleOnly: Bool = false,
        restorableBundleIDs: Set<String> = []
    ) async -> CandidateSet {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var refs = runtime.query.windows(excludingPID: ownPID)
        let visibleIdentities = visibleOnly
            ? capturableIdentities(from: refs)
            : nil

        var pidOrder: [pid_t] = []
        var refsByPID: [pid_t: [WindowRef]] = [:]
        for ref in refs where ref.layer == 0 {
            if let visibleIdentities, !visibleIdentities.contains(ref.identity) { continue }
            guard let bundleID = ref.bundleID, !bundleID.isEmpty, !isExcluded(bundleID) else { continue }
            if refsByPID[ref.pid] == nil { pidOrder.append(ref.pid) }
            refsByPID[ref.pid, default: []].append(ref)
        }
        var hiddenByPID: [pid_t: Bool] = [:]
        var revealedRunning = false
        for app in NSWorkspace.shared.runningApplications {
            guard let bundleID = app.bundleIdentifier,
                  restorableBundleIDs.contains(bundleID),
                  !isExcluded(bundleID),
                  app.processIdentifier != ownPID,
                  !app.isTerminated
            else { continue }
            hiddenByPID[app.processIdentifier] = app.isHidden
            if refsByPID[app.processIdentifier] == nil {
                pidOrder.append(app.processIdentifier)
                refsByPID[app.processIdentifier] = []
            }
            // Hidden apps must be unhidden before AX can see their windows.
            // Windowless running apps are reopened later, then all windows are
            // activated — activating here would skip that restore step.
            let hasUsableWindow = (refsByPID[app.processIdentifier] ?? []).contains {
                isLargeEnough($0.boundsAX)
            }
            if !hasUsableWindow, app.isHidden, app.unhide() {
                revealedRunning = true
                Log.workspace.info("Apply unhide app=\(bundleID, privacy: .public)")
            }
        }
        if revealedRunning {
            try? await Task.sleep(nanoseconds: Self.unhideSettleNanoseconds)
            let refreshed = runtime.query.windows(excludingPID: ownPID)
            refs = refreshed
            pidOrder = []
            refsByPID = [:]
            for ref in refreshed where ref.layer == 0 {
                if let visibleIdentities, !visibleIdentities.contains(ref.identity) { continue }
                guard let bundleID = ref.bundleID, !bundleID.isEmpty, !isExcluded(bundleID) else { continue }
                if refsByPID[ref.pid] == nil { pidOrder.append(ref.pid) }
                refsByPID[ref.pid, default: []].append(ref)
            }
            for app in NSWorkspace.shared.runningApplications {
                guard let bundleID = app.bundleIdentifier,
                      restorableBundleIDs.contains(bundleID),
                      !isExcluded(bundleID),
                      app.processIdentifier != ownPID,
                      !app.isTerminated
                else { continue }
                if refsByPID[app.processIdentifier] == nil {
                    pidOrder.append(app.processIdentifier)
                    refsByPID[app.processIdentifier] = []
                }
            }
        }

        let refIndices = Dictionary(uniqueKeysWithValues: refs.enumerated().map { ($0.element.identity, $0.offset) })
        var result = CandidateSet()
        var seen = Set<WindowIdentity>()
        var offscreen: [WindowCandidate] = []
        for pid in pidOrder {
            let windows = await runtime.ax.applicationWindows(pid: pid)
            if !restorableBundleIDs.isEmpty {
                Log.workspace.info(
                    "Candidates pid=\(pid, privacy: .public) app=\(refsByPID[pid]?.first?.bundleID ?? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "?", privacy: .public) onScreen=\(refsByPID[pid]?.count ?? 0, privacy: .public) ax=\(windows.count, privacy: .public) minimized=\(windows.filter(\.isMinimized).count, privacy: .public) fullscreen=\(windows.filter(\.isFullscreen).count, privacy: .public) hidden=\(hiddenByPID[pid] ?? false, privacy: .public)"
                )
            }
            guard !windows.isEmpty else { continue }
            var unmatched = windows.filter { !$0.isFullscreen }
            for ref in refsByPID[pid] ?? [] {
                let index = unmatched.firstIndex { $0.window.identity.windowNumber == ref.windowNumber }
                    ?? unmatched.firstIndex { framesMatch($0.frameAX, ref.boundsAX) }
                guard let index else { continue }
                let window = unmatched.remove(at: index)
                // CGWindowList can report a stub menu/chrome strip for apps like
                // Simulator. Prefer the AX frame, which is the real window size.
                guard isLargeEnough(window.frameAX) else { continue }
                guard seen.insert(window.window.identity).inserted else { continue }
                result.candidates.append(
                    WindowCandidate(
                        sample: ProfileCapture.WindowSample(identity: window.window.identity, frameAX: window.frameAX),
                        handle: window.window,
                        windowServerIndex: refIndices[ref.identity]
                    )
                )
            }
            guard let bundleID = windows.first?.window.identity.bundleID ?? refsByPID[pid]?.first?.bundleID,
                  restorableBundleIDs.contains(bundleID)
            else { continue }
            let appHidden = hiddenByPID[pid] ?? false
            var hasUnreachableLeftover = windows.contains(where: \.isFullscreen)
            for window in unmatched where isLargeEnough(window.frameAX) {
                guard seen.insert(window.window.identity).inserted else { continue }
                if window.isFullscreen {
                    hasUnreachableLeftover = true
                    continue
                }
                if window.isMinimized || appHidden {
                    offscreen.append(
                        WindowCandidate(
                            sample: ProfileCapture.WindowSample(identity: window.window.identity, frameAX: window.frameAX),
                            handle: window.window,
                            isMinimized: window.isMinimized,
                            isHiddenApp: appHidden
                        )
                    )
                    continue
                }
                // CGWindowList can miss or stub a real window (Simulator chrome
                // strips, Electron shells). After activate, the AX window is the
                // source of truth and should be placed like any other app.
                result.candidates.append(
                    WindowCandidate(
                        sample: ProfileCapture.WindowSample(identity: window.window.identity, frameAX: window.frameAX),
                        handle: window.window
                    )
                )
            }
            if hasUnreachableLeftover {
                result.unreachableBundleIDs.insert(bundleID)
            }
        }
        result.candidates = ProfileCapture.orderedCandidates(result.candidates, windowServerIndex: \.windowServerIndex)
        result.candidates.append(contentsOf: offscreen)
        return result
    }

    /// Minimized windows and hidden apps are part of the saved arrangement, so
    /// restore brings them back before writing frames. Frames written to a
    /// window that is still miniaturizing are dropped by many apps.
    private func revealPlannedWindows(
        outcome: ProfilePlan.Outcome,
        candidates: [WindowIdentity: WindowCandidate]
    ) async {
        var revealed = 0
        var unhiddenPIDs = Set<pid_t>()
        for placement in outcome.sections.flatMap(\.placements) {
            guard let candidate = candidates[placement.identity] else { continue }
            if candidate.isHiddenApp, !unhiddenPIDs.contains(placement.identity.pid) {
                unhiddenPIDs.insert(placement.identity.pid)
                if NSRunningApplication(processIdentifier: placement.identity.pid)?.unhide() == true {
                    revealed += 1
                    Log.workspace.info(
                        "Apply unhide app=\(placement.identity.bundleID ?? "?", privacy: .public)"
                    )
                }
            }
            if candidate.isMinimized {
                let restored = await runtime.ax.unminimize(candidate.handle)
                if restored { revealed += 1 }
                Log.workspace.info(
                    "Apply unminimize app=\(placement.identity.bundleID ?? "?", privacy: .public) window=\(placement.identity.windowNumber, privacy: .public) ok=\(restored, privacy: .public)"
                )
            }
        }
        if revealed > 0 {
            try? await Task.sleep(nanoseconds: Self.unminimizeSettleNanoseconds)
        }
    }

    private func isExcluded(_ bundleID: String) -> Bool {
        runtime.settings.excludedBundleIDs.contains(bundleID)
    }

    private func isEligibleForWorkspaceCapture(_ identity: WindowIdentity) -> Bool {
        guard let bundleID = identity.bundleID, !isExcluded(bundleID) else { return false }
        let app = NSRunningApplication(processIdentifier: identity.pid)
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        let policy = app.flatMap { WorkspaceCaptureEligibility.ActivationPolicy($0.activationPolicy) }
        let presentation = policy == nil
            ? bundlePresentation(for: bundleID)
            : WorkspaceCaptureEligibility.BundlePresentation()
        return WorkspaceCaptureEligibility.shouldCapture(
            bundleID: bundleID,
            activationPolicy: policy,
            presentation: presentation
        )
    }

    private func bundlePresentation(for bundleID: String) -> WorkspaceCaptureEligibility.BundlePresentation {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
              let bundle = Bundle(url: url)
        else {
            return WorkspaceCaptureEligibility.BundlePresentation()
        }
        return WorkspaceCaptureEligibility.BundlePresentation(
            lsUIElement: WorkspaceCaptureEligibility.boolFlag(
                bundle.object(forInfoDictionaryKey: "LSUIElement")
            ),
            lsBackgroundOnly: WorkspaceCaptureEligibility.boolFlag(
                bundle.object(forInfoDictionaryKey: "LSBackgroundOnly")
            )
        )
    }


    private func isLargeEnough(_ frame: CGRect) -> Bool {
        frame.width >= 80 && frame.height >= 80
    }

    private func prepareMissingPlacements(
        profile: WorkspaceProfile,
        outcome: ProfilePlan.Outcome,
        unreachableBundleIDs: Set<String>
    ) {
        guard profile.launchMissingApps else { return }
        var consumed = Dictionary(
            grouping: outcome.sections.flatMap(\.placements),
            by: { $0.identity.bundleID ?? "" }
        ).mapValues(\.count)
        let expiresAt = Date().addingTimeInterval(Self.launchTimeout)
        var openActions: [String: ProfilePlan.AppOpenAction] = [:]
        let runningBundleIDs = Set(
            NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)
        )
        for section in profile.sections {
            guard runtime.workAreas.contains(where: { $0.display.id == section.space.displayID }) else { continue }
            for rule in section.rules {
                if (consumed[rule.bundleID] ?? 0) > 0 {
                    consumed[rule.bundleID, default: 0] -= 1
                    continue
                }
                if unreachableBundleIDs.contains(rule.bundleID) { continue }
                let action = ProfilePlan.openAction(
                    bundleID: rule.bundleID,
                    missingBundleIDs: outcome.missingBundleIDs,
                    runningBundleIDs: runningBundleIDs,
                    launchMissingApps: profile.launchMissingApps
                )
                guard action != .none else { continue }
                guard let frame = rule.frame else { continue }
                pending.append(
                    PendingPlacement(
                        bundleID: rule.bundleID,
                        frame: frame,
                        displayID: section.space.displayID,
                        expiresAt: expiresAt
                    )
                )
                if openActions[rule.bundleID] == nil {
                    openActions[rule.bundleID] = action
                }
            }
        }
        for (bundleID, action) in openActions {
            Log.workspace.info(
                "Apply open app=\(bundleID, privacy: .public) action=\(action == .reopen ? "reopen" : "launch", privacy: .public)"
            )
            open(bundleID: bundleID, action: action)
        }
    }

    private func open(bundleID: String, action: ProfilePlan.AppOpenAction) {
        guard action != .none else { return }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            pending.removeAll { $0.bundleID == bundleID }
            showFeedback(
                title: L10n.text(.workspaceAppMissingTitle),
                detail: String(format: L10n.text(.workspaceAppNotInstalledDetail), bundleID),
                tone: .error
            )
            return
        }
        switch WorkspaceRestore.openCommand(for: action) {
        case .none:
            return
        case .reopenRunning:
            reopenRunningApplication(bundleID: bundleID)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: Self.nanoseconds(WorkspaceRestore.reopenNudgeDelay))
                guard let self else { return }
                let stillPending = pending.contains { $0.bundleID == bundleID }
                let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                    .contains { !$0.isTerminated }
                if WorkspaceRestore.shouldNudgeReopen(
                    action: action,
                    stillPending: stillPending,
                    running: running
                ) {
                    Log.workspace.info("Apply reopen nudge app=\(bundleID, privacy: .public)")
                    openApplication(bundleID: bundleID, url: url, action: action, attempt: 1)
                }
            }
        case .launch:
            openApplication(bundleID: bundleID, url: url, action: action, attempt: 1)
        }
    }

    private func openApplication(
        bundleID: String,
        url: URL,
        action: ProfilePlan.AppOpenAction,
        attempt: Int
    ) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] running, error in
            Task { @MainActor in
                guard let self else { return }
                let runningIDs = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
                if let error {
                    Log.workspace.error(
                        "Apply open failed app=\(bundleID, privacy: .public) attempt=\(attempt, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                    )
                    if WorkspaceRestore.openFailureDisposition(
                        action: action,
                        bundleID: bundleID,
                        runningBundleIDs: runningIDs
                    ) == .keepWaiting {
                        await self.bringApplicationFrontmost(bundleID: bundleID, windowPIDs: [], allWindows: true)
                        return
                    }
                    if WorkspaceRestore.shouldRetryLaunch(
                        action: action,
                        attempt: attempt,
                        runningBundleIDs: runningIDs,
                        bundleID: bundleID
                    ) {
                        try? await Task.sleep(nanoseconds: Self.nanoseconds(WorkspaceRestore.launchRetryDelay))
                        self.openApplication(bundleID: bundleID, url: url, action: action, attempt: attempt + 1)
                        return
                    }
                    self.pending.removeAll { $0.bundleID == bundleID }
                    self.showFeedback(
                        title: L10n.text(.workspaceAppMissingTitle),
                        detail: error.localizedDescription,
                        tone: .error
                    )
                    return
                }
                let app = running ?? NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
                _ = app?.unhide()
                await self.bringApplicationFrontmost(
                    bundleID: bundleID,
                    windowPIDs: running.map { [$0.processIdentifier] } ?? [],
                    allWindows: true
                )
                if bundleID == SimulatorDevicePlan.bundleID {
                    await self.bootSimulatorDeviceIfNeeded(simulatorAppURL: url)
                }
            }
        }
    }

    private func activateRunningApplication(
        bundleID: String,
        allWindows: Bool = true,
        windowPIDs: [pid_t] = []
    ) {
        Task { @MainActor in
            await bringApplicationFrontmost(
                bundleID: bundleID,
                windowPIDs: windowPIDs,
                allWindows: allWindows
            )
        }
    }

    /// AXRaise alone only changes app-local order. AXFrontmost lifts the app's
    /// whole layer, which also destroys an interleaved A/B/A stack. Prepare each
    /// target as main/key, then use AppKit's single-window activation path.
    private func bringRestoredWorkspaceToFront(windows: [AXWindow]) async {
        let identities = windows.map(\.identity)
        let bundleIDs = WorkspaceRestore.restoreActivationBundleIDs(identities.compactMap(\.bundleID))
        guard !bundleIDs.isEmpty else { return }
        Log.workspace.info(
            "Apply foreground apps=\(bundleIDs.joined(separator: ","), privacy: .public) current=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil", privacy: .public)"
        )
        let raiseOrder = WorkspaceRestore.stackingOrder(windows)
        var lastPID: pid_t?
        for window in raiseOrder {
            let pid = window.identity.pid
            guard let bundleID = window.identity.bundleID,
                  let app = NSRunningApplication(processIdentifier: pid),
                  !app.isTerminated,
                  app.bundleIdentifier == bundleID else { continue }
            lastPID = pid
            _ = app.unhide()
            await runtime.ax.prepareForActivation(window)
            await WorkspaceRestore.activateRestoredWindow(attempt: { attempt in
                let accepted = app.activate(options: [])
                try? await Task.sleep(nanoseconds: Self.nanoseconds(WorkspaceRestore.activationSettleDelay))
                let outcome = WorkspaceRestore.activationOutcome(
                    requestAccepted: accepted,
                    requestedPID: pid,
                    actualFrontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier
                )
                Log.workspace.info(
                    "Apply activate window=\(window.identity.windowNumber, privacy: .public) pid=\(Int(pid), privacy: .public) attempt=\(attempt, privacy: .public) outcome=\(String(describing: outcome), privacy: .public)"
                )
                return outcome
            }, fallback: {
                await self.bringApplicationFrontmost(
                    bundleID: bundleID,
                    pid: pid,
                    allWindows: WorkspaceRestore.activateAllWindowsWhenForegroundingRestoredApps
                )
                await self.runtime.ax.prepareForActivation(window)
            })
            _ = await runtime.raise(window, sessionID: UUID(), generation: 1)
        }
        let frontmost = NSWorkspace.shared.frontmostApplication
        if let lastPID, frontmost?.processIdentifier == lastPID {
            Log.workspace.info(
                "Apply foreground finished frontmost=\(frontmost?.bundleIdentifier ?? "nil", privacy: .public) pid=\(Int(lastPID), privacy: .public)"
            )
        } else {
            Log.workspace.error(
                "Apply foreground finished requestedPID=\(Int(lastPID ?? 0), privacy: .public) frontmostPID=\(Int(frontmost?.processIdentifier ?? 0), privacy: .public)"
            )
        }
    }

    private func runningRestoreProcesses() -> [WorkspaceRestore.RunningProcess] {
        NSWorkspace.shared.runningApplications.map { app in
            WorkspaceRestore.RunningProcess(
                pid: app.processIdentifier,
                bundleID: app.bundleIdentifier,
                isRegular: app.activationPolicy == .regular,
                isFinished: app.isTerminated,
                isHidden: app.isHidden
            )
        }
    }

    private func bringApplicationFrontmost(
        bundleID: String,
        windowPIDs: [pid_t],
        allWindows: Bool
    ) async {
        let pid = WorkspaceRestore.preferredProcessIdentifier(
            bundleID: bundleID,
            restoredWindowPIDs: windowPIDs,
            running: runningRestoreProcesses()
        )
        guard let pid else {
            Log.workspace.error(
                "Apply activate missing process app=\(bundleID, privacy: .public)"
            )
            return
        }
        await bringApplicationFrontmost(bundleID: bundleID, pid: pid, allWindows: allWindows)
    }

    private func bringApplicationFrontmost(bundleID: String, pid: pid_t, allWindows: Bool) async {
        guard let app = NSRunningApplication(processIdentifier: pid),
              !app.isTerminated,
              app.bundleIdentifier == bundleID else {
            Log.workspace.error(
                "Apply activate missing process app=\(bundleID, privacy: .public) pid=\(Int(pid), privacy: .public)"
            )
            return
        }
        _ = app.unhide()
        if allWindows {
            Log.workspace.info(
                "Apply activate AXFrontmost is not activateAllWindows app=\(bundleID, privacy: .public)"
            )
        }
        var axError = await runtime.ax.setFrontmost(pid: pid)
        try? await Task.sleep(nanoseconds: Self.nanoseconds(WorkspaceRestore.activationSettleDelay))
        var outcome = WorkspaceRestore.activationOutcome(
            requestAccepted: axError == .success,
            requestedPID: pid,
            actualFrontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier
        )
        Log.workspace.info(
            "Apply activate method=axFrontmost app=\(bundleID, privacy: .public) pid=\(Int(pid), privacy: .public) axError=\(axError.rawValue, privacy: .public) frontmost=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil", privacy: .public) attempt=1"
        )
        if WorkspaceRestore.shouldRetryActivation(outcome) {
            axError = await runtime.ax.setFrontmost(pid: pid)
            try? await Task.sleep(nanoseconds: Self.nanoseconds(WorkspaceRestore.activationSettleDelay))
            let actual = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"
            outcome = WorkspaceRestore.activationOutcome(
                requestAccepted: axError == .success,
                requestedPID: pid,
                actualFrontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier
            )
            Log.workspace.info(
                "Apply activate method=axFrontmost app=\(bundleID, privacy: .public) pid=\(Int(pid), privacy: .public) axError=\(axError.rawValue, privacy: .public) frontmost=\(actual, privacy: .public) attempt=2"
            )
        }
        if allWindows || WorkspaceRestore.shouldRetryActivation(outcome) {
            let options: NSApplication.ActivationOptions = allWindows
                ? [.activateAllWindows, .activateIgnoringOtherApps]
                : [.activateIgnoringOtherApps]
            let activated = app.activate(options: options)
            try? await Task.sleep(nanoseconds: Self.nanoseconds(WorkspaceRestore.activationSettleDelay))
            outcome = WorkspaceRestore.activationOutcome(
                requestAccepted: activated,
                requestedPID: pid,
                actualFrontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier
            )
            Log.workspace.info(
                "Apply activate method=appKit app=\(bundleID, privacy: .public) pid=\(Int(pid), privacy: .public) accepted=\(activated, privacy: .public) frontmostPID=\(Int(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0), privacy: .public)"
            )
        }
        if outcome != .acceptedAndFrontmost {
            Log.workspace.error(
                "Apply activate still not frontmost app=\(bundleID, privacy: .public) requestedPID=\(Int(pid), privacy: .public) frontmostPID=\(Int(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0), privacy: .public)"
            )
        }
    }

    /// Simulator.app stays alive with only menu-bar strips after its last
    /// device shuts down. Reopen and relaunch just activate it, so restore
    /// would wait the whole launch timeout for a window that never comes.
    /// Boot the device Simulator itself would have opened. A cold launch
    /// starts that boot on its own; the delay lets it show up as Booting so
    /// the check below leaves it alone.
    private func bootSimulatorDeviceIfNeeded(simulatorAppURL: URL) async {
        try? await Task.sleep(nanoseconds: Self.simulatorBootProbeNanoseconds)
        guard pending.contains(where: { $0.bundleID == SimulatorDevicePlan.bundleID }) else { return }
        let booter = SimulatorDeviceBooter(
            developerDirectory: SimulatorDeviceBooter.developerDirectory(simulatorAppURL: simulatorAppURL)
        )
        let outcome = await Task.detached(priority: .userInitiated) { booter.ensureDeviceBooted() }.value
        switch outcome {
        case .alreadyActive:
            Log.workspace.info("Apply simulator device already active")
        case .booted(let udid, let name):
            Log.workspace.info(
                "Apply simulator boot device=\(name, privacy: .public) udid=\(udid, privacy: .public)"
            )
        case .noDevice:
            Log.workspace.error("Apply simulator boot skipped: no available device")
        case .failed(let reason):
            Log.workspace.error("Apply simulator boot failed: \(reason, privacy: .public)")
        }
    }

    /// Dock-click / Keyboard Maestro "Reopen initial windows": tell an already
    /// running app to restore its saved windows before activating them.
    private func reopenRunningApplication(bundleID: String) {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
            return
        }
        _ = app.unhide()
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEReopenApplication),
            targetDescriptor: NSAppleEventDescriptor(processIdentifier: app.processIdentifier),
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        do {
            try event.sendEvent(options: [.noReply], timeout: 1)
            Log.workspace.info("Apply reopen app=\(bundleID, privacy: .public)")
        } catch {
            Log.workspace.error(
                "Apply reopen failed app=\(bundleID, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
            )
        }
        activateRunningApplication(bundleID: bundleID)
    }

    private func updateCensus() {
        let needed = !paused && !pending.isEmpty
        if needed, censusTask == nil {
            Log.workspace.info("Census started pending=\(self.pending.count, privacy: .public)")
            censusTask = Task { @MainActor [weak self] in
                while let self, !Task.isCancelled {
                    await self.poll()
                    try? await Task.sleep(nanoseconds: Self.censusIntervalNanoseconds)
                }
            }
        } else if !needed {
            censusTask?.cancel()
            censusTask = nil
            observed.removeAll()
        }
    }

    private func poll() async {
        guard !paused else { return }
        let now = Date()
        let expiredBundles = Set(pending.filter { $0.expiresAt <= now }.map(\.bundleID))
        pending.removeAll { $0.expiresAt <= now }
        if !expiredBundles.isEmpty {
            Log.workspace.error(
                "Census timeout apps=\(expiredBundles.sorted().joined(separator: ","), privacy: .public)"
            )
            showFeedback(
                title: L10n.text(.workspaceAppMissingTitle),
                detail: String(
                    format: L10n.text(.workspaceLaunchTimeoutDetail),
                    expiredBundles.sorted().joined(separator: ", ")
                ),
                tone: .error
            )
        }
        guard runtime.allows(.censusWindows) else { return }

        let refs = runtime.query.windows(excludingPID: ProcessInfo.processInfo.processIdentifier)
        let current = Dictionary(uniqueKeysWithValues: refs.map { ($0.identity, $0) })
        await claimExistingWindowsForPending()
        // Splash screens, tooltips and helper panels appear before an app's
        // real window. Only a window that resolves to a standard AX window may
        // reserve a pending target; one that does not resolve yet is checked
        // again next poll without holding a reservation, so it can never block
        // the real window when it arrives.
        for ref in refs where !baseline.contains(ref.identity) {
            guard ref.layer == 0 else {
                baseline.insert(ref.identity)
                continue
            }
            // Splash/tool windows often start below 80x80 and later grow into
            // the real document window under the same identity. Keep them out
            // of baseline until they are large enough to reserve a zone.
            guard isLargeEnough(ref.boundsAX) else { continue }
            guard let target = reserveTarget(for: ref) else {
                baseline.insert(ref.identity)
                continue
            }
            guard await runtime.ax.resolveAsync(ref: ref) != nil else { continue }
            baseline.insert(ref.identity)
            Log.workspace.info(
                "Census observed app=\(ref.bundleID ?? "?", privacy: .public) window=\(ref.windowNumber, privacy: .public) frame=\(Self.describe(target.placement.frame), privacy: .public)"
            )
            observed[ref.identity] = ObservedWindow(
                pendingID: target.pendingID,
                target: target.placement,
                lastFrame: ref.boundsAX,
                stableSamples: 1
            )
        }

        for identity in Array(observed.keys) {
            guard let ref = current[identity], var item = observed[identity] else {
                observed[identity] = nil
                continue
            }
            if framesMatch(item.lastFrame, ref.boundsAX) {
                item.stableSamples += 1
            } else {
                item.lastFrame = ref.boundsAX
                item.stableSamples = 1
            }
            observed[identity] = item
            guard item.stableSamples >= 2 else { continue }
            guard let target = targetFrame(for: item.target) else {
                // The target display went away; free the reservation so the
                // pending entry can expire or be claimed on another screen.
                observed[identity] = nil
                continue
            }
            guard let window = await runtime.ax.resolveAsync(ref: ref),
                  let original = await runtime.ax.frame(of: window)
            else {
                observed[identity] = nil
                continue
            }
            guard let applied = await acceptedDelayedFrame(target.frameAX, of: window) else {
                item.rejectedAttempts += 1
                item.stableSamples = 0
                Log.workspace.info(
                    "Census placement rejected app=\(identity.bundleID ?? "?", privacy: .public) window=\(identity.windowNumber, privacy: .public) attempt=\(item.rejectedAttempts, privacy: .public)"
                )
                switch WorkspaceRestore.rejectedWindowDisposition(rejectedAttempts: item.rejectedAttempts) {
                case .ignoreThisWindowKeepPending:
                    ignoredWindows[identity] = item.lastFrame
                    observed[identity] = nil
                    Log.workspace.info(
                        "Census ignored splash app=\(identity.bundleID ?? "?", privacy: .public) window=\(identity.windowNumber, privacy: .public)"
                    )
                case .retryAfterRestabilizing:
                    observed[identity] = item
                }
                continue
            }
            Log.workspace.info(
                "Census placed app=\(identity.bundleID ?? "?", privacy: .public) window=\(identity.windowNumber, privacy: .public) frame=\(Self.describe(item.target.frame), privacy: .public)"
            )
            runtime.catalog.record(
                UnsnapRecord(
                    identity: identity,
                    originalFrameAX: original,
                    snappedFrameAX: applied,
                    zoneIDs: Self.zoneMembership(for: applied, in: target.zones)
                ),
                displayID: item.target.displayID
            )
            if let pendingID = item.pendingID { pending.removeAll { $0.id == pendingID } }
            observed[identity] = nil
            await bringRestoredWorkspaceToFront(windows: [window])
        }
        updateCensus()
    }

    /// Already-running apps often have a usable AX window that CGWindowList
    /// first reports as chrome, a stub, or an existing identity. After activate,
    /// claim that window instead of waiting for a brand-new one.
    private func claimExistingWindowsForPending() async {
        guard !pending.isEmpty else { return }
        var claimed = Set<String>()
        for app in NSWorkspace.shared.runningApplications {
            guard let bundleID = app.bundleIdentifier,
                  pending.contains(where: { $0.bundleID == bundleID }),
                  claimed.insert(bundleID).inserted
            else { continue }
            let windows = await runtime.ax.applicationWindows(pid: app.processIdentifier)
            for window in windows where isLargeEnough(window.frameAX) && !window.isFullscreen {
                let identity = window.window.identity
                guard observed[identity] == nil else { continue }
                let ref = WindowRef(
                    pid: identity.pid,
                    windowNumber: identity.windowNumber,
                    boundsAX: window.frameAX,
                    bundleID: bundleID,
                    layer: 0,
                    alpha: 1
                )
                guard let target = reserveTarget(for: ref) else { continue }
                baseline.insert(identity)
                Log.workspace.info(
                    "Census claimed existing app=\(bundleID, privacy: .public) window=\(identity.windowNumber, privacy: .public) frame=\(Self.describe(target.placement.frame), privacy: .public)"
                )
                observed[identity] = ObservedWindow(
                    pendingID: target.pendingID,
                    target: target.placement,
                    lastFrame: window.frameAX,
                    stableSamples: 2
                )
            }
        }
    }

    private func reserveTarget(for ref: WindowRef) -> (pendingID: UUID?, placement: PendingPlacement)? {
        guard let bundleID = ref.bundleID,
              !runtime.settings.excludedBundleIDs.contains(bundleID)
        else { return nil }
        let identity = ref.identity
        if let previous = ignoredWindows[identity] {
            if WorkspaceRestore.shouldReviveIgnoredWindow(previousFrame: previous, currentFrame: ref.boundsAX) {
                ignoredWindows[identity] = nil
            } else {
                return nil
            }
        }
        let reserved = Set(observed.values.compactMap(\.pendingID))
        if let placement = pending.first(where: { $0.bundleID == bundleID && !reserved.contains($0.id) }) {
            return (placement.id, placement)
        }
        return nil
    }

    /// The saved frame on the display's live work area, plus that display's
    /// current zones for catalog membership. Nil once the display is gone.
    private func targetFrame(for placement: PendingPlacement) -> (frameAX: CGRect, zones: [ResolvedZone])? {
        guard let area = runtime.workAreas.first(where: { $0.display.id == placement.displayID }) else {
            return nil
        }
        let zones = runtime.document.layout(for: placement.displayID)
            .map { runtime.resolvedZones(layout: $0, area: area) } ?? []
        return (placement.frame.rawFrame(in: workAreaAX(for: area)), zones)
    }

    private func resetBaseline() {
        baseline = Set(
            runtime.query.windows(excludingPID: ProcessInfo.processInfo.processIdentifier).map(\.identity)
        )
        observed.removeAll()
    }

    private func applicationName(for identity: WindowIdentity) -> String {
        NSRunningApplication(processIdentifier: identity.pid)?.localizedName
            ?? identity.bundleID
            ?? L10n.text(.organizeNoWindowsTitle)
    }

    private func applicationName(forBundleID bundleID: String) -> String {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.localizedName
            ?? bundleID
    }

    private func acceptedDelayedFrame(_ target: CGRect, of window: AXWindow) async -> CGRect? {
        let application = await runtime.applyWorkspaceFrame(target, to: window, sessionID: UUID(), generation: 1)
        switch application.behavior {
        case .compliant, .sizeConstrained:
            return application.actualFrameAX
        case .positionConstrained, .immutable, .unstable:
            return nil
        }
    }

    private func showFeedback(
        title: String,
        detail: String,
        tone: OrganizeFeedback.Tone,
        restoreTitle: String? = nil,
        onRestore: (() -> Void)? = nil
    ) {
        let area = runtime.area(containingAppKit: NSEvent.mouseLocation)
            ?? runtime.workAreas.first
        guard let area, let screen = runtime.screen(for: area.display.id) else { return }
        runtime.organizeFeedback.show(
            OrganizeFeedback(
                tone: tone,
                title: title,
                detail: detail,
                restoreTitle: restoreTitle,
                onRestore: onRestore
            ),
            on: screen
        )
    }

    private func appendUnique(_ identities: [WindowIdentity], to values: inout [WindowIdentity]) {
        for identity in identities where !values.contains(identity) { values.append(identity) }
    }

    private static func nanoseconds(_ interval: TimeInterval) -> UInt64 {
        UInt64(interval * 1_000_000_000)
    }

    private func framesMatch(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) <= 2
            && abs(lhs.minY - rhs.minY) <= 2
            && abs(lhs.width - rhs.width) <= 2
            && abs(lhs.height - rhs.height) <= 2
    }
}


extension WorkspaceCaptureEligibility.ActivationPolicy {
    init?(_ policy: NSApplication.ActivationPolicy) {
        switch policy {
        case .regular: self = .regular
        case .accessory: self = .accessory
        case .prohibited: self = .prohibited
        @unknown default: return nil
        }
    }
}
