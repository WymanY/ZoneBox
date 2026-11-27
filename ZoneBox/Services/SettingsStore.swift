import Foundation

public struct SettingsStore: Sendable {
    public let fileURL: URL

    public init(directory: URL? = nil) {
        let root = directory ?? AppIdentity.defaultSupportDirectory
        self.fileURL = root.appendingPathComponent("settings.json")
    }

    public func load() throws -> AppSettings {
        try loadWithStatus().settings
    }

    public func loadWithStatus() throws -> (settings: AppSettings, recoveredFromCorruption: Bool) {
        let fm = FileManager.default
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            try save(.default)
            return (.default, false)
        }
        do {
            return (try JSONCoding.decoder().decode(AppSettings.self, from: data), false)
        } catch {
            // Decode consent independently of damaged display, shortcut or layout preferences.
            struct Consent: Decodable { let analyticsEnabled: Bool }
            var recovered = AppSettings.recoveryDefaults
            if let consent = try? JSONCoding.decoder().decode(Consent.self, from: data) {
                recovered.analyticsEnabled = consent.analyticsEnabled
            }
            Log.store.error("Settings decode failed; preserving the original and recovering preferences")
            // Keep the primary in place until its replacement is durable. A failed save
            // must not make the next launch look like a new installation.
            let original = fileURL.appendingPathExtension("corrupt-" + UUID().uuidString)
            try fm.copyItem(at: fileURL, to: original)
            try save(recovered)
            return (recovered, true)
        }
    }

    public func save(_ settings: AppSettings) throws {
        let data = try JSONCoding.encoder().encode(settings)
        try JSONCoding.atomicWrite(data, to: fileURL)
    }
}
