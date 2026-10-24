import XCTest
@testable import AppManCore

final class UpdateRecipeRunnerTests: XCTestCase {
    // MARK: - githubRelease

    func testGitHubReleasePicksArchitectureMatchingDiskImageAndStripsTagPrefix() throws {
        let stub = StubFeeds(["https://api.github.com/repos/acme/example/releases/latest": """
        {
          "tag_name": "v2.1.0",
          "assets": [
            { "browser_download_url": "https://github.com/acme/example/releases/download/v2.1.0/Example-2.1.0-windows-x64.zip" },
            { "browser_download_url": "https://github.com/acme/example/releases/download/v2.1.0/Example-2.1.0-macos-x64.dmg" },
            { "browser_download_url": "https://github.com/acme/example/releases/download/v2.1.0/Example-2.1.0-macos-arm64.dmg" },
            { "browser_download_url": "https://github.com/acme/example/releases/download/v2.1.0/checksums.txt" }
          ]
        }
        """])

        let release = try makeRunner(stub).latestRelease(
            using: makeRecipe(.githubRelease(repo: "acme/example", tagPattern: nil, asset: nil)),
            for: makeApp()
        )

        XCTAssertEqual(release, UpdateRecipeRelease(
            latestVersion: "2.1.0",
            packageURL: URL(string: "https://github.com/acme/example/releases/download/v2.1.0/Example-2.1.0-macos-arm64.dmg")
        ))
        XCTAssertEqual(stub.requests, ["https://api.github.com/repos/acme/example/releases/latest"])
    }

    func testGitHubReleaseTagPatternUsesCaptureGroupOnRawTag() throws {
        let stub = StubFeeds(["https://api.github.com/repos/acme/example/releases/latest": """
        { "tag_name": "release-3.4.5-build9", "assets": [] }
        """])

        let release = try makeRunner(stub).latestRelease(
            using: makeRecipe(.githubRelease(repo: "acme/example", tagPattern: #"release-([0-9.]+)-build"#, asset: nil)),
            for: makeApp()
        )

        XCTAssertEqual(release?.latestVersion, "3.4.5")
        XCTAssertNil(release?.packageURL)
    }

    func testGitHubReleaseAssetPatternFiltersCandidatesBeforeScoring() throws {
        let stub = StubFeeds(["https://api.github.com/repos/acme/example/releases/latest": """
        {
          "tag_name": "v2.0.0",
          "assets": [
            { "browser_download_url": "https://example.com/dl/Example-2.0.0-arm64.dmg" },
            { "browser_download_url": "https://example.com/dl/Example-2.0.0-arm64.zip" }
          ]
        }
        """])

        let release = try makeRunner(stub).latestRelease(
            using: makeRecipe(.githubRelease(repo: "acme/example", tagPattern: nil, asset: #"\.zip$"#)),
            for: makeApp()
        )

        XCTAssertEqual(release?.packageURL, URL(string: "https://example.com/dl/Example-2.0.0-arm64.zip"))
    }

    func testPackageConflictingWithArchitectureIsDroppedButVersionIsKept() throws {
        let feed = """
        {
          "tag_name": "v2.0.0",
          "assets": [ { "browser_download_url": "https://example.com/dl/Example-2.0.0-macos-arm64.dmg" } ]
        }
        """
        let stub = StubFeeds(["https://api.github.com/repos/acme/example/releases/latest": feed])
        let recipe = makeRecipe(.githubRelease(repo: "acme/example", tagPattern: nil, asset: nil))

        let intelRelease = try makeRunner(stub, architecture: .intel).latestRelease(using: recipe, for: makeApp())
        let armRelease = try makeRunner(stub, architecture: .appleSilicon).latestRelease(using: recipe, for: makeApp())

        XCTAssertEqual(intelRelease, UpdateRecipeRelease(latestVersion: "2.0.0", packageURL: nil))
        XCTAssertEqual(armRelease?.packageURL, URL(string: "https://example.com/dl/Example-2.0.0-macos-arm64.dmg"))
    }

    // MARK: - sparkle

    func testSparkleUsesNewestItemAndAssetPatternFiltersItsPackages() throws {
        let stub = StubFeeds(["https://example.com/appcast.xml": """
        <?xml version="1.0" encoding="utf-8"?>
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <item>
              <enclosure sparkle:shortVersionString="2.0.0" sparkle:version="200" url="https://example.com/Example-2.0.0.dmg" />
              <enclosure url="https://example.com/Example-2.0.0.zip" />
            </item>
            <item>
              <enclosure sparkle:shortVersionString="1.10.0" url="https://example.com/Example-1.10.0.zip" />
            </item>
          </channel>
        </rss>
        """])
        let runner = makeRunner(stub)

        let unfiltered = try runner.latestRelease(
            using: makeRecipe(.sparkle(feedURL: "https://example.com/appcast.xml", asset: nil)),
            for: makeApp()
        )
        let zipOnly = try runner.latestRelease(
            using: makeRecipe(.sparkle(feedURL: "https://example.com/appcast.xml", asset: #"\.zip$"#)),
            for: makeApp()
        )

        XCTAssertEqual(unfiltered?.latestVersion, "2.0.0")
        XCTAssertEqual(unfiltered?.packageURL, URL(string: "https://example.com/Example-2.0.0.dmg"))
        XCTAssertEqual(zipOnly?.packageURL, URL(string: "https://example.com/Example-2.0.0.zip"))
    }

    func testSparkleRejectsResponseThatIsNotXML() {
        let stub = StubFeeds(["https://example.com/appcast.xml": "{ \"not\": \"xml\" }"])

        XCTAssertThrowsError(try makeRunner(stub).latestRelease(
            using: makeRecipe(.sparkle(feedURL: "https://example.com/appcast.xml", asset: nil)),
            for: makeApp()
        )) { error in
            guard case .invalidResponse = error as? UpdateRecipeError else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    // MARK: - electronUpdater

    func testElectronUpdaterResolvesRelativeFilesAgainstFeedDirectory() throws {
        let stub = StubFeeds(["https://cdn.example.com/releases/mac/latest-mac.yml": """
        version: 2.0.0
        files:
          - url: Example-2.0.0-x64.dmg
            sha512: aaa
            size: 1
          - url: "Example-2.0.0-arm64.dmg"
            sha512: bbb
            size: 2
        path: Example-2.0.0-x64.dmg
        sha512: aaa
        releaseDate: '2026-01-01T00:00:00.000Z'
        """])

        let release = try makeRunner(stub).latestRelease(
            using: makeRecipe(.electronUpdater(url: "https://cdn.example.com/releases/mac/latest-mac.yml", asset: nil)),
            for: makeApp()
        )

        XCTAssertEqual(release, UpdateRecipeRelease(
            latestVersion: "2.0.0",
            packageURL: URL(string: "https://cdn.example.com/releases/mac/Example-2.0.0-arm64.dmg")
        ))
    }

    // MARK: - json

    func testJSONPathSupportsFieldFiltersAndRelativeDownload() throws {
        let stub = StubFeeds(["https://example.com/api/latest.json": """
        {
          "Releases": [
            { "Platform": "Windows", "Architecture": "universal", "ProductVersion": "1.0.0", "Url": "/dl/App-1.0.0.exe" },
            { "Platform": "MacOS", "Architecture": "x64", "ProductVersion": "4.0.0", "Url": "/dl/App-4.0.0.dmg" },
            { "Platform": "MacOS", "Architecture": "universal", "ProductVersion": "4.5.6", "Url": "/dl/App-4.5.6.dmg" }
          ]
        }
        """])

        let release = try makeRunner(stub).latestRelease(
            using: makeRecipe(.json(
                url: "https://example.com/api/latest.json",
                version: "$.Releases[Platform=MacOS][Architecture=universal].ProductVersion",
                versionPattern: nil,
                download: "Releases[Platform=MacOS][Architecture=universal].Url"
            )),
            for: makeApp()
        )

        XCTAssertEqual(release, UpdateRecipeRelease(
            latestVersion: "4.5.6",
            packageURL: URL(string: "https://example.com/dl/App-4.5.6.dmg")
        ))
    }

    func testJSONNumberVersionHasNoTrailingZeroAndPatternExtractsCaptureGroup() throws {
        let stub = StubFeeds(["https://example.com/api.json": #"{ "meta": { "build": 42, "label": "App v7.8" } }"#])
        let runner = makeRunner(stub)

        let numeric = try runner.latestRelease(
            using: makeRecipe(.json(url: "https://example.com/api.json", version: "meta.build", versionPattern: nil, download: nil)),
            for: makeApp()
        )
        let patterned = try runner.latestRelease(
            using: makeRecipe(.json(url: "https://example.com/api.json", version: "meta.label", versionPattern: #"v([0-9.]+)"#, download: nil)),
            for: makeApp()
        )

        XCTAssertEqual(numeric, UpdateRecipeRelease(latestVersion: "42", packageURL: nil))
        XCTAssertEqual(patterned, UpdateRecipeRelease(latestVersion: "7.8", packageURL: nil))
    }

    func testJSONMissingVersionPathYieldsNoRelease() throws {
        let stub = StubFeeds(["https://example.com/api.json": #"{ "other": 1 }"#])

        let release = try makeRunner(stub).latestRelease(
            using: makeRecipe(.json(url: "https://example.com/api.json", version: "meta.build", versionPattern: nil, download: nil)),
            for: makeApp()
        )

        XCTAssertNil(release)
    }

    // MARK: - homebrewCask

    func testHomebrewCaskReturnsVersionBeforeCommaPackageAndLowercasedSHA() throws {
        let sha = String(repeating: "AB", count: 32)
        let stub = StubFeeds(["https://formulae.brew.sh/api/cask/ollama.json": """
        {
          "token": "ollama",
          "version": "0.5.1,build42",
          "url": "https://github.com/ollama/ollama/releases/download/v0.5.1/Ollama-darwin.zip",
          "sha256": "\(sha)"
        }
        """])

        let release = try makeRunner(stub).latestRelease(using: makeRecipe(.homebrewCask(token: "ollama")), for: makeApp())

        XCTAssertEqual(release, UpdateRecipeRelease(
            latestVersion: "0.5.1",
            packageURL: URL(string: "https://github.com/ollama/ollama/releases/download/v0.5.1/Ollama-darwin.zip"),
            sha256: sha.lowercased()
        ))
        XCTAssertEqual(stub.requests, ["https://formulae.brew.sh/api/cask/ollama.json"])
    }

    func testHomebrewCaskNoCheckDigestIsNotReported() throws {
        let stub = StubFeeds(["https://formulae.brew.sh/api/cask/example.json": """
        { "version": "1.2.3", "url": "https://example.com/Example.dmg", "sha256": "no_check" }
        """])

        let release = try makeRunner(stub).latestRelease(using: makeRecipe(.homebrewCask(token: "example")), for: makeApp())

        XCTAssertEqual(release?.latestVersion, "1.2.3")
        XCTAssertNil(release?.sha256)
    }

    // MARK: - redirect

    func testRedirectUsesFinalPackageURLAndFileNameVersion() throws {
        let runner = makeRunner(StubFeeds([:]), resolveFinalURL: { url in
            XCTAssertEqual(url, URL(string: "https://example.com/download/latest"))
            return URL(string: "https://cdn.example.com/files/App-1.4.2.dmg")!
        })

        let release = try runner.latestRelease(
            using: makeRecipe(.redirect(url: "https://example.com/download/latest", versionPattern: nil)),
            for: makeApp()
        )
        let patterned = try runner.latestRelease(
            using: makeRecipe(.redirect(url: "https://example.com/download/latest", versionPattern: #"App-(.+)\.dmg"#)),
            for: makeApp()
        )

        let expected = UpdateRecipeRelease(
            latestVersion: "1.4.2",
            packageURL: URL(string: "https://cdn.example.com/files/App-1.4.2.dmg")
        )
        XCTAssertEqual(release, expected)
        XCTAssertEqual(patterned, expected)
    }

    func testRedirectToNonPackageYieldsNoRelease() throws {
        let runner = makeRunner(StubFeeds([:]), resolveFinalURL: { _ in URL(string: "https://example.com/landing.html")! })

        let release = try runner.latestRelease(
            using: makeRecipe(.redirect(url: "https://example.com/download/latest", versionPattern: nil)),
            for: makeApp()
        )

        XCTAssertNil(release)
    }

    // MARK: - html

    func testHTMLFirstTakesFirstHitWhileMaxTakesNumericallyHighest() throws {
        let stub = StubFeeds(["https://example.com/releases": "App-1.9.0.dmg App-1.10.0.dmg App-1.2.0.dmg"])
        let check = UpdateRecipe.HTMLCheck(url: "https://example.com/releases", pattern: #"App-([0-9.]+)\.dmg"#)
        let runner = makeRunner(stub)

        let first = try runner.latestRelease(using: makeRecipe(.html(checks: [check], select: .first, download: nil)), for: makeApp())
        let max = try runner.latestRelease(using: makeRecipe(.html(checks: [check], select: .max, download: nil)), for: makeApp())

        XCTAssertEqual(first, UpdateRecipeRelease(latestVersion: "1.9.0", packageURL: nil))
        XCTAssertEqual(max, UpdateRecipeRelease(latestVersion: "1.10.0", packageURL: nil))
    }

    func testHTMLDownloadTemplateSubstitutesVersionAndResolvesRelativeLinks() throws {
        let stub = StubFeeds([
            "https://example.com/download": "<h1>Version 3.2.1</h1>",
            "https://example.com/files/3.2.1/": """
            <a href="Example-3.2.1-x64.dmg">Intel</a>
            <a href="Example-3.2.1-arm64.dmg">Apple Silicon</a>
            """,
        ])
        let recipe = makeRecipe(.html(
            checks: [UpdateRecipe.HTMLCheck(url: "https://example.com/download", pattern: #"Version ([0-9.]+)"#)],
            select: .first,
            download: UpdateRecipe.HTMLDownload(
                url: "https://example.com/files/{version}/",
                pattern: #"href="([^"]+\.dmg)""#
            )
        ))

        let release = try makeRunner(stub).latestRelease(using: recipe, for: makeApp())

        XCTAssertEqual(release, UpdateRecipeRelease(
            latestVersion: "3.2.1",
            packageURL: URL(string: "https://example.com/files/3.2.1/Example-3.2.1-arm64.dmg")
        ))
        XCTAssertEqual(stub.requests, ["https://example.com/download", "https://example.com/files/3.2.1/"])
    }

    func testHTMLPatternWithoutCaptureGroupOrWithBadRegexIsInvalidPattern() {
        let stub = StubFeeds(["https://example.com/download": "App-1.0.dmg"])

        for pattern in [#"App-[0-9.]+\.dmg"#, "(unbalanced"] {
            let recipe = makeRecipe(.html(
                checks: [UpdateRecipe.HTMLCheck(url: "https://example.com/download", pattern: ArchString(pattern))],
                select: .first,
                download: nil
            ))
            XCTAssertThrowsError(try makeRunner(stub).latestRelease(using: recipe, for: makeApp())) { error in
                XCTAssertEqual(error as? UpdateRecipeError, .invalidPattern(pattern))
            }
        }
    }

    func testHTMLNonUTF8ResponseIsInvalidResponseNotSkipped() {
        let stub = StubFeeds([:])
        stub.set("https://example.com/download", data: Data([0xFF, 0xFE, 0xFD]))
        let recipe = makeRecipe(.html(
            checks: [UpdateRecipe.HTMLCheck(url: "https://example.com/download", pattern: #"v([0-9.]+)"#)],
            select: .first,
            download: nil
        ))

        XCTAssertThrowsError(try makeRunner(stub).latestRelease(using: recipe, for: makeApp())) { error in
            guard case .invalidResponse = error as? UpdateRecipeError else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    // MARK: - cross-cutting

    func testSameURLIsFetchedOnceAcrossChecksAndDownload() throws {
        let stub = StubFeeds(["https://example.com/download": """
        Version 3.2.1 <a href="/files/Example-3.2.1.dmg">Download</a>
        """])
        let recipe = makeRecipe(.html(
            checks: [
                UpdateRecipe.HTMLCheck(url: "https://example.com/download", pattern: #"Version ([0-9.]+)"#),
                UpdateRecipe.HTMLCheck(url: "https://example.com/download", pattern: #"Example-([0-9.]+)\.dmg"#),
            ],
            select: .first,
            download: UpdateRecipe.HTMLDownload(url: nil, pattern: #"href="([^"]+\.dmg)""#)
        ))

        let release = try makeRunner(stub).latestRelease(using: recipe, for: makeApp())

        XCTAssertEqual(release?.packageURL, URL(string: "https://example.com/files/Example-3.2.1.dmg"))
        XCTAssertEqual(stub.requests, ["https://example.com/download"])
    }

    func testFailingURLIsNotRetriedWithinOneRunner() {
        let stub = StubFeeds([:])
        let runner = makeRunner(stub)
        let recipe = makeRecipe(.sparkle(feedURL: "https://example.com/appcast.xml", asset: nil))

        XCTAssertThrowsError(try runner.latestRelease(using: recipe, for: makeApp()))
        XCTAssertThrowsError(try runner.latestRelease(using: recipe, for: makeApp()))

        XCTAssertEqual(stub.requests, ["https://example.com/appcast.xml"])
    }

    func testRequiredFieldWithoutEntryForArchitectureThrowsUnsupportedArchitecture() {
        let recipe = makeRecipe(.sparkle(
            feedURL: ArchString(perArchitecture: ["x86_64": "https://example.com/intel.xml"]),
            asset: nil
        ))

        XCTAssertThrowsError(try makeRunner(StubFeeds([:]), architecture: .appleSilicon).latestRelease(using: recipe, for: makeApp())) { error in
            XCTAssertEqual(error as? UpdateRecipeError, .unsupportedArchitecture(field: "source.feedURL"))
        }
    }

    func testPerArchitectureFeedFallsBackToDefaultEntry() throws {
        let stub = StubFeeds(["https://example.com/universal.json": #"{ "v": "9.9" }"#])
        let recipe = makeRecipe(.json(
            url: ArchString(perArchitecture: ["x86_64": "https://example.com/intel.json", "default": "https://example.com/universal.json"]),
            version: "v",
            versionPattern: nil,
            download: nil
        ))

        let release = try makeRunner(stub, architecture: .appleSilicon).latestRelease(using: recipe, for: makeApp())

        XCTAssertEqual(release?.latestVersion, "9.9")
    }

    func testTopLevelPackageURLOverridesSourcePackageAndSubstitutesVersion() throws {
        let stub = StubFeeds(["https://example.com/api.json": #"{ "v": "5.6.7", "dl": "https://example.com/from-source.dmg" }"#])
        let source = UpdateRecipe.Source.json(url: "https://example.com/api.json", version: "v", versionPattern: nil, download: "dl")

        let release = try makeRunner(stub).latestRelease(
            using: makeRecipe(source, packageURL: "https://downloads.example.com/App-{version}.dmg"),
            for: makeApp()
        )

        XCTAssertEqual(release, UpdateRecipeRelease(
            latestVersion: "5.6.7",
            packageURL: URL(string: "https://downloads.example.com/App-5.6.7.dmg")
        ))
    }

    func testInvalidPackageURLOverrideThrowsInvalidURL() {
        let stub = StubFeeds(["https://example.com/api.json": #"{ "v": "1.0" }"#])
        let source = UpdateRecipe.Source.json(url: "https://example.com/api.json", version: "v", versionPattern: nil, download: nil)

        XCTAssertThrowsError(try makeRunner(stub).latestRelease(
            using: makeRecipe(source, packageURL: "not a url"),
            for: makeApp()
        )) { error in
            XCTAssertEqual(error as? UpdateRecipeError, .invalidURL("not a url"))
        }
    }

    func testNoneSourceYieldsNoReleaseWithoutFetching() throws {
        let stub = StubFeeds([:])

        let release = try makeRunner(stub).latestRelease(using: makeRecipe(.none(reason: .bundled)), for: makeApp())

        XCTAssertNil(release)
        XCTAssertEqual(stub.requests, [])
    }

    // MARK: - heuristic

    func testHeuristicWithoutDetectorTriesChainAndSharesTheResponseCache() throws {
        let stub = StubFeeds(["https://example.com/api/latest": """
        { "version": "2.0.0", "download": "https://example.com/App-2.0.0.dmg" }
        """])
        let url = URL(string: "https://example.com/api/latest")!

        let release = try makeRunner(stub).latestRelease(
            using: makeRecipe(.heuristic(url: url, detector: nil)),
            for: makeApp()
        )

        XCTAssertEqual(release, UpdateRecipeRelease(
            latestVersion: "2.0.0",
            packageURL: URL(string: "https://example.com/App-2.0.0.dmg")
        ))
        XCTAssertEqual(stub.requests, ["https://example.com/api/latest"])
    }

    func testHeuristicWebPageDetectorReadsVersionAndLink() throws {
        let stub = StubFeeds(["https://example.com/download": """
        <p>Latest version 3.1.0</p><a href="/App-3.1.0.dmg">Download</a>
        """])
        let url = URL(string: "https://example.com/download")!

        let release = try makeRunner(stub).latestRelease(
            using: makeRecipe(.heuristic(url: url, detector: .webPage)),
            for: makeApp()
        )

        XCTAssertEqual(release?.latestVersion, "3.1.0")
        XCTAssertEqual(release?.packageURL, URL(string: "https://example.com/App-3.1.0.dmg"))
    }

    // MARK: - Helpers

    private func makeRunner(
        _ stub: StubFeeds,
        architecture: PackageTargetArchitecture = .appleSilicon,
        resolveFinalURL: @escaping @Sendable (URL) throws -> URL = { _ in throw StubFeeds.StubError.unexpectedRedirect }
    ) -> UpdateRecipeRunner {
        UpdateRecipeRunner(
            fetchData: { try stub.data(for: $0) },
            resolveFinalURL: resolveFinalURL,
            architecture: architecture
        )
    }

    private func makeRecipe(_ source: UpdateRecipe.Source, packageURL: ArchString? = nil) -> UpdateRecipe {
        UpdateRecipe(
            id: "com.example.app",
            name: "Example",
            match: UpdateRecipe.Match(bundleIdentifier: "com.example.app"),
            source: source,
            packageURL: packageURL
        )
    }

    private func makeApp() -> AppRecord {
        AppRecord(
            id: "com.example.app",
            name: "Example",
            bundleIdentifier: "com.example.app",
            shortVersion: "1.0.0",
            buildVersion: "1",
            path: URL(fileURLWithPath: "/Applications/Example.app"),
            sizeBytes: 1
        )
    }
}

private final class StubFeeds: @unchecked Sendable {
    enum StubError: Error {
        case notFound(URL)
        case unexpectedRedirect
    }

    private let lock = NSLock()
    private var responses: [String: Data]
    private var recorded: [String] = []

    init(_ texts: [String: String]) {
        responses = texts.mapValues { Data($0.utf8) }
    }

    var requests: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func set(_ url: String, data: Data) {
        lock.lock()
        defer { lock.unlock() }
        responses[url] = data
    }

    func data(for url: URL) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(url.absoluteString)
        guard let data = responses[url.absoluteString] else {
            throw StubError.notFound(url)
        }
        return data
    }
}
