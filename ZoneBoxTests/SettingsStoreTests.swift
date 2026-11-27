import XCTest
@testable import ZoneBoxCore

final class SettingsStoreTests: XCTestCase {
    func testDefaultDirectoryFollowsAppIdentity() {
        let store = SettingsStore()
        XCTAssertEqual(store.fileURL.deletingLastPathComponent().lastPathComponent, AppIdentity.bundleID)
        XCTAssertEqual(store.fileURL.lastPathComponent, "settings.json")
    }

    func testCorruptSettingsFileIsPreservedAndAnalyticsStaysOffAcrossLaunches() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = SettingsStore(directory: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: store.fileURL)

        XCTAssertEqual(try store.load(), .recoveryDefaults)

        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(names.contains("settings.json"), "defaults should be rewritten: \(names)")
        XCTAssertTrue(names.contains { $0.hasPrefix("settings.json.corrupt-") }, "original should be kept: \(names)")
        XCTAssertEqual(try store.load(), .recoveryDefaults)
    }

    func testRecoveryReadsConsentIndependentlyOfCorruptAppearance() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SettingsStore(directory: dir)
        XCTAssertTrue(try store.load().analyticsEnabled) // New installation
        for (consent, expected) in [("false", false), ("true", true), ("null", false), ("1", false)] {
            let damaged = Data("{\"activeFillOpacity\":{},\"analyticsEnabled\":\(consent)}".utf8)
            try damaged.write(to: store.fileURL)
            let result = try store.loadWithStatus()
            XCTAssertTrue(result.recoveredFromCorruption)
            XCTAssertEqual(result.settings.analyticsEnabled, expected)
            XCTAssertEqual(try store.load().analyticsEnabled, expected)
        }
    }

    func testFailedRecoveryWriteKeepsOriginalPreferenceForRetry() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SettingsStore(directory: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let damaged = Data(#"{"activeFillOpacity":{},"analyticsEnabled":false}"#.utf8)
        try damaged.write(to: store.fileURL)
        let blocker = store.fileURL.appendingPathExtension("tmp")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
        XCTAssertThrowsError(try store.loadWithStatus())
        XCTAssertEqual(try Data(contentsOf: store.fileURL), damaged)
        try FileManager.default.removeItem(at: blocker)
        XCTAssertFalse(try store.load().analyticsEnabled)
    }

    func testDecodingPersistedExclusionsAddsMissingAppIdentities() throws {
        let json = """
        {"schemaVersion":1,"excludedBundleIDs":["com.apple.dock","com.fancyzone.app","com.example.keep"]}
        """.data(using: .utf8)!
        let settings = try JSONDecoder().decode(AppSettings.self, from: json)
        XCTAssertTrue(settings.excludedBundleIDs.contains("com.apple.dock"))
        XCTAssertTrue(settings.excludedBundleIDs.contains("com.example.keep"))
        XCTAssertTrue(settings.excludedBundleIDs.contains(AppIdentity.releaseBundleID))
        XCTAssertTrue(settings.excludedBundleIDs.contains(AppIdentity.debugBundleID))
        XCTAssertEqual(settings.excludedBundleIDs.filter { $0 == AppIdentity.releaseBundleID }.count, 1)
        XCTAssertTrue(settings.hoverPinEnabled)
    }

    func testHoverPinSettingRoundTripsAndLegacyDefaultsOn() throws {
        var settings = AppSettings.default
        settings.hoverPinEnabled = false
        let data = try JSONEncoder().encode(settings)
        XCTAssertFalse(try JSONDecoder().decode(AppSettings.self, from: data).hoverPinEnabled)

        let legacy = try JSONDecoder().decode(
            AppSettings.self,
            from: Data("{\"schemaVersion\":1}".utf8)
        )
        XCTAssertTrue(legacy.hoverPinEnabled)
    }

    func testLayoutStripSettingDefaultsOnForLegacyJSON() throws {
        XCTAssertTrue(AppSettings.default.showLayoutStrip)
        var settings = AppSettings.default
        settings.showLayoutStrip = false
        let data = try JSONEncoder().encode(settings)
        XCTAssertFalse(try JSONDecoder().decode(AppSettings.self, from: data).showLayoutStrip)

        let legacy = try JSONDecoder().decode(
            AppSettings.self,
            from: Data("{\"schemaVersion\":1}".utf8)
        )
        XCTAssertTrue(legacy.showLayoutStrip)
    }

    func testPreviewLayoutOnSelectDefaultsOnForLegacyJSON() throws {
        XCTAssertTrue(AppSettings.default.previewLayoutOnSelect)
        var settings = AppSettings.default
        settings.previewLayoutOnSelect = false
        let data = try JSONEncoder().encode(settings)
        XCTAssertFalse(try JSONDecoder().decode(AppSettings.self, from: data).previewLayoutOnSelect)

        let legacy = try JSONDecoder().decode(
            AppSettings.self,
            from: Data("{\"schemaVersion\":1}".utf8)
        )
        XCTAssertTrue(legacy.previewLayoutOnSelect)
    }

    func testCaptureFullyOccludedWindowsDefaultsOffAndRoundTrips() throws {
        XCTAssertFalse(AppSettings.default.captureFullyOccludedWindows)
        var settings = AppSettings.default
        settings.captureFullyOccludedWindows = true
        let data = try JSONEncoder().encode(settings)
        XCTAssertTrue(try JSONDecoder().decode(AppSettings.self, from: data).captureFullyOccludedWindows)

        let legacy = try JSONDecoder().decode(
            AppSettings.self,
            from: Data("{\"schemaVersion\":1}".utf8)
        )
        XCTAssertFalse(legacy.captureFullyOccludedWindows)
    }

    func testOnboardingCompletedVersionDefaultsToZeroAndRoundTrips() throws {
        XCTAssertEqual(AppSettings.default.onboardingCompletedVersion, 0)
        let legacy = try JSONDecoder().decode(
            AppSettings.self,
            from: Data("{\"schemaVersion\":1}".utf8)
        )
        XCTAssertEqual(legacy.onboardingCompletedVersion, 0)

        var settings = AppSettings.default
        settings.onboardingCompletedVersion = 1
        let data = try JSONEncoder().encode(settings)
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: data).onboardingCompletedVersion, 1)
    }

    func testWorkspaceHotkeyRoundTripsAndLegacyDefaultsToControlOptionP() throws {
        var settings = AppSettings.default
        settings.applyWorkspaceHotkey = KeyChord(
            keyCode: HardwareKeyCode.p,
            carbonModifiers: CarbonModifier.command | CarbonModifier.shift
        )
        let data = try JSONEncoder().encode(settings)
        XCTAssertEqual(
            try JSONDecoder().decode(AppSettings.self, from: data).applyWorkspaceHotkey,
            settings.applyWorkspaceHotkey
        )

        let legacy = try JSONDecoder().decode(
            AppSettings.self,
            from: Data("{\"schemaVersion\":1}".utf8)
        )
        XCTAssertEqual(
            legacy.applyWorkspaceHotkey,
            KeyChord(keyCode: HardwareKeyCode.p, carbonModifiers: CarbonModifier.controlOption)
        )
        XCTAssertEqual(
            legacy.captureWorkspaceHotkey,
            KeyChord(
                keyCode: HardwareKeyCode.p,
                carbonModifiers: CarbonModifier.controlOption | CarbonModifier.shift
            )
        )
    }
}
