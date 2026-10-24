import Foundation

/// 把用户确认的更新网址固化成用户 Recipe：先探测出能解析它的结构化来源，
/// 之后每次检查都走同一个来源，而不是重新跑一遍启发式检测器链。
public struct UserUpdateRecipeFactory: Sendable {
    private let fetchData: @Sendable (URL) throws -> Data
    private let redirectDetector: any SelfHostedUpdateDetecting

    public init(
        fetchData: @escaping @Sendable (URL) throws -> Data = { try SelfHostedUpdateChecker.defaultFetchData($0) },
        redirectDetector: any SelfHostedUpdateDetecting = RedirectDownloadUpdateDetector()
    ) {
        self.fetchData = fetchData
        self.redirectDetector = redirectDetector
    }

    /// - Parameters:
    ///   - existing: 当前对该 App 生效的 Recipe（内置或用户），用于继承 `id`、版本来源并计算 `baseRevision`。
    ///   - existingIsUserRecipe: `existing` 是否来自用户目录。
    public func makeRecipe(
        for app: AppRecord,
        confirmedURL: URL,
        replacing existing: UpdateRecipe?,
        existingIsUserRecipe: Bool
    ) -> UpdateRecipe {
        let revision: Int
        let baseRevision: Int?
        if let existing {
            if existingIsUserRecipe {
                revision = existing.revision + 1
                baseRevision = existing.baseRevision
            } else {
                revision = 1
                baseRevision = existing.revision
            }
        } else {
            revision = 1
            baseRevision = nil
        }

        return UpdateRecipe(
            id: existing?.id ?? app.bundleIdentifier ?? app.id,
            name: app.name,
            revision: revision,
            baseRevision: baseRevision,
            notes: "用户确认的更新网址：\(confirmedURL.absoluteString)",
            match: existing?.match ?? UpdateRecipe.Match(
                bundleIdentifier: app.bundleIdentifier,
                appName: app.bundleIdentifier == nil ? app.name : nil
            ),
            installedVersion: existing?.installedVersion,
            source: detectSource(for: app, url: confirmedURL),
            packageURL: nil,
            updatePageURL: confirmedURL
        )
    }

    private func detectSource(for app: AppRecord, url: URL) -> UpdateRecipe.Source {
        let candidates: [(source: UpdateRecipe.Source, detector: any SelfHostedUpdateDetecting)] = [
            (
                Self.githubSource(for: url) ?? .heuristic(url: url, detector: nil),
                GitHubReleaseUpdateDetector(fetchData: fetchData)
            ),
            (
                .sparkle(feedURL: ArchString(url.absoluteString), asset: nil),
                SparkleFeedUpdateDetector(fetchData: fetchData)
            ),
            (
                .heuristic(url: url, detector: .json),
                JSONAPIUpdateDetector(fetchData: fetchData)
            ),
            (
                .redirect(url: ArchString(url.absoluteString), versionPattern: nil),
                redirectDetector
            ),
            (
                .heuristic(url: url, detector: .webPage),
                GenericWebPageUpdateDetector(fetchData: fetchData)
            ),
        ]

        for candidate in candidates {
            if let release = try? candidate.detector.detectRelease(for: app, updateURL: url),
               !release.latestVersion.isEmpty {
                return candidate.source
            }
        }
        return .heuristic(url: url, detector: nil)
    }

    private static func githubSource(for url: URL) -> UpdateRecipe.Source? {
        guard url.host(percentEncoded: false)?.lowercased() == "github.com" else {
            return nil
        }
        let components = url.pathComponents.filter { $0 != "/" }
        guard components.count >= 2 else {
            return nil
        }
        return .githubRelease(repo: "\(components[0])/\(components[1])", tagPattern: nil, asset: nil)
    }
}

/// 旧版 `self-update-sources.json` → 用户 Recipe。
public struct LegacySelfUpdateSourceMigrator {
    private struct LegacyRecord: Decodable {
        let id: String
        let name: String
        let bundleIdentifier: String?
        let updateURL: URL
    }

    private let legacyFileURL: URL
    private let fileManager: FileManager

    public init(
        legacyFileURL: URL = LegacySelfUpdateSourceMigrator.defaultLegacyFileURL(),
        fileManager: FileManager = .default
    ) {
        self.legacyFileURL = legacyFileURL
        self.fileManager = fileManager
    }

    public static func defaultLegacyFileURL() -> URL {
        AppManSupportDirectory.url().appendingPathComponent("self-update-sources.json")
    }

    /// 返回迁移的记录数。旧逻辑里已有 Recipe 的 App 不看这份记录，所以这些记录被丢弃，
    /// 否则固化成用户规则后会反过来覆盖更准确的内置规则。
    @discardableResult
    public func migrate(into store: any UpdateRecipeStoring) throws -> Int {
        guard fileManager.fileExists(atPath: legacyFileURL.path) else {
            return 0
        }

        let records = try JSONDecoder().decode([LegacyRecord].self, from: Data(contentsOf: legacyFileURL))
        let report = try store.loadReport()

        var migratedCount = 0
        for record in records {
            let existing = report.recipes.first { Self.recipe($0, matches: record) }
            guard existing == nil else {
                continue
            }

            try store.saveUserRecipe(UpdateRecipe(
                id: record.bundleIdentifier ?? record.id,
                name: record.name,
                revision: 1,
                baseRevision: nil,
                notes: "由旧版手动更新网址迁移：\(record.updateURL.absoluteString)",
                match: UpdateRecipe.Match(
                    bundleIdentifier: record.bundleIdentifier,
                    appName: record.bundleIdentifier == nil ? record.name : nil
                ),
                source: .heuristic(url: record.updateURL, detector: nil),
                updatePageURL: record.updateURL
            ))
            migratedCount += 1
        }

        try fileManager.moveItem(
            at: legacyFileURL,
            to: legacyFileURL.appendingPathExtension("migrated")
        )
        return migratedCount
    }

    private static func recipe(_ recipe: UpdateRecipe, matches record: LegacyRecord) -> Bool {
        if let bundleIdentifier = recipe.match.bundleIdentifier {
            return bundleIdentifier == record.bundleIdentifier
        }
        return recipe.match.appName?.localizedCaseInsensitiveCompare(record.name) == .orderedSame
    }
}
