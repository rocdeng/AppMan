import Foundation

public protocol SelfHostedUpdateDetecting: Sendable {
    func detectRelease(for app: AppRecord, updateURL: URL) throws -> SelfHostedRelease?
}

public struct SelfHostedRelease: Equatable, Sendable {
    public let latestVersion: String
    public let packageURL: URL?

    public init(latestVersion: String, packageURL: URL?) {
        self.latestVersion = latestVersion
        self.packageURL = packageURL
    }
}

public struct GitHubReleaseUpdateDetector: SelfHostedUpdateDetecting {
    private let fetchData: @Sendable (URL) throws -> Data
    private let targetArchitecture: PackageTargetArchitecture

    public init(
        targetArchitecture: PackageTargetArchitecture = .current,
        fetchData: @escaping @Sendable (URL) throws -> Data
    ) {
        self.targetArchitecture = targetArchitecture
        self.fetchData = fetchData
    }

    public func detectRelease(for app: AppRecord, updateURL: URL) throws -> SelfHostedRelease? {
        guard let repository = GitHubRepository(url: updateURL) else {
            return nil
        }

        let data = try fetchData(repository.latestReleaseAPIURL)
        let release = try JSONDecoder().decode(GitHubLatestRelease.self, from: data)
        let latestVersion = release.tagName.removingVersionPrefix()
        guard !latestVersion.isEmpty else {
            return nil
        }

        return SelfHostedRelease(
            latestVersion: latestVersion,
            packageURL: Self.bestMacPackageURL(
                in: release.assets.map(\.browserDownloadURL),
                latestVersion: latestVersion,
                targetArchitecture: targetArchitecture
            )
        )
    }

    private static func bestMacPackageURL(
        in urls: [URL],
        latestVersion: String,
        targetArchitecture: PackageTargetArchitecture
    ) -> URL? {
        UpdateRecipePackageSelector.bestCandidate(
            in: urls.filter { PackageURLParser.isPackageURL($0) },
            latestVersion: latestVersion,
            architecture: targetArchitecture
        )
    }
}


private struct GitHubRepository {
    let owner: String
    let name: String

    init?(url: URL) {
        guard url.host(percentEncoded: false)?.lowercased() == "github.com" else {
            return nil
        }

        let components = url.pathComponents.filter { $0 != "/" }
        guard components.count >= 2 else {
            return nil
        }

        owner = components[0]
        name = components[1]
    }

    var latestReleaseAPIURL: URL {
        URL(string: "https://api.github.com/repos/\(owner)/\(name)/releases/latest")!
    }
}

private struct GitHubLatestRelease: Decodable {
    let tagName: String
    let assets: [Asset]

    private enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case assets
    }

    struct Asset: Decodable {
        let browserDownloadURL: URL

        private enum CodingKeys: String, CodingKey {
            case browserDownloadURL = "browser_download_url"
        }
    }
}

public struct GenericWebPageUpdateDetector: SelfHostedUpdateDetecting {
    private let fetchData: @Sendable (URL) throws -> Data

    public init(fetchData: @escaping @Sendable (URL) throws -> Data) {
        self.fetchData = fetchData
    }

    public func detectRelease(for app: AppRecord, updateURL: URL) throws -> SelfHostedRelease? {
        let data = try fetchData(updateURL)
        guard let html = String(data: data, encoding: .utf8),
              let latestVersion = WebPageVersionParser.latestVersion(in: html) else {
            return nil
        }

        return SelfHostedRelease(
            latestVersion: latestVersion,
            packageURL: PackageURLParser.bestPackageURL(
                in: html,
                baseURL: updateURL,
                latestVersion: latestVersion
            )
        )
    }
}

public struct SparkleFeedUpdateDetector: SelfHostedUpdateDetecting {
    private let fetchData: @Sendable (URL) throws -> Data

    public init(fetchData: @escaping @Sendable (URL) throws -> Data) {
        self.fetchData = fetchData
    }

    public func detectRelease(for app: AppRecord, updateURL: URL) throws -> SelfHostedRelease? {
        let data = try fetchData(updateURL)
        return SparkleReleaseParser.parseLatestRelease(from: data, baseURL: updateURL)
    }
}


public struct JSONAPIUpdateDetector: SelfHostedUpdateDetecting {
    private let fetchData: @Sendable (URL) throws -> Data

    public init(fetchData: @escaping @Sendable (URL) throws -> Data) {
        self.fetchData = fetchData
    }

    public func detectRelease(for app: AppRecord, updateURL: URL) throws -> SelfHostedRelease? {
        let data = try fetchData(updateURL)
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            return nil
        }
        return Self.extractRelease(from: object)
    }

    private static func extractRelease(from object: Any) -> SelfHostedRelease? {
        var versions: [String] = []
        var packageURLs: [URL] = []
        collectCandidates(from: object, versions: &versions, packageURLs: &packageURLs)

        guard let latestVersion = versions.max(by: { first, second in
            first.compare(second, options: .numeric) == .orderedAscending
        }) else {
            return nil
        }

        return SelfHostedRelease(
            latestVersion: latestVersion,
            packageURL: bestPackageURL(in: packageURLs, latestVersion: latestVersion)
        )
    }

    private static func collectCandidates(from object: Any, versions: inout [String], packageURLs: inout [URL]) {
        if let string = object as? String {
            if let url = URL(string: string), PackageURLParser.isPackageURL(url) {
                packageURLs.append(url)
            }
            if let version = VersionStringParser.firstVersion(in: string) {
                versions.append(version)
            }
            return
        }

        if let array = object as? [Any] {
            for value in array {
                collectCandidates(from: value, versions: &versions, packageURLs: &packageURLs)
            }
            return
        }

        guard let dictionary = object as? [String: Any] else {
            return
        }

        for (key, value) in dictionary {
            let normalizedKey = key.lowercased()
            if normalizedKey.contains("version"),
               let version = value as? String {
                versions.append(version.removingVersionPrefix())
            }

            if (normalizedKey.contains("url") || normalizedKey.contains("download")),
               let urlString = value as? String,
               let url = URL(string: urlString),
               PackageURLParser.isPackageURL(url) {
                packageURLs.append(url)
            }

            collectCandidates(from: value, versions: &versions, packageURLs: &packageURLs)
        }
    }

    private static func bestPackageURL(in urls: [URL], latestVersion: String) -> URL? {
        PackageURLParser.bestPackageURL(
            in: urls.map(\.absoluteString).joined(separator: "\n"),
            baseURL: URL(string: "https://example.invalid")!,
            latestVersion: latestVersion
        )
    }
}

public struct RedirectDownloadUpdateDetector: SelfHostedUpdateDetecting {
    private let resolveFinalURL: @Sendable (URL) throws -> URL

    public init() {
        resolveFinalURL = { url in
            try Self.defaultResolveFinalURL(url)
        }
    }

    public init(resolveFinalURL: @escaping @Sendable (URL) throws -> URL) {
        self.resolveFinalURL = resolveFinalURL
    }

    public func detectRelease(for app: AppRecord, updateURL: URL) throws -> SelfHostedRelease? {
        let finalURL = try resolveFinalURL(updateURL)
        guard PackageURLParser.isPackageURL(finalURL),
              let latestVersion = VersionStringParser.firstVersion(in: finalURL.lastPathComponent) else {
            return nil
        }

        return SelfHostedRelease(latestVersion: latestVersion, packageURL: finalURL)
    }

    public static func defaultResolveFinalURL(_ url: URL) throws -> URL {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        let semaphore = DispatchSemaphore(value: 0)
        var result: URL?
        var requestError: Error?

        let task = URLSession.shared.dataTask(with: request) { _, response, error in
            requestError = error
            result = response?.url
            semaphore.signal()
        }
        task.resume()
        semaphore.wait()

        if let requestError {
            throw requestError
        }
        return result ?? url
    }
}

private enum WebPageVersionParser {
    static func latestVersion(in html: String) -> String? {
        let patterns = [
            #"(?i)(?:latest\s+version|version|download|release)\D{0,32}v?([0-9]+(?:\.[0-9A-Za-z]+){1,5})(?=[^0-9A-Za-z]|$)"#,
            #"(?i)\bv([0-9]+(?:\.[0-9A-Za-z]+){1,5})(?=[^0-9A-Za-z]|$)"#,
        ]
        var versions: [String] = []

        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else {
                continue
            }
            let range = NSRange(html.startIndex..<html.endIndex, in: html)
            for match in regex.matches(in: html, range: range) {
                guard match.numberOfRanges > 1,
                      let versionRange = Range(match.range(at: 1), in: html) else {
                    continue
                }
                versions.append(Self.normalizedVersion(String(html[versionRange])))
            }
        }

        return versions.max { first, second in
            first.compare(second, options: .numeric) == .orderedAscending
        }
    }

    private static func normalizedVersion(_ value: String) -> String {
        value.replacingOccurrences(
            of: #"(?i)\.(?:dmg|pkg|zip)$"#,
            with: "",
            options: .regularExpression
        )
    }
}

enum VersionStringParser {
    static func firstVersion(in text: String) -> String? {
        let patterns = [
            #"(?i)\bv?([0-9]+(?:\.[0-9A-Za-z]+){1,5})(?=[^0-9A-Za-z]|$)"#,
        ]

        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else {
                continue
            }

            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            guard let match = regex.firstMatch(in: text, range: range),
                  match.numberOfRanges > 1,
                  let versionRange = Range(match.range(at: 1), in: text) else {
                continue
            }
            return String(text[versionRange]).removingPackageExtension()
        }

        return nil
    }
}
