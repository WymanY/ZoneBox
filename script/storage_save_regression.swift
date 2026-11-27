import AppKit
import ZoneBoxCore
@testable import ZoneBox

@main private struct StorageSaveRegression {
    @MainActor static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let directory = AppIdentity.defaultSupportDirectory
        let expected = URL(fileURLWithPath: CommandLine.arguments[1])
            .appendingPathComponent("Library/Application Support")
            .appendingPathComponent(AppIdentity.bundleID)
        precondition(directory.standardizedFileURL.resolvingSymlinksInPath().path ==
                     expected.standardizedFileURL.resolvingSymlinksInPath().path, "Expected isolated Application Support")
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let settingsStore = SettingsStore()
        var settings = AppSettings.default
        settings.analyticsEnabled = false
        settings.uiLanguage = .english
        settings.updateCheckFrequency = .manual
        try settingsStore.save(settings)
        let runtime = AppRuntime()
        runtime.start(suppressTour: true)
        let area = runtime.workAreas.first!
        let store = LayoutStore()
        let initial = runtime.document
        let disk = try Data(contentsOf: store.fileURL)
        let profile = WorkspaceProfile(name: "QA workspace", sections: [
            ProfileSection(space: SpaceKey(displayID: area.display.id), rules: [
                AppPlacementRule(bundleID: "com.example.Editor", frame: NormalizedRect(x: 0, y: 0, width: 0.5, height: 1))
            ])
        ])
        runtime.openEditor(for: initial.layouts[0])
        let panel = app.windows.first { $0.isVisible && buttons($0).contains { $0.action == NSSelectorFromString("saveCopyShortcut") } }!
        buttons(panel).first { $0.action == NSSelectorFromString("saveCopyShortcut") }!.performClick(nil)
        waitUntil { panel.attachedSheet != nil }
        let sheet = panel.attachedSheet!
        let field = views(sheet.contentView!).compactMap { $0 as? NSTextField }.first { $0.isEditable }!
        field.stringValue = "QA retained draft"
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        panel.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        waitUntil { panel.attachedSheet != nil && panel.attachedSheet !== sheet }
        precondition(runtime.isEditorOpen && panel.isVisible)
        let retrySheet = panel.attachedSheet!
        precondition(views(retrySheet.contentView!).contains { ($0 as? NSTextField)?.stringValue == "QA retained draft" })
        precondition(showsSaveError(app))
        runtime.organizeFeedback.dismiss()
        waitUntil { !showsSaveError(app) }
        runtime.workspace.updateProfile(profile)
        precondition(runtime.document == initial)
        let unchanged = try Data(contentsOf: store.fileURL)
        precondition(unchanged == disk)
        precondition(showsSaveError(app))
        print("PASS write failure: error visible, editor and entered name retained, memory and disk unchanged")
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        panel.endSheet(retrySheet, returnCode: .alertFirstButtonReturn)
        waitUntil { !runtime.isEditorOpen }
        runtime.workspace.updateProfile(profile)
        let saved = try store.load()
        precondition(saved.layouts.contains { $0.name == "QA retained draft" })
        precondition(saved.profiles.contains { $0.id == profile.id })
        print("PASS retry: editor closed after commit; layout copy and workspace reloaded from disk")
    }

    @MainActor static func showsSaveError(_ app: NSApplication) -> Bool {
        let labels = app.windows.filter(\.isVisible).compactMap(\.contentView).flatMap(views)
        return labels.contains { ($0 as? NSTextField)?.stringValue == L10n.text(.storeSaveFailedTitle) }
    }

    @MainActor static func waitUntil(_ condition: () -> Bool) {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !condition() && ProcessInfo.processInfo.systemUptime < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        precondition(condition(), "Timed out waiting for the editor")
    }

    @MainActor static func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
    @MainActor static func buttons(_ window: NSWindow) -> [NSButton] {
        window.contentView.map { views($0).compactMap { $0 as? NSButton } } ?? []
    }
}
