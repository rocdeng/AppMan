import Foundation

struct UpdateRecipeRunner: Sendable {
    private let fetchData: @Sendable (URL) throws -> Data
    private let resolveFinalURL: @Sendable (URL) throws -> URL
    private let architecture: PackageTargetArchitecture
    private let cache = ResponseCache()

    init(
        fetchData: @escaping @Sendable (URL) throws -> Data,
        resolveFinalURL: @escaping @Sendable (URL) throws -> URL = { try RedirectDownloadUpdateDetector.defaultResolveFinalURL($0) },
        architecture: PackageTargetArchitecture = .current
    ) {
        self.fetchData = fetchData
        self.resolveFinalURL = resolveFinalURL
        self.architecture = architecture
    }

    /// `source` 为 `none` 或取不到版本时返回 nil；抓取与解析失败时抛出。
    func latestRelease(using recipe: UpdateRecipe, for app: AppRecord) throws -> UpdateRecipeRelease? {
        let packageOverride = recipe.packageURL?.resolved(for: architecture)
        guard let release = try sourceRelease(
            for: recipe.source,
            app: app,
            includeHTMLDownload: packageOverride == nil
        ) else {
            return nil
        }
        guard let packageOverride else {
            return release
        }

        let url = try Self.httpURL(
            packageOverride.replacingOccurrences(of: "{version}", with: release.latestVersion)
        )
        // sha256 描述的是来源给出的那个文件；换成固定地址后它不再适用。
        return UpdateRecipeRelease(
            latestVersion: release.latestVersion,
            packageURL: url,
            sha256: url == release.packageURL ? release.sha256 : nil
        )
    }

    // MARK: - Sources

    private func sourceRelease(
        for source: UpdateRecipe.Source,
        app: AppRecord,
        includeHTMLDownload: Bool
    ) throws -> UpdateRecipeRelease? {
        switch source {
        case let .githubRelease(repo, tagPattern, asset):
            return try githubRelease(repo: repo, tagPattern: tagPattern, asset: asset)
        case let .sparkle(feedURL, asset):
            return try sparkleRelease(feedURL: feedURL, asset: asset)
        case let .electronUpdater(url, asset):
            return try electronRelease(url: url, asset: asset)
        case let .json(url, version, versionPattern, download):
            return try jsonRelease(url: url, version: version, versionPattern: versionPattern, download: download)
        case let .homebrewCask(token):
            return try caskRelease(token: token)
        case let .redirect(url, versionPattern):
            return try redirectRelease(url: url, versionPattern: versionPattern)
        case let .html(checks, select, download):
            return try htmlRelease(
                checks: checks,
                select: select,
                download: includeHTMLDownload ? download : nil
            )
        case .none:
            return nil
        case let .heuristic(url, detector):
            return try heuristicRelease(url: url, detector: detector, app: app)
        }
    }

    private func githubRelease(
        repo: String,
        tagPattern: ArchString?,
        asset: ArchString?
    ) throws -> UpdateRecipeRelease? {
        guard repo.range(of: #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil,
              let apiURL = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else {
            throw UpdateRecipeError.invalidURL(repo)
        }

        let tagRegex = try tagPattern?.resolved(for: architecture).map {
            try Self.regex($0, requiresCaptureGroup: true)
        }
        let assetRegex = try asset?.resolved(for: architecture).map {
            try Self.regex($0, requiresCaptureGroup: false)
        }

        let release: GitHubRelease
        do {
            release = try JSONDecoder().decode(GitHubRelease.self, from: try fetch(apiURL))
        } catch let error as DecodingError {
            throw UpdateRecipeError.invalidResponse("\(apiURL.absoluteString)：\(error.localizedDescription)")
        }

        let rawVersion: String?
        if let tagRegex {
            rawVersion = Self.captures(of: tagRegex, in: release.tagName).first
        } else {
            rawVersion = release.tagName.removingVersionPrefix()
        }
        guard let version = Self.normalizedVersion(rawVersion) else {
            return nil
        }

        let candidates = release.assets
            .compactMap { URL(string: $0.browserDownloadURL) }
            .filter(PackageURLParser.isPackageURL)
        return UpdateRecipeRelease(
            latestVersion: version,
            packageURL: selectPackage(from: candidates, assetRegex: assetRegex, version: version)
        )
    }

    private func sparkleRelease(feedURL: ArchString, asset: ArchString?) throws -> UpdateRecipeRelease? {
        let url = try requiredURL(feedURL, field: "source.feedURL")
        let assetRegex = try asset?.resolved(for: architecture).map {
            try Self.regex($0, requiresCaptureGroup: false)
        }

        guard let items = SparkleReleaseParser.parseItems(from: try fetch(url), baseURL: url) else {
            throw UpdateRecipeError.invalidResponse("\(url.absoluteString) 不是有效的 appcast XML")
        }
        guard let version = Self.maxVersion(items.map(\.version)) else {
            return nil
        }

        // 同一版本常按架构拆成多个 item，所以取所有版本等于最大值的 item 的安装包一起评分。
        let candidates = items
            .filter { !AppVersionComparator.isLatestVersion(version, newerThan: $0.version) }
            .flatMap(\.packageURLs)
        return UpdateRecipeRelease(
            latestVersion: version,
            packageURL: selectPackage(from: candidates, assetRegex: assetRegex, version: version)
        )
    }

    private func electronRelease(url: ArchString, asset: ArchString?) throws -> UpdateRecipeRelease? {
        let feedURL = try requiredURL(url, field: "source.url")
        let assetRegex = try asset?.resolved(for: architecture).map {
            try Self.regex($0, requiresCaptureGroup: false)
        }

        let feed = UpdateRecipeYAML.parseElectronUpdaterFeed(try fetchText(feedURL))
        guard let version = Self.normalizedVersion(feed.version) else {
            return nil
        }

        let candidates = feed.packageNames
            .compactMap { Self.resolve($0, relativeTo: feedURL) }
            .filter(PackageURLParser.isPackageURL)
        return UpdateRecipeRelease(
            latestVersion: version,
            packageURL: selectPackage(from: candidates, assetRegex: assetRegex, version: version)
        )
    }

    private func jsonRelease(
        url: ArchString,
        version versionPath: String,
        versionPattern: ArchString?,
        download downloadPath: String?
    ) throws -> UpdateRecipeRelease? {
        let feedURL = try requiredURL(url, field: "source.url")
        _ = try UpdateRecipeJSONPath.parse(versionPath)
        if let downloadPath {
            _ = try UpdateRecipeJSONPath.parse(downloadPath)
        }
        let versionRegex = try versionPattern?.resolved(for: architecture).map {
            try Self.regex($0, requiresCaptureGroup: true)
        }

        let responseData = try fetch(feedURL)
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: responseData, options: [.fragmentsAllowed])
        } catch {
            throw UpdateRecipeError.invalidResponse("\(feedURL.absoluteString) 不是有效的 JSON")
        }

        guard let versionValue = try UpdateRecipeJSONPath.value(at: versionPath, in: root) else {
            return nil
        }
        guard let rawVersion = UpdateRecipeJSONPath.scalarString(versionValue) else {
            throw UpdateRecipeError.invalidResponse("\(versionPath) 的值不是字符串或数字")
        }
        let extractedVersion: String?
        if let versionRegex {
            extractedVersion = Self.captures(of: versionRegex, in: rawVersion).first
        } else {
            extractedVersion = rawVersion
        }
        guard let version = Self.normalizedVersion(extractedVersion) else {
            return nil
        }

        var packageURL: URL?
        if let downloadPath,
           let downloadValue = try UpdateRecipeJSONPath.value(at: downloadPath, in: root) {
            guard let rawDownload = UpdateRecipeJSONPath.scalarString(downloadValue) else {
                throw UpdateRecipeError.invalidResponse("\(downloadPath) 的值不是字符串")
            }
            guard let resolved = Self.resolve(rawDownload, relativeTo: feedURL),
                  Self.isHTTPURL(resolved) else {
                throw UpdateRecipeError.invalidURL(rawDownload)
            }
            packageURL = resolved
        }
        return UpdateRecipeRelease(latestVersion: version, packageURL: packageURL)
    }

    private func caskRelease(token: String) throws -> UpdateRecipeRelease? {
        guard token.range(of: #"^[A-Za-z0-9@._+-]+$"#, options: .regularExpression) != nil,
              let apiURL = URL(string: "https://formulae.brew.sh/api/cask/\(token).json") else {
            throw UpdateRecipeError.invalidURL(token)
        }

        let cask: HomebrewCask
        do {
            cask = try JSONDecoder().decode(HomebrewCask.self, from: try fetch(apiURL))
        } catch let error as DecodingError {
            throw UpdateRecipeError.invalidResponse("\(apiURL.absoluteString)：\(error.localizedDescription)")
        }

        // `latest` 表示 cask 不跟踪版本，没有可比较的版本号。
        guard let version = Self.normalizedVersion(
            cask.version.map { String($0.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)[0]) }
        ), version != "latest" else {
            return nil
        }

        var packageURL: URL?
        if let rawURL = cask.url {
            guard let url = URL(string: rawURL), Self.isHTTPURL(url) else {
                throw UpdateRecipeError.invalidURL(rawURL)
            }
            packageURL = url
        }

        var sha256: String?
        if let rawSHA = cask.sha256?.trimmingCharacters(in: .whitespacesAndNewlines), rawSHA != "no_check" {
            guard rawSHA.range(of: #"^[0-9A-Fa-f]{64}$"#, options: .regularExpression) != nil else {
                throw UpdateRecipeError.invalidResponse("\(apiURL.absoluteString) 的 sha256 不是 64 位十六进制")
            }
            sha256 = rawSHA.lowercased()
        }
        return UpdateRecipeRelease(latestVersion: version, packageURL: packageURL, sha256: sha256)
    }

    private func redirectRelease(url: ArchString, versionPattern: ArchString?) throws -> UpdateRecipeRelease? {
        let startURL = try requiredURL(url, field: "source.url")
        let versionRegex = try versionPattern?.resolved(for: architecture).map {
            try Self.regex($0, requiresCaptureGroup: true)
        }

        let finalURL = try resolveFinalURL(startURL)
        guard PackageURLParser.isPackageURL(finalURL) else {
            return nil
        }

        let fileName = finalURL.lastPathComponent
        let extractedVersion: String?
        if let versionRegex {
            extractedVersion = Self.captures(of: versionRegex, in: fileName).first
        } else {
            extractedVersion = VersionStringParser.firstVersion(in: fileName)
        }
        guard let version = Self.normalizedVersion(extractedVersion) else {
            return nil
        }
        return UpdateRecipeRelease(latestVersion: version, packageURL: finalURL)
    }

    private func htmlRelease(
        checks: [UpdateRecipe.HTMLCheck],
        select: UpdateRecipe.HTMLSelect,
        download: UpdateRecipe.HTMLDownload?
    ) throws -> UpdateRecipeRelease? {
        var hits: [String] = []
        var firstCheckURL: URL?

        for (index, check) in checks.enumerated() {
            let url = try requiredURL(check.url, field: "source.checks[\(index)].url")
            let pattern = try resolvedValue(check.pattern, field: "source.checks[\(index)].pattern")
            let regex = try Self.regex(pattern, requiresCaptureGroup: true)
            firstCheckURL = firstCheckURL ?? url
            hits += Self.captures(of: regex, in: try fetchText(url)).compactMap { Self.normalizedVersion($0) }
        }

        let selected: String?
        switch select {
        case .first:
            selected = hits.first
        case .max:
            selected = Self.maxVersion(hits)
        }
        guard let version = selected else {
            return nil
        }
        guard let download else {
            return UpdateRecipeRelease(latestVersion: version, packageURL: nil)
        }

        let pattern = try resolvedValue(download.pattern, field: "source.download.pattern")
        let regex = try Self.regex(pattern, requiresCaptureGroup: true)
        let sourceURL: URL
        if let template = download.url {
            let raw = try resolvedValue(template, field: "source.download.url")
            sourceURL = try Self.httpURL(raw.replacingOccurrences(of: "{version}", with: version))
        } else if let firstCheckURL {
            sourceURL = firstCheckURL
        } else {
            return UpdateRecipeRelease(latestVersion: version, packageURL: nil)
        }

        let candidates = Self.captures(of: regex, in: try fetchText(sourceURL))
            .compactMap { Self.resolve($0.replacingOccurrences(of: "&amp;", with: "&"), relativeTo: sourceURL) }
            .filter(Self.isHTTPURL)
        return UpdateRecipeRelease(
            latestVersion: version,
            packageURL: UpdateRecipePackageSelector.bestCandidate(
                in: candidates,
                latestVersion: version,
                architecture: architecture
            )
        )
    }

    private func heuristicRelease(
        url: URL,
        detector: UpdateRecipe.HeuristicDetector?,
        app: AppRecord
    ) throws -> UpdateRecipeRelease? {
        let cached = cachedFetch
        let detectors: [any SelfHostedUpdateDetecting]
        switch detector {
        case .json:
            detectors = [JSONAPIUpdateDetector(fetchData: cached)]
        case .webPage:
            detectors = [GenericWebPageUpdateDetector(fetchData: cached)]
        case nil:
            detectors = [
                GitHubReleaseUpdateDetector(targetArchitecture: architecture, fetchData: cached),
                SparkleFeedUpdateDetector(fetchData: cached),
                JSONAPIUpdateDetector(fetchData: cached),
                RedirectDownloadUpdateDetector(resolveFinalURL: resolveFinalURL),
                GenericWebPageUpdateDetector(fetchData: cached),
            ]
        }

        for detector in detectors {
            if let release = try detector.detectRelease(for: app, updateURL: url) {
                return UpdateRecipeRelease(latestVersion: release.latestVersion, packageURL: release.packageURL)
            }
        }
        return nil
    }

    // MARK: - Fetching

    private var cachedFetch: @Sendable (URL) throws -> Data {
        let cache = self.cache
        let fetchData = self.fetchData
        return { try cache.data(for: $0, fetch: fetchData) }
    }

    private func fetch(_ url: URL) throws -> Data {
        try cache.data(for: url, fetch: fetchData)
    }

    private func fetchText(_ url: URL) throws -> String {
        guard let text = String(data: try fetch(url), encoding: .utf8) else {
            throw UpdateRecipeError.invalidResponse("\(url.absoluteString) 不是 UTF-8 文本")
        }
        return text
    }

    // MARK: - Helpers

    private func resolvedValue(_ value: ArchString, field: String) throws -> String {
        guard let resolved = value.resolved(for: architecture) else {
            throw UpdateRecipeError.unsupportedArchitecture(field: field)
        }
        return resolved
    }

    private func requiredURL(_ value: ArchString, field: String) throws -> URL {
        try Self.httpURL(try resolvedValue(value, field: field))
    }

    private func selectPackage(from candidates: [URL], assetRegex: NSRegularExpression?, version: String) -> URL? {
        var candidates = candidates
        if let assetRegex {
            candidates = candidates.filter { Self.matches(assetRegex, in: $0.absoluteString) }
        }
        return UpdateRecipePackageSelector.bestCandidate(
            in: candidates,
            latestVersion: version,
            architecture: architecture
        )
    }

    private static func httpURL(_ string: String) throws -> URL {
        guard let url = URL(string: string), isHTTPURL(url) else {
            throw UpdateRecipeError.invalidURL(string)
        }
        return url
    }

    private static func isHTTPURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        return url.host(percentEncoded: false)?.isEmpty == false
    }

    /// 相对地址按 `base` 所在目录解析；含空格等未编码字符时补一次百分号编码。
    private static func resolve(_ raw: String, relativeTo base: URL) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        if let url = URL(string: trimmed, relativeTo: base) {
            return url.absoluteURL
        }
        return trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)
            .flatMap { URL(string: $0, relativeTo: base) }?
            .absoluteURL
    }

    private static func regex(_ pattern: String, requiresCaptureGroup: Bool) throws -> NSRegularExpression {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              !requiresCaptureGroup || regex.numberOfCaptureGroups >= 1 else {
            throw UpdateRecipeError.invalidPattern(pattern)
        }
        return regex
    }

    private static func matches(_ regex: NSRegularExpression, in text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)) != nil
    }

    /// 全部命中的第 1 捕获组，按文本顺序；没有参与匹配的捕获组被跳过。
    private static func captures(of regex: NSRegularExpression, in text: String) -> [String] {
        regex.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)).compactMap { match in
            guard match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else {
                return nil
            }
            return String(text[range])
        }
    }

    private static func normalizedVersion(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// 与 `AppVersionComparator` 同一套比较规则；并列时保留靠前的。
    private static func maxVersion(_ versions: [String]) -> String? {
        versions.max { AppVersionComparator.isLatestVersion($1, newerThan: $0) }
    }
}

/// 同一个 runner 实例内，同一个 URL 只请求一次（失败也缓存，不在同一轮里重试）。
private final class ResponseCache: @unchecked Sendable {
    private final class Entry {
        let lock = NSLock()
        var result: Result<Data, Error>?
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func data(for url: URL, fetch: (URL) throws -> Data) throws -> Data {
        let entry = entry(for: url.absoluteString)
        entry.lock.lock()
        defer { entry.lock.unlock() }

        if let result = entry.result {
            return try result.get()
        }
        let result = Result { try fetch(url) }
        entry.result = result
        return try result.get()
    }

    private func entry(for key: String) -> Entry {
        lock.lock()
        defer { lock.unlock() }

        if let entry = entries[key] {
            return entry
        }
        let entry = Entry()
        entries[key] = entry
        return entry
    }
}

private struct GitHubRelease: Decodable {
    struct Asset: Decodable {
        let browserDownloadURL: String

        private enum CodingKeys: String, CodingKey {
            case browserDownloadURL = "browser_download_url"
        }
    }

    let tagName: String
    let assets: [Asset]

    private enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case assets
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tagName = try container.decode(String.self, forKey: .tagName)
        assets = try container.decodeIfPresent([Asset].self, forKey: .assets) ?? []
    }
}

private struct HomebrewCask: Decodable {
    let version: String?
    let url: String?
    let sha256: String?
}
