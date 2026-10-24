import Foundation

/// 字符串，或按架构取值的对象（`arm64` / `x86_64` / `default`）。
public struct ArchString: Codable, Equatable, Sendable, ExpressibleByStringLiteral {
    public enum Storage: Equatable, Sendable {
        case single(String)
        case perArchitecture([String: String])
    }

    public let storage: Storage

    public init(_ value: String) {
        storage = .single(value)
    }

    public init(perArchitecture values: [String: String]) {
        storage = .perArchitecture(values)
    }

    public init(stringLiteral value: String) {
        self.init(value)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(String.self) {
            storage = .single(value)
        } else {
            storage = .perArchitecture(try container.decode([String: String].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch storage {
        case let .single(value):
            try container.encode(value)
        case let .perArchitecture(values):
            try container.encode(values)
        }
    }

    public func resolved(for architecture: PackageTargetArchitecture) -> String? {
        switch storage {
        case let .single(value):
            return value
        case let .perArchitecture(values):
            return values[architecture.recipeKey] ?? values["default"]
        }
    }
}

public extension PackageTargetArchitecture {
    var recipeKey: String {
        switch self {
        case .appleSilicon:
            return "arm64"
        case .intel:
            return "x86_64"
        }
    }
}

public enum UpdateRecipeError: LocalizedError, Equatable {
    case unsupportedArchitecture(field: String)
    case invalidPattern(String)
    case invalidURL(String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case let .unsupportedArchitecture(field):
            return "Recipe 没有当前 Mac 架构可用的 \(field)"
        case let .invalidPattern(pattern):
            return "Recipe 正则无效：\(pattern)"
        case let .invalidURL(value):
            return "Recipe 地址无效：\(value)"
        case let .invalidResponse(message):
            return "Recipe 来源响应无法解析：\(message)"
        }
    }
}

public struct UpdateRecipeRelease: Equatable, Sendable {
    public let latestVersion: String
    public let packageURL: URL?
    /// 小写十六进制 SHA-256；来源没有提供时为 nil。
    public let sha256: String?

    public init(latestVersion: String, packageURL: URL?, sha256: String? = nil) {
        self.latestVersion = latestVersion
        self.packageURL = packageURL
        self.sha256 = sha256
    }
}

public struct UpdateRecipe: Codable, Equatable, Identifiable, Sendable {
    public static let currentSchemaVersion = 2

    public let id: String
    public let name: String
    public let revision: Int
    /// 仅用户 Recipe：派生自内置 Recipe 的哪个 revision；nil 表示用户自行编写，不参与过期判断。
    public let baseRevision: Int?
    public let notes: String?
    public let match: Match
    public let installedVersion: InstalledVersionSource?
    public let source: Source
    public let packageURL: ArchString?
    public let updatePageURL: URL?

    public init(
        id: String,
        name: String,
        revision: Int = 1,
        baseRevision: Int? = nil,
        notes: String? = nil,
        match: Match,
        installedVersion: InstalledVersionSource? = nil,
        source: Source,
        packageURL: ArchString? = nil,
        updatePageURL: URL? = nil
    ) {
        self.id = id
        self.name = name
        self.revision = revision
        self.baseRevision = baseRevision
        self.notes = notes
        self.match = match
        self.installedVersion = installedVersion
        self.source = source
        self.packageURL = packageURL
        self.updatePageURL = updatePageURL
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case id
        case name
        case revision
        case baseRevision
        case notes
        case match
        case installedVersion
        case source
        case packageURL
        case updatePageURL
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) else {
            self = try LegacyUpdateRecipe(from: decoder).converted()
            return
        }
        guard schemaVersion == Self.currentSchemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion,
                in: container,
                debugDescription: "不支持的 Recipe schemaVersion：\(schemaVersion)"
            )
        }

        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        revision = try container.decode(Int.self, forKey: .revision)
        baseRevision = try container.decodeIfPresent(Int.self, forKey: .baseRevision)
        notes = try container.decodeIfPresent(String.self, forKey: .notes)
        match = try container.decode(Match.self, forKey: .match)
        installedVersion = try container.decodeIfPresent(InstalledVersionSource.self, forKey: .installedVersion)
        source = try container.decode(Source.self, forKey: .source)
        packageURL = try container.decodeIfPresent(ArchString.self, forKey: .packageURL)
        updatePageURL = try container.decodeIfPresent(URL.self, forKey: .updatePageURL)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(revision, forKey: .revision)
        try container.encode(baseRevision, forKey: .baseRevision)
        try container.encode(notes, forKey: .notes)
        try container.encode(match, forKey: .match)
        try container.encode(installedVersion, forKey: .installedVersion)
        try container.encode(source, forKey: .source)
        try container.encode(packageURL, forKey: .packageURL)
        try container.encode(updatePageURL, forKey: .updatePageURL)
    }

    public enum InstalledVersionSource: String, Codable, Equatable, Sendable {
        case shortVersion
        case buildVersion
    }

    func installedVersion(for app: AppRecord) -> String? {
        switch installedVersion ?? .shortVersion {
        case .shortVersion:
            return app.shortVersion
        case .buildVersion:
            return app.buildVersion
        }
    }

    public struct Match: Codable, Equatable, Sendable {
        public let bundleIdentifier: String?
        public let appName: String?
        public let teamIdentifier: String?

        public init(bundleIdentifier: String?, appName: String? = nil, teamIdentifier: String? = nil) {
            self.bundleIdentifier = bundleIdentifier
            self.appName = appName
            self.teamIdentifier = teamIdentifier
        }

        private enum CodingKeys: String, CodingKey {
            case bundleIdentifier
            case appName
            case teamIdentifier
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            bundleIdentifier = try container.decodeIfPresent(String.self, forKey: .bundleIdentifier)
            appName = try container.decodeIfPresent(String.self, forKey: .appName)
            teamIdentifier = try container.decodeIfPresent(String.self, forKey: .teamIdentifier)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(bundleIdentifier, forKey: .bundleIdentifier)
            try container.encode(appName, forKey: .appName)
            try container.encode(teamIdentifier, forKey: .teamIdentifier)
        }
    }

    public enum HTMLSelect: String, Codable, Equatable, Sendable {
        case first
        case max
    }

    public enum NoneReason: String, Codable, Equatable, Sendable {
        case bundled
        case selfUpdatesOnly
        case noPublicChannel
    }

    public enum HeuristicDetector: String, Codable, Equatable, Sendable {
        case json
        case webPage
    }

    public struct HTMLCheck: Codable, Equatable, Sendable {
        public let url: ArchString
        public let pattern: ArchString

        public init(url: ArchString, pattern: ArchString) {
            self.url = url
            self.pattern = pattern
        }
    }

    public struct HTMLDownload: Codable, Equatable, Sendable {
        /// nil 表示使用第一个 check 的地址；支持 `{version}` 占位符。
        public let url: ArchString?
        public let pattern: ArchString

        public init(url: ArchString?, pattern: ArchString) {
            self.url = url
            self.pattern = pattern
        }

        private enum CodingKeys: String, CodingKey {
            case url
            case pattern
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            url = try container.decodeIfPresent(ArchString.self, forKey: .url)
            pattern = try container.decode(ArchString.self, forKey: .pattern)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(url, forKey: .url)
            try container.encode(pattern, forKey: .pattern)
        }
    }

    public enum Source: Codable, Equatable, Sendable {
        case githubRelease(repo: String, tagPattern: ArchString?, asset: ArchString?)
        case sparkle(feedURL: ArchString, asset: ArchString?)
        case electronUpdater(url: ArchString, asset: ArchString?)
        case json(url: ArchString, version: String, versionPattern: ArchString?, download: String?)
        case homebrewCask(token: String)
        case redirect(url: ArchString, versionPattern: ArchString?)
        case html(checks: [HTMLCheck], select: HTMLSelect, download: HTMLDownload?)
        case none(reason: NoneReason)
        case heuristic(url: URL, detector: HeuristicDetector?)

        private enum CodingKeys: String, CodingKey {
            case type
            case repo
            case tagPattern
            case asset
            case feedURL
            case url
            case version
            case versionPattern
            case download
            case token
            case reason
            case checks
            case select
            case detector
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let type = try c.decode(String.self, forKey: .type)
            switch type {
            case "githubRelease":
                self = .githubRelease(
                    repo: try c.decode(String.self, forKey: .repo),
                    tagPattern: try c.decodeIfPresent(ArchString.self, forKey: .tagPattern),
                    asset: try c.decodeIfPresent(ArchString.self, forKey: .asset)
                )
            case "sparkle":
                self = .sparkle(
                    feedURL: try c.decode(ArchString.self, forKey: .feedURL),
                    asset: try c.decodeIfPresent(ArchString.self, forKey: .asset)
                )
            case "electronUpdater":
                self = .electronUpdater(
                    url: try c.decode(ArchString.self, forKey: .url),
                    asset: try c.decodeIfPresent(ArchString.self, forKey: .asset)
                )
            case "json":
                self = .json(
                    url: try c.decode(ArchString.self, forKey: .url),
                    version: try c.decode(String.self, forKey: .version),
                    versionPattern: try c.decodeIfPresent(ArchString.self, forKey: .versionPattern),
                    download: try c.decodeIfPresent(String.self, forKey: .download)
                )
            case "homebrewCask":
                self = .homebrewCask(token: try c.decode(String.self, forKey: .token))
            case "redirect":
                self = .redirect(
                    url: try c.decode(ArchString.self, forKey: .url),
                    versionPattern: try c.decodeIfPresent(ArchString.self, forKey: .versionPattern)
                )
            case "html":
                self = .html(
                    checks: try c.decode([HTMLCheck].self, forKey: .checks),
                    select: try c.decode(HTMLSelect.self, forKey: .select),
                    download: try c.decodeIfPresent(HTMLDownload.self, forKey: .download)
                )
            case "none":
                self = .none(reason: try c.decode(NoneReason.self, forKey: .reason))
            case "heuristic":
                self = .heuristic(
                    url: try c.decode(URL.self, forKey: .url),
                    detector: try c.decodeIfPresent(HeuristicDetector.self, forKey: .detector)
                )
            default:
                throw DecodingError.dataCorruptedError(
                    forKey: .type,
                    in: c,
                    debugDescription: "未知的 Recipe source.type：\(type)"
                )
            }
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case let .githubRelease(repo, tagPattern, asset):
                try c.encode("githubRelease", forKey: .type)
                try c.encode(repo, forKey: .repo)
                try c.encode(tagPattern, forKey: .tagPattern)
                try c.encode(asset, forKey: .asset)
            case let .sparkle(feedURL, asset):
                try c.encode("sparkle", forKey: .type)
                try c.encode(feedURL, forKey: .feedURL)
                try c.encode(asset, forKey: .asset)
            case let .electronUpdater(url, asset):
                try c.encode("electronUpdater", forKey: .type)
                try c.encode(url, forKey: .url)
                try c.encode(asset, forKey: .asset)
            case let .json(url, version, versionPattern, download):
                try c.encode("json", forKey: .type)
                try c.encode(url, forKey: .url)
                try c.encode(version, forKey: .version)
                try c.encode(versionPattern, forKey: .versionPattern)
                try c.encode(download, forKey: .download)
            case let .homebrewCask(token):
                try c.encode("homebrewCask", forKey: .type)
                try c.encode(token, forKey: .token)
            case let .redirect(url, versionPattern):
                try c.encode("redirect", forKey: .type)
                try c.encode(url, forKey: .url)
                try c.encode(versionPattern, forKey: .versionPattern)
            case let .html(checks, select, download):
                try c.encode("html", forKey: .type)
                try c.encode(checks, forKey: .checks)
                try c.encode(select, forKey: .select)
                try c.encode(download, forKey: .download)
            case let .none(reason):
                try c.encode("none", forKey: .type)
                try c.encode(reason, forKey: .reason)
            case let .heuristic(url, detector):
                try c.encode("heuristic", forKey: .type)
                try c.encode(url, forKey: .url)
                try c.encode(detector, forKey: .detector)
            }
        }

        public var isNone: Bool {
            if case .none = self {
                return true
            }
            return false
        }
    }
}

/// v1 格式（没有 `schemaVersion`），仅用于加载时在内存中转换。
private struct LegacyUpdateRecipe: Decodable {
    struct Match: Decodable {
        let bundleIdentifier: String?
        let appName: String?
    }

    struct Check: Decodable {
        struct Extract: Decodable {
            let pattern: String
            let versionGroup: Int
        }

        let url: URL
        let extract: Extract
    }

    struct Download: Decodable {
        let url: URL?
        let sourceURL: URL?
        let sourceURLTemplate: String?
        let pattern: String?
        let urlGroup: Int?
    }

    let id: String
    let name: String
    let recipePrompt: String?
    let installedVersionSource: UpdateRecipe.InstalledVersionSource?
    let match: Match
    let checks: [Check]
    let updatePageURL: URL?
    let download: Download?

    func converted() throws -> UpdateRecipe {
        let match = UpdateRecipe.Match(
            bundleIdentifier: match.bundleIdentifier,
            appName: match.bundleIdentifier == nil ? match.appName : nil
        )

        let source: UpdateRecipe.Source
        var packageURL: ArchString?
        if checks.isEmpty {
            source = .none(reason: .noPublicChannel)
        } else {
            guard checks.allSatisfy({ $0.extract.versionGroup == 1 }) else {
                throw Self.unsupported("v1 Recipe 的 versionGroup 只支持 1")
            }

            var htmlDownload: UpdateRecipe.HTMLDownload?
            if let download {
                if let url = download.url {
                    packageURL = ArchString(url.absoluteString)
                }
                if let pattern = download.pattern,
                   let sourceURL = download.sourceURL?.absoluteString ?? download.sourceURLTemplate {
                    guard (download.urlGroup ?? 1) == 1 else {
                        throw Self.unsupported("v1 Recipe 的 download.urlGroup 只支持 1")
                    }
                    htmlDownload = UpdateRecipe.HTMLDownload(url: ArchString(sourceURL), pattern: ArchString(pattern))
                }
            }

            source = .html(
                checks: checks.map {
                    UpdateRecipe.HTMLCheck(url: ArchString($0.url.absoluteString), pattern: ArchString($0.extract.pattern))
                },
                select: .max,
                download: htmlDownload
            )
        }

        return UpdateRecipe(
            id: id,
            name: name,
            revision: 0,
            baseRevision: 0,
            notes: recipePrompt,
            match: match,
            installedVersion: installedVersionSource,
            source: source,
            packageURL: packageURL,
            updatePageURL: updatePageURL
        )
    }

    private static func unsupported(_ message: String) -> DecodingError {
        DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: message))
    }
}
