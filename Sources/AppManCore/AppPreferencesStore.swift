import Foundation

public struct AppPreferences: Equatable, Sendable, Codable {
    public static let defaultAutoScanIntervalDays = 7

    /// 距上次完整扫描+检查超过该天数后，启动时自动执行；0 表示不自动执行。
    public var autoScanIntervalDays: Int {
        didSet { autoScanIntervalDays = max(0, autoScanIntervalDays) }
    }
    public var lastFullScanAt: Date?
    public var tinyFishAPIKey: String

    public init(
        autoScanIntervalDays: Int = AppPreferences.defaultAutoScanIntervalDays,
        lastFullScanAt: Date? = nil,
        tinyFishAPIKey: String = ""
    ) {
        self.autoScanIntervalDays = max(0, autoScanIntervalDays)
        self.lastFullScanAt = lastFullScanAt
        self.tinyFishAPIKey = tinyFishAPIKey
    }

    private enum CodingKeys: String, CodingKey {
        case autoScanIntervalDays
        case lastFullScanAt
        case tinyFishAPIKey
        case automaticallyChecksUpdatesOnLaunch
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let storedDays = try container.decodeIfPresent(Int.self, forKey: .autoScanIntervalDays)
        // 旧版只有「启动时自动检查」开关：开启等价于每天检查一次。
        let legacyFlag = try container.decodeIfPresent(Bool.self, forKey: .automaticallyChecksUpdatesOnLaunch)
        let days = storedDays ?? (legacyFlag == true ? 1 : Self.defaultAutoScanIntervalDays)
        self.init(
            autoScanIntervalDays: days,
            lastFullScanAt: try container.decodeIfPresent(Date.self, forKey: .lastFullScanAt),
            tinyFishAPIKey: try container.decodeIfPresent(String.self, forKey: .tinyFishAPIKey) ?? ""
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(autoScanIntervalDays, forKey: .autoScanIntervalDays)
        try container.encodeIfPresent(lastFullScanAt, forKey: .lastFullScanAt)
        try container.encode(tinyFishAPIKey, forKey: .tinyFishAPIKey)
    }

    public func isAutoScanDue(now: Date = Date()) -> Bool {
        guard autoScanIntervalDays > 0 else {
            return false
        }
        guard let lastFullScanAt, lastFullScanAt <= now else {
            return true
        }
        return now.timeIntervalSince(lastFullScanAt) >= TimeInterval(autoScanIntervalDays) * 86_400
    }
}

public struct AppPreferencesStore: @unchecked Sendable {
    private let storeURL: URL
    private let fileManager: FileManager

    public init(
        storeURL: URL = AppPreferencesStore.defaultStoreURL(),
        fileManager: FileManager = .default
    ) {
        self.storeURL = storeURL
        self.fileManager = fileManager
    }

    public func load() throws -> AppPreferences {
        guard fileManager.fileExists(atPath: storeURL.path) else {
            return AppPreferences()
        }

        let data = try Data(contentsOf: storeURL)
        return (try? JSONDecoder().decode(AppPreferences.self, from: data)) ?? AppPreferences()
    }

    public func save(_ preferences: AppPreferences) throws {
        let directoryURL = storeURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(preferences)
        try data.write(to: storeURL, options: [.atomic])
    }

    public static func defaultStoreURL() -> URL {
        AppManSupportDirectory.url()
            .appendingPathComponent("preferences.json")
    }
}
