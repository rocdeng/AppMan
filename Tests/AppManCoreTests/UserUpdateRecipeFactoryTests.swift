import XCTest
@testable import AppManCore

final class UserUpdateRecipeFactoryTests: XCTestCase {
    // MARK: - 来源探测

    func testGitHubURLProducesGitHubReleaseSource() {
        let requested = RequestLog()
        let factory = makeFactory { url in
            requested.record(url)
            return Data(#"{ "tag_name": "v2.0.0", "assets": [] }"#.utf8)
        }

        let recipe = factory.makeRecipe(
            for: makeApp(),
            confirmedURL: URL(string: "https://github.com/owner/project/releases")!,
            replacing: nil,
            existingIsUserRecipe: false
        )

        XCTAssertEqual(recipe.source, .githubRelease(repo: "owner/project", tagPattern: nil, asset: nil))
        XCTAssertEqual(requested.urls, [URL(string: "https://api.github.com/repos/owner/project/releases/latest")!])
    }

    func testUnreachableGitHubRepositoryFallsBackToHeuristic() {
        let url = URL(string: "https://github.com/owner/project")!
        let factory = makeFactory { _ in throw URLError(.notConnectedToInternet) }

        let recipe = factory.makeRecipe(for: makeApp(), confirmedURL: url, replacing: nil, existingIsUserRecipe: false)

        XCTAssertEqual(recipe.source, .heuristic(url: url, detector: nil))
    }

    func testAppcastXMLProducesSparkleSource() {
        let url = URL(string: "https://example.com/appcast.xml")!
        let factory = makeFactory { _ in Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <item>
              <enclosure sparkle:shortVersionString="2.5.0" url="https://example.com/Manual-2.5.0.zip" />
            </item>
          </channel>
        </rss>
        """.utf8) }

        let recipe = factory.makeRecipe(for: makeApp(), confirmedURL: url, replacing: nil, existingIsUserRecipe: false)

        XCTAssertEqual(recipe.source, .sparkle(feedURL: ArchString(url.absoluteString), asset: nil))
    }

    func testJSONResponseProducesJSONHeuristicSource() {
        let url = URL(string: "https://example.com/api/latest")!
        let factory = makeFactory { _ in Data("""
        { "latestVersion": "3.1.0", "downloadUrl": "https://cdn.example.com/Manual-3.1.0.dmg" }
        """.utf8) }

        let recipe = factory.makeRecipe(for: makeApp(), confirmedURL: url, replacing: nil, existingIsUserRecipe: false)

        XCTAssertEqual(recipe.source, .heuristic(url: url, detector: .json))
    }

    func testRedirectToPackageProducesRedirectSource() {
        let url = URL(string: "https://example.com/download/latest")!
        let factory = UserUpdateRecipeFactory(
            fetchData: { _ in throw URLError(.cannotParseResponse) },
            redirectDetector: RedirectDownloadUpdateDetector { _ in URL(string: "https://cdn.example.com/Manual-4.2.0.pkg")! }
        )

        let recipe = factory.makeRecipe(for: makeApp(), confirmedURL: url, replacing: nil, existingIsUserRecipe: false)

        XCTAssertEqual(recipe.source, .redirect(url: ArchString(url.absoluteString), versionPattern: nil))
    }

    func testVersionedWebPageProducesWebPageHeuristicSource() {
        let url = URL(string: "https://example.com/download")!
        let factory = makeFactory { _ in Data("<p>Download version 2.4.0</p>".utf8) }

        let recipe = factory.makeRecipe(for: makeApp(), confirmedURL: url, replacing: nil, existingIsUserRecipe: false)

        XCTAssertEqual(recipe.source, .heuristic(url: url, detector: .webPage))
    }

    func testUndetectableURLProducesHeuristicWithoutDetector() {
        let url = URL(string: "https://example.com/nothing")!
        let factory = makeFactory { _ in Data("Download the latest build".utf8) }

        let recipe = factory.makeRecipe(for: makeApp(), confirmedURL: url, replacing: nil, existingIsUserRecipe: false)

        XCTAssertEqual(recipe.source, .heuristic(url: url, detector: nil))
    }

    func testRecipeRecordsConfirmedURLAsUpdatePage() {
        let url = URL(string: "https://example.com/download")!
        let factory = makeFactory { _ in Data() }

        let recipe = factory.makeRecipe(for: makeApp(), confirmedURL: url, replacing: nil, existingIsUserRecipe: false)

        XCTAssertEqual(recipe.updatePageURL, url)
        XCTAssertNil(recipe.packageURL)
    }

    // MARK: - 身份与 revision

    func testNewRecipeUsesBundleIdentifierForIDAndMatch() {
        let factory = makeFactory { _ in Data() }

        let recipe = factory.makeRecipe(
            for: makeApp(name: "Manual", bundleIdentifier: "com.example.manual"),
            confirmedURL: URL(string: "https://example.com")!,
            replacing: nil,
            existingIsUserRecipe: false
        )

        XCTAssertEqual(recipe.id, "com.example.manual")
        XCTAssertEqual(recipe.name, "Manual")
        XCTAssertEqual(recipe.match, UpdateRecipe.Match(bundleIdentifier: "com.example.manual", appName: nil))
        XCTAssertEqual(recipe.revision, 1)
        XCTAssertNil(recipe.baseRevision)
    }

    func testNewRecipeForAppWithoutBundleIdentifierMatchesByName() {
        let factory = makeFactory { _ in Data() }

        let recipe = factory.makeRecipe(
            for: makeApp(name: "Manual", bundleIdentifier: nil),
            confirmedURL: URL(string: "https://example.com")!,
            replacing: nil,
            existingIsUserRecipe: false
        )

        XCTAssertEqual(recipe.id, "app-id")
        XCTAssertEqual(recipe.match, UpdateRecipe.Match(bundleIdentifier: nil, appName: "Manual"))
    }

    func testOverridingBuiltInRecipeRecordsItsRevisionAsBase() {
        let builtIn = UpdateRecipe(
            id: "com.example.manual",
            name: "Manual",
            revision: 4,
            match: UpdateRecipe.Match(bundleIdentifier: "com.example.manual", teamIdentifier: "TEAM123456"),
            installedVersion: .buildVersion,
            source: .none(reason: .noPublicChannel)
        )
        let factory = makeFactory { _ in Data() }

        let recipe = factory.makeRecipe(
            for: makeApp(),
            confirmedURL: URL(string: "https://example.com")!,
            replacing: builtIn,
            existingIsUserRecipe: false
        )

        XCTAssertEqual(recipe.id, "com.example.manual")
        XCTAssertEqual(recipe.revision, 1)
        XCTAssertEqual(recipe.baseRevision, 4)
        XCTAssertEqual(recipe.match, builtIn.match)
        XCTAssertEqual(recipe.installedVersion, .buildVersion)
    }

    func testReplacingUserRecipeBumpsRevisionAndKeepsBaseRevision() {
        let existing = UpdateRecipe(
            id: "com.example.manual",
            name: "Manual",
            revision: 2,
            baseRevision: 4,
            match: UpdateRecipe.Match(bundleIdentifier: "com.example.manual"),
            source: .heuristic(url: URL(string: "https://example.com/old")!, detector: nil)
        )
        let factory = makeFactory { _ in Data() }

        let recipe = factory.makeRecipe(
            for: makeApp(),
            confirmedURL: URL(string: "https://example.com/new")!,
            replacing: existing,
            existingIsUserRecipe: true
        )

        XCTAssertEqual(recipe.revision, 3)
        XCTAssertEqual(recipe.baseRevision, 4)
        XCTAssertEqual(recipe.updatePageURL, URL(string: "https://example.com/new"))
    }

    func testReplacingUserRecipeWithoutBaseRevisionStaysWithoutBase() {
        let existing = UpdateRecipe(
            id: "com.example.manual",
            name: "Manual",
            revision: 1,
            baseRevision: nil,
            match: UpdateRecipe.Match(bundleIdentifier: "com.example.manual"),
            source: .heuristic(url: URL(string: "https://example.com/old")!, detector: nil)
        )
        let factory = makeFactory { _ in Data() }

        let recipe = factory.makeRecipe(
            for: makeApp(),
            confirmedURL: URL(string: "https://example.com/new")!,
            replacing: existing,
            existingIsUserRecipe: true
        )

        XCTAssertEqual(recipe.revision, 2)
        XCTAssertNil(recipe.baseRevision)
    }

    func testGeneratedUserRecipeOverridesBuiltInAndNeverGoesStaleImmediately() throws {
        let builtInDirectory = try makeTemporaryDirectory()
        let userDirectory = try makeTemporaryDirectory()
        let builtIn = UpdateRecipe(
            id: "com.example.manual",
            name: "Manual",
            revision: 4,
            match: UpdateRecipe.Match(bundleIdentifier: "com.example.manual"),
            source: .none(reason: .noPublicChannel)
        )
        try JSONEncoder().encode(builtIn).write(to: builtInDirectory.appendingPathComponent("manual.json"))
        let store = FileUpdateRecipeStore(builtInDirectoryURLs: [builtInDirectory], userDirectoryURL: userDirectory)
        let factory = makeFactory { _ in Data() }

        let generated = factory.makeRecipe(
            for: makeApp(),
            confirmedURL: URL(string: "https://example.com/download")!,
            replacing: builtIn,
            existingIsUserRecipe: false
        )
        try store.saveUserRecipe(generated)
        let report = try store.loadReport()

        XCTAssertEqual(report.recipes, [generated])
        XCTAssertEqual(report.staleOverrides, [])
    }

    // MARK: - 旧版 self-update-sources.json 迁移

    func testMigrationCreatesHeuristicUserRecipesForUncoveredRecords() throws {
        let directory = try makeTemporaryDirectory()
        let legacyFile = directory.appendingPathComponent("self-update-sources.json")
        try writeLegacy([
            LegacyEntry(
                id: "/Applications/Manual.app",
                name: "Manual",
                bundleIdentifier: "com.example.manual",
                updateURL: "https://example.com/manual"
            ),
            LegacyEntry(
                id: "/Applications/Nameless.app",
                name: "Nameless",
                bundleIdentifier: nil,
                updateURL: "https://example.com/nameless"
            ),
        ], to: legacyFile)
        let store = FileUpdateRecipeStore(
            builtInDirectoryURLs: [],
            userDirectoryURL: directory.appendingPathComponent("user", isDirectory: true)
        )

        let count = try LegacySelfUpdateSourceMigrator(legacyFileURL: legacyFile).migrate(into: store)

        XCTAssertEqual(count, 2)
        let report = try store.loadReport()
        XCTAssertEqual(report.failures, [])
        let byID = Dictionary(uniqueKeysWithValues: report.recipes.map { ($0.id, $0) })

        let withBundle = try XCTUnwrap(byID["com.example.manual"])
        XCTAssertEqual(withBundle.name, "Manual")
        XCTAssertEqual(withBundle.source, .heuristic(url: URL(string: "https://example.com/manual")!, detector: nil))
        XCTAssertEqual(withBundle.match, UpdateRecipe.Match(bundleIdentifier: "com.example.manual", appName: nil))
        XCTAssertEqual(withBundle.updatePageURL, URL(string: "https://example.com/manual"))
        XCTAssertEqual(withBundle.revision, 1)
        XCTAssertNil(withBundle.baseRevision)

        let nameOnly = try XCTUnwrap(byID["/Applications/Nameless.app"])
        XCTAssertEqual(nameOnly.match, UpdateRecipe.Match(bundleIdentifier: nil, appName: "Nameless"))
        XCTAssertEqual(report.userRecipeIDs, Set(byID.keys))
    }

    func testMigrationSkipsRecordsCoveredByExistingRecipe() throws {
        let directory = try makeTemporaryDirectory()
        let builtInDirectory = try makeTemporaryDirectory()
        let legacyFile = directory.appendingPathComponent("self-update-sources.json")
        let coveredByBundle = UpdateRecipe(
            id: "com.example.covered",
            name: "Covered",
            match: UpdateRecipe.Match(bundleIdentifier: "com.example.covered"),
            source: .none(reason: .noPublicChannel)
        )
        let coveredByName = UpdateRecipe(
            id: "named",
            name: "Named",
            match: UpdateRecipe.Match(bundleIdentifier: nil, appName: "named app"),
            source: .none(reason: .noPublicChannel)
        )
        try JSONEncoder().encode(coveredByBundle).write(to: builtInDirectory.appendingPathComponent("a.json"))
        try JSONEncoder().encode(coveredByName).write(to: builtInDirectory.appendingPathComponent("b.json"))
        try writeLegacy([
            LegacyEntry(
                id: "/Applications/Covered.app",
                name: "Covered",
                bundleIdentifier: "com.example.covered",
                updateURL: "https://example.com/covered"
            ),
            LegacyEntry(
                id: "/Applications/Named App.app",
                name: "Named App",
                bundleIdentifier: nil,
                updateURL: "https://example.com/named"
            ),
            LegacyEntry(
                id: "/Applications/Fresh.app",
                name: "Fresh",
                bundleIdentifier: "com.example.fresh",
                updateURL: "https://example.com/fresh"
            ),
        ], to: legacyFile)
        let store = FileUpdateRecipeStore(
            builtInDirectoryURLs: [builtInDirectory],
            userDirectoryURL: directory.appendingPathComponent("user", isDirectory: true)
        )

        let count = try LegacySelfUpdateSourceMigrator(legacyFileURL: legacyFile).migrate(into: store)

        XCTAssertEqual(count, 1)
        let report = try store.loadReport()
        XCTAssertEqual(report.userRecipeIDs, ["com.example.fresh"])
        XCTAssertEqual(report.recipes.first { $0.id == "com.example.covered" }, coveredByBundle)
    }

    func testMigrationRenamesLegacyFileToMigrated() throws {
        let directory = try makeTemporaryDirectory()
        let legacyFile = directory.appendingPathComponent("self-update-sources.json")
        try writeLegacy([
            LegacyEntry(
                id: "/Applications/Manual.app",
                name: "Manual",
                bundleIdentifier: "com.example.manual",
                updateURL: "https://example.com/manual"
            ),
        ], to: legacyFile)
        let store = FileUpdateRecipeStore(
            builtInDirectoryURLs: [],
            userDirectoryURL: directory.appendingPathComponent("user", isDirectory: true)
        )

        try LegacySelfUpdateSourceMigrator(legacyFileURL: legacyFile).migrate(into: store)

        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyFile.path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("self-update-sources.json.migrated").path
        ))
    }

    func testMigrationRenamesFileEvenWhenEveryRecordIsCovered() throws {
        let directory = try makeTemporaryDirectory()
        let builtInDirectory = try makeTemporaryDirectory()
        let legacyFile = directory.appendingPathComponent("self-update-sources.json")
        let covering = UpdateRecipe(
            id: "com.example.covered",
            name: "Covered",
            match: UpdateRecipe.Match(bundleIdentifier: "com.example.covered"),
            source: .none(reason: .noPublicChannel)
        )
        try JSONEncoder().encode(covering).write(to: builtInDirectory.appendingPathComponent("a.json"))
        try writeLegacy([
            LegacyEntry(
                id: "/Applications/Covered.app",
                name: "Covered",
                bundleIdentifier: "com.example.covered",
                updateURL: "https://example.com/covered"
            ),
        ], to: legacyFile)
        let store = FileUpdateRecipeStore(
            builtInDirectoryURLs: [builtInDirectory],
            userDirectoryURL: directory.appendingPathComponent("user", isDirectory: true)
        )

        let count = try LegacySelfUpdateSourceMigrator(legacyFileURL: legacyFile).migrate(into: store)

        XCTAssertEqual(count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyFile.path))
        XCTAssertEqual(try store.loadReport().userRecipeIDs, [])
    }

    func testMigrationIsNoOpWhenLegacyFileIsAbsent() throws {
        let directory = try makeTemporaryDirectory()
        let userDirectory = directory.appendingPathComponent("user", isDirectory: true)
        let store = FileUpdateRecipeStore(builtInDirectoryURLs: [], userDirectoryURL: userDirectory)

        let count = try LegacySelfUpdateSourceMigrator(
            legacyFileURL: directory.appendingPathComponent("self-update-sources.json")
        ).migrate(into: store)

        XCTAssertEqual(count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: userDirectory.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testSecondMigrationRunDoesNothing() throws {
        let directory = try makeTemporaryDirectory()
        let legacyFile = directory.appendingPathComponent("self-update-sources.json")
        try writeLegacy([
            LegacyEntry(
                id: "/Applications/Manual.app",
                name: "Manual",
                bundleIdentifier: "com.example.manual",
                updateURL: "https://example.com/manual"
            ),
        ], to: legacyFile)
        let store = FileUpdateRecipeStore(
            builtInDirectoryURLs: [],
            userDirectoryURL: directory.appendingPathComponent("user", isDirectory: true)
        )
        let migrator = LegacySelfUpdateSourceMigrator(legacyFileURL: legacyFile)

        XCTAssertEqual(try migrator.migrate(into: store), 1)
        XCTAssertEqual(try migrator.migrate(into: store), 0)
    }

    // MARK: - Helpers

    private struct LegacyEntry: Encodable {
        let id: String
        let name: String
        let bundleIdentifier: String?
        let updateURL: String
        let confirmedAt = 0.0
    }

    private func writeLegacy(_ entries: [LegacyEntry], to url: URL) throws {
        try JSONEncoder().encode(entries).write(to: url)
    }

    private func makeFactory(
        fetchData: @escaping @Sendable (URL) throws -> Data
    ) -> UserUpdateRecipeFactory {
        UserUpdateRecipeFactory(
            fetchData: fetchData,
            // 不允许真实网络：重定向解析结果不是安装包，等同于“没有重定向”。
            redirectDetector: RedirectDownloadUpdateDetector { $0 }
        )
    }

    private func makeApp(
        name: String = "Manual",
        bundleIdentifier: String? = "com.example.manual"
    ) -> AppRecord {
        AppRecord(
            id: "app-id",
            name: name,
            bundleIdentifier: bundleIdentifier,
            shortVersion: "1.0",
            buildVersion: nil,
            path: URL(fileURLWithPath: "/Applications/\(name).app"),
            sizeBytes: 1,
            installSource: .manual(reason: "unknown")
        )
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}

private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URL] = []

    func record(_ url: URL) {
        lock.lock()
        recorded.append(url)
        lock.unlock()
    }

    var urls: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}
