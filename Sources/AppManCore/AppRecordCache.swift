import Foundation
import os

public struct AppRecordCache: @unchecked Sendable {
    private static let schemaVersion = 2
    private static let logger = Logger(subsystem: "com.dengpeng.AppMan", category: "AppRecordCache")

    private let cacheURL: URL
    private let fileManager: FileManager

    public init(
        cacheURL: URL = AppRecordCache.defaultCacheURL(),
        fileManager: FileManager = .default
    ) {
        self.cacheURL = cacheURL
        self.fileManager = fileManager
    }

    public func load() throws -> [AppRecord] {
        guard fileManager.fileExists(atPath: cacheURL.path) else {
            return []
        }

        let data = try Data(contentsOf: cacheURL)
        guard let envelope = try? JSONDecoder().decode(CacheEnvelope.self, from: data) else {
            Self.logger.error("应用缓存整体解码失败，将重新扫描：\(cacheURL.path, privacy: .public)")
            return []
        }
        guard envelope.schemaVersion == Self.schemaVersion else {
            Self.logger.notice("应用缓存版本不匹配（\(envelope.schemaVersion)），将重新扫描")
            return []
        }

        let apps = envelope.apps.compactMap(\.value)
        if apps.count != envelope.apps.count {
            Self.logger.error("应用缓存中有 \(envelope.apps.count - apps.count) 条记录无法解码，已跳过")
        }
        return apps
    }

    public func save(_ apps: [AppRecord]) throws {
        let directoryURL = cacheURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(CachePayload(schemaVersion: Self.schemaVersion, apps: apps))
        try data.write(to: cacheURL, options: [.atomic])
    }

    public static func defaultCacheURL() -> URL {
        AppManSupportDirectory.url()
            .appendingPathComponent("apps-cache.json")
    }
}

private struct CachePayload: Encodable {
    let schemaVersion: Int
    let apps: [AppRecord]
}

private struct CacheEnvelope: Decodable {
    let schemaVersion: Int
    let apps: [LossyAppRecord]
}

/// 单条记录解码失败时返回 nil，避免一条坏数据丢弃整个缓存。
private struct LossyAppRecord: Decodable {
    let value: AppRecord?

    init(from decoder: Decoder) {
        value = try? AppRecord(from: decoder)
    }
}
