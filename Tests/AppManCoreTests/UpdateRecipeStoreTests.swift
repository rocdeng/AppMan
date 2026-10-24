import XCTest
@testable import AppManCore

final class UpdateRecipeStoreTests: XCTestCase {
    // MARK: - 单个文件失败不影响其他规则

    func testCorruptUserFileIsSkippedAndReportedWhileOthersLoad() throws {
        let builtInDirectory = try makeTemporaryDirectory()
        let userDirectory = try makeTemporaryDirectory()
        let builtIn = makeRecipe(id: "com.example.builtin", name: "Builtin")
        let user = makeRecipe(id: "com.example.user", name: "User")
        try write(builtIn, named: "builtin.json", to: builtInDirectory)
        try write(user, named: "user.json", to: userDirectory)
        try Data("{ this is not json".utf8).write(to: userDirectory.appendingPathComponent("broken.json"))

        let report = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [builtInDirectory],
            userDirectoryURL: userDirectory
        ).loadReport()

        XCTAssertEqual(Set(report.recipes.map(\.id)), ["com.example.builtin", "com.example.user"])
        XCTAssertEqual(report.userRecipeIDs, ["com.example.user"])
        XCTAssertEqual(report.failures.map(\.fileURL.lastPathComponent), ["broken.json"])
        XCTAssertFalse(report.failures[0].message.isEmpty)
    }

    func testCorruptBuiltInFileIsSkippedAndReportedWhileOthersLoad() throws {
        let builtInDirectory = try makeTemporaryDirectory()
        try write(makeRecipe(id: "com.example.good", name: "Good"), named: "good.json", to: builtInDirectory)
        try Data(#"{"schemaVersion": 2, "id": "com.example.bad"}"#.utf8)
            .write(to: builtInDirectory.appendingPathComponent("bad.json"))

        let report = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [builtInDirectory],
            userDirectoryURL: try makeTemporaryDirectory()
        ).loadReport()

        XCTAssertEqual(report.recipes.map(\.id), ["com.example.good"])
        XCTAssertEqual(report.failures.map(\.fileURL.lastPathComponent), ["bad.json"])
    }

    func testUnsupportedSchemaVersionIsReportedAsFailureNotCrash() throws {
        let builtInDirectory = try makeTemporaryDirectory()
        try write(makeRecipe(id: "com.example.good", name: "Good"), named: "good.json", to: builtInDirectory)
        try Data("""
        {
          "schemaVersion": 3,
          "id": "com.example.future",
          "name": "Future",
          "revision": 1,
          "baseRevision": null,
          "notes": null,
          "match": { "bundleIdentifier": "com.example.future", "appName": null, "teamIdentifier": null },
          "installedVersion": null,
          "source": { "type": "none", "reason": "bundled" },
          "packageURL": null,
          "updatePageURL": null
        }
        """.utf8).write(to: builtInDirectory.appendingPathComponent("future.json"))

        let report = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [builtInDirectory],
            userDirectoryURL: try makeTemporaryDirectory()
        ).loadReport()

        XCTAssertEqual(report.recipes.map(\.id), ["com.example.good"])
        XCTAssertEqual(report.failures.map(\.fileURL.lastPathComponent), ["future.json"])
    }

    func testUnknownSourceTypeIsReportedAsFailure() throws {
        let builtInDirectory = try makeTemporaryDirectory()
        try Data("""
        {
          "schemaVersion": 2,
          "id": "com.example.odd",
          "name": "Odd",
          "revision": 1,
          "baseRevision": null,
          "notes": null,
          "match": { "bundleIdentifier": "com.example.odd", "appName": null, "teamIdentifier": null },
          "installedVersion": null,
          "source": { "type": "carrierPigeon" },
          "packageURL": null,
          "updatePageURL": null
        }
        """.utf8).write(to: builtInDirectory.appendingPathComponent("odd.json"))

        let report = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [builtInDirectory],
            userDirectoryURL: try makeTemporaryDirectory()
        ).loadReport()

        XCTAssertEqual(report.recipes, [])
        XCTAssertEqual(report.failures.map(\.fileURL.lastPathComponent), ["odd.json"])
    }

    func testMissingDirectoriesProduceEmptyReport() throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)

        let report = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [missing],
            userDirectoryURL: missing.appendingPathComponent("user", isDirectory: true)
        ).loadReport()

        XCTAssertEqual(report, RecipeLoadReport())
    }

    // MARK: - v1 文件在内存中转换

    func testV1RecipeConvertsChecksToHTMLMaxSource() throws {
        let directory = try makeTemporaryDirectory()
        try Data(#"""
        {
          "id": "com.example.v1",
          "name": "V1",
          "recipePrompt": "v1 说明",
          "installedVersionSource": "buildVersion",
          "match": { "bundleIdentifier": "com.example.v1", "appName": "V1", "officialHost": "example.com" },
          "checks": [
            {
              "url": "https://example.com/a",
              "extract": { "type": "linkRegex", "pattern": "App-([0-9.]+)\\.dmg", "versionGroup": 1 }
            },
            {
              "url": "https://example.com/b",
              "extract": { "type": "regex", "pattern": "Version ([0-9.]+)", "versionGroup": 1 }
            }
          ],
          "updatePageURL": "https://example.com/",
          "download": null
        }
        """#.utf8).write(to: directory.appendingPathComponent("v1.json"))

        let report = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [directory],
            userDirectoryURL: try makeTemporaryDirectory()
        ).loadReport()

        XCTAssertEqual(report.failures, [])
        XCTAssertEqual(report.recipes, [
            UpdateRecipe(
                id: "com.example.v1",
                name: "V1",
                revision: 0,
                baseRevision: 0,
                notes: "v1 说明",
                match: UpdateRecipe.Match(bundleIdentifier: "com.example.v1", appName: nil),
                installedVersion: .buildVersion,
                source: .html(
                    checks: [
                        UpdateRecipe.HTMLCheck(
                            url: "https://example.com/a",
                            pattern: ArchString(#"App-([0-9.]+)\.dmg"#)
                        ),
                        UpdateRecipe.HTMLCheck(url: "https://example.com/b", pattern: "Version ([0-9.]+)"),
                    ],
                    select: .max,
                    download: nil
                ),
                updatePageURL: URL(string: "https://example.com/")
            ),
        ])
    }

    func testV1RecipeWithoutChecksConvertsToNoPublicChannel() throws {
        let directory = try makeTemporaryDirectory()
        try Data(#"""
        {
          "id": "com.example.empty",
          "name": "Empty",
          "recipePrompt": null,
          "match": { "bundleIdentifier": "com.example.empty", "appName": "Empty", "officialHost": null },
          "checks": [],
          "updatePageURL": "https://example.com/download"
        }
        """#.utf8).write(to: directory.appendingPathComponent("empty.json"))

        let report = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [directory],
            userDirectoryURL: try makeTemporaryDirectory()
        ).loadReport()

        let recipe = try XCTUnwrap(report.recipes.first)
        XCTAssertEqual(report.failures, [])
        XCTAssertEqual(recipe.source, .none(reason: .noPublicChannel))
        XCTAssertEqual(recipe.updatePageURL, URL(string: "https://example.com/download"))
        XCTAssertEqual(recipe.revision, 0)
        XCTAssertEqual(recipe.baseRevision, 0)
    }

    func testV1AppNameIsKeptOnlyWithoutBundleIdentifier() throws {
        let directory = try makeTemporaryDirectory()
        let template = { (id: String, match: String) in
            Data(#"""
            {
              "id": "\#(id)",
              "name": "Name",
              "recipePrompt": null,
              "match": \#(match),
              "checks": [],
              "updatePageURL": null
            }
            """#.utf8)
        }
        try template(
            "with-bundle",
            #"{ "bundleIdentifier": "com.example.a", "appName": "Name", "officialHost": "example.com" }"#
        ).write(to: directory.appendingPathComponent("with-bundle.json"))
        try template(
            "name-only",
            #"{ "bundleIdentifier": null, "appName": "Name", "officialHost": "example.com" }"#
        ).write(to: directory.appendingPathComponent("name-only.json"))

        let report = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [directory],
            userDirectoryURL: try makeTemporaryDirectory()
        ).loadReport()

        let byID = Dictionary(uniqueKeysWithValues: report.recipes.map { ($0.id, $0) })
        XCTAssertEqual(report.failures, [])
        XCTAssertEqual(byID["with-bundle"]?.match, UpdateRecipe.Match(bundleIdentifier: "com.example.a", appName: nil))
        XCTAssertEqual(byID["name-only"]?.match, UpdateRecipe.Match(bundleIdentifier: nil, appName: "Name"))
    }

    func testV1DownloadRulesConvertToPackageURLAndHTMLDownload() throws {
        let directory = try makeTemporaryDirectory()
        try Data(#"""
        {
          "id": "com.example.fixed",
          "name": "Fixed",
          "recipePrompt": null,
          "match": { "bundleIdentifier": "com.example.fixed", "appName": null, "officialHost": null },
          "checks": [
            { "url": "https://example.com/v", "extract": { "type": "regex", "pattern": "v([0-9.]+)", "versionGroup": 1 } }
          ],
          "updatePageURL": null,
          "download": { "url": "https://example.com/Fixed.dmg", "sourceURL": null, "pattern": null, "urlGroup": null }
        }
        """#.utf8).write(to: directory.appendingPathComponent("fixed.json"))
        try Data(#"""
        {
          "id": "com.example.templated",
          "name": "Templated",
          "recipePrompt": null,
          "match": { "bundleIdentifier": "com.example.templated", "appName": null, "officialHost": null },
          "checks": [
            { "url": "https://example.com/v", "extract": { "type": "regex", "pattern": "v([0-9.]+)", "versionGroup": 1 } }
          ],
          "updatePageURL": null,
          "download": {
            "url": null,
            "sourceURL": null,
            "sourceURLTemplate": "https://example.com/{version}/",
            "pattern": "href=\"([^\"]+\\.dmg)\"",
            "urlGroup": 1
          }
        }
        """#.utf8).write(to: directory.appendingPathComponent("templated.json"))

        let report = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [directory],
            userDirectoryURL: try makeTemporaryDirectory()
        ).loadReport()

        let byID = Dictionary(uniqueKeysWithValues: report.recipes.map { ($0.id, $0) })
        XCTAssertEqual(report.failures, [])
        XCTAssertEqual(byID["com.example.fixed"]?.packageURL, ArchString("https://example.com/Fixed.dmg"))
        guard case let .html(_, _, fixedDownload)? = byID["com.example.fixed"]?.source else {
            return XCTFail("v1 Recipe 应转换为 html 来源")
        }
        XCTAssertNil(fixedDownload)

        XCTAssertNil(byID["com.example.templated"]?.packageURL)
        guard case let .html(_, _, templatedDownload)? = byID["com.example.templated"]?.source else {
            return XCTFail("v1 Recipe 应转换为 html 来源")
        }
        XCTAssertEqual(
            templatedDownload,
            UpdateRecipe.HTMLDownload(
                url: "https://example.com/{version}/",
                pattern: ArchString(#"href="([^"]+\.dmg)""#)
            )
        )
    }

    func testV1RecipeWithUnsupportedVersionGroupIsReportedAsFailure() throws {
        let directory = try makeTemporaryDirectory()
        try Data(#"""
        {
          "id": "com.example.group",
          "name": "Group",
          "recipePrompt": null,
          "match": { "bundleIdentifier": "com.example.group", "appName": null, "officialHost": null },
          "checks": [
            { "url": "https://example.com/v", "extract": { "type": "regex", "pattern": "(a)(b)", "versionGroup": 2 } }
          ],
          "updatePageURL": null
        }
        """#.utf8).write(to: directory.appendingPathComponent("group.json"))

        let report = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [directory],
            userDirectoryURL: try makeTemporaryDirectory()
        ).loadReport()

        XCTAssertEqual(report.recipes, [])
        XCTAssertEqual(report.failures.map(\.fileURL.lastPathComponent), ["group.json"])
    }

    // MARK: - 用户规则覆盖内置规则

    func testUserRecipeOverridesBuiltInOfSameID() throws {
        let builtInDirectory = try makeTemporaryDirectory()
        let userDirectory = try makeTemporaryDirectory()
        try write(
            makeRecipe(id: "com.example.app", name: "App", revision: 2),
            named: "app.json",
            to: builtInDirectory
        )
        let override = makeRecipe(
            id: "com.example.app",
            name: "App",
            revision: 1,
            baseRevision: nil,
            source: .heuristic(url: URL(string: "https://example.com/mine")!, detector: nil)
        )
        try write(override, named: "app.json", to: userDirectory)

        let report = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [builtInDirectory],
            userDirectoryURL: userDirectory
        ).loadReport()

        XCTAssertEqual(report.recipes, [override])
        XCTAssertEqual(report.userRecipeIDs, ["com.example.app"])
        XCTAssertEqual(report.staleOverrides, [])
    }

    func testStaleUserOverrideIsIgnoredAndReported() throws {
        let builtInDirectory = try makeTemporaryDirectory()
        let userDirectory = try makeTemporaryDirectory()
        let builtIn = makeRecipe(id: "com.example.app", name: "App", revision: 3)
        try write(builtIn, named: "app.json", to: builtInDirectory)
        try write(
            makeRecipe(
                id: "com.example.app",
                name: "App",
                revision: 1,
                baseRevision: 2,
                source: .heuristic(url: URL(string: "https://example.com/mine")!, detector: nil)
            ),
            named: "app.json",
            to: userDirectory
        )

        let report = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [builtInDirectory],
            userDirectoryURL: userDirectory
        ).loadReport()

        XCTAssertEqual(report.recipes, [builtIn])
        XCTAssertEqual(report.userRecipeIDs, [])
        XCTAssertEqual(report.staleOverrides, ["com.example.app"])
        XCTAssertEqual(report.failures, [])
    }

    func testOverrideBasedOnCurrentBuiltInRevisionWins() throws {
        let builtInDirectory = try makeTemporaryDirectory()
        let userDirectory = try makeTemporaryDirectory()
        try write(makeRecipe(id: "com.example.app", name: "App", revision: 3), named: "app.json", to: builtInDirectory)
        let override = makeRecipe(
            id: "com.example.app",
            name: "App",
            revision: 1,
            baseRevision: 3,
            source: .heuristic(url: URL(string: "https://example.com/mine")!, detector: nil)
        )
        try write(override, named: "app.json", to: userDirectory)

        let report = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [builtInDirectory],
            userDirectoryURL: userDirectory
        ).loadReport()

        XCTAssertEqual(report.recipes, [override])
        XCTAssertEqual(report.staleOverrides, [])
    }

    func testUserRecipeWithoutBaseRevisionIsNeverStale() throws {
        let builtInDirectory = try makeTemporaryDirectory()
        let userDirectory = try makeTemporaryDirectory()
        try write(makeRecipe(id: "com.example.app", name: "App", revision: 9), named: "app.json", to: builtInDirectory)
        let authored = makeRecipe(id: "com.example.app", name: "App", revision: 1, baseRevision: nil)
        try write(authored, named: "app.json", to: userDirectory)

        let report = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [builtInDirectory],
            userDirectoryURL: userDirectory
        ).loadReport()

        XCTAssertEqual(report.recipes, [authored])
        XCTAssertEqual(report.staleOverrides, [])
    }

    func testOverrideBasedOnV1BuiltInWithBaseRevisionZeroIsFresh() throws {
        let builtInDirectory = try makeTemporaryDirectory()
        let userDirectory = try makeTemporaryDirectory()
        try Data(#"""
        {
          "id": "com.example.v1",
          "name": "V1",
          "recipePrompt": null,
          "match": { "bundleIdentifier": "com.example.v1", "appName": null, "officialHost": null },
          "checks": [],
          "updatePageURL": null
        }
        """#.utf8).write(to: builtInDirectory.appendingPathComponent("v1.json"))
        let override = makeRecipe(id: "com.example.v1", name: "V1", revision: 1, baseRevision: 0)
        try write(override, named: "v1.json", to: userDirectory)

        let report = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [builtInDirectory],
            userDirectoryURL: userDirectory
        ).loadReport()

        XCTAssertEqual(report.recipes, [override])
        XCTAssertEqual(report.staleOverrides, [])
    }

    func testArchiveStaleOverridesRenamesFileAndKeepsBuiltInEffective() throws {
        let builtInDirectory = try makeTemporaryDirectory()
        let userDirectory = try makeTemporaryDirectory()
        let builtIn = makeRecipe(id: "com.example.app", name: "App", revision: 3)
        try write(builtIn, named: "app.json", to: builtInDirectory)
        let store = FileUpdateRecipeStore(
            builtInDirectoryURLs: [builtInDirectory],
            userDirectoryURL: userDirectory
        )
        try store.saveUserRecipe(makeRecipe(
            id: "com.example.app",
            name: "App",
            revision: 1,
            baseRevision: 2,
            source: .heuristic(url: URL(string: "https://example.com/mine")!, detector: nil)
        ))
        let userFile = userDirectory.appendingPathComponent(FileUpdateRecipeStore.fileName(forRecipeID: "com.example.app"))
        let archivedFile = userFile.appendingPathExtension("stale")

        let first = try store.loadReport()
        XCTAssertEqual(first.staleOverrides, ["com.example.app"])

        try store.archiveStaleOverrides(first)
        let second = try store.loadReport()

        XCTAssertEqual(second.staleOverrides, [])
        XCTAssertEqual(second.recipes, [builtIn])
        XCTAssertEqual(second.failures, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: archivedFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: userFile.path))
    }

    func testArchiveStaleOverridesLeavesFreshOverridesAlone() throws {
        let builtInDirectory = try makeTemporaryDirectory()
        let userDirectory = try makeTemporaryDirectory()
        try write(makeRecipe(id: "com.example.app", name: "App", revision: 3), named: "app.json", to: builtInDirectory)
        let store = FileUpdateRecipeStore(
            builtInDirectoryURLs: [builtInDirectory],
            userDirectoryURL: userDirectory
        )
        let fresh = makeRecipe(id: "com.example.app", name: "App", revision: 1, baseRevision: 3)
        try store.saveUserRecipe(fresh)

        try store.archiveStaleOverrides(try store.loadReport())

        XCTAssertEqual(try store.loadReport().recipes, [fresh])
    }

    // MARK: - 保存

    func testSaveUserRecipeRoundTripsEverySourceType() throws {
        let userDirectory = try makeTemporaryDirectory().appendingPathComponent("nested", isDirectory: true)
        let store = FileUpdateRecipeStore(builtInDirectoryURLs: [], userDirectoryURL: userDirectory)
        let sources: [UpdateRecipe.Source] = [
            .githubRelease(repo: "owner/name", tagPattern: "^release-(.+)$", asset: ArchString(perArchitecture: [
                "arm64": "arm64\\.dmg$",
                "default": "\\.dmg$",
            ])),
            .sparkle(feedURL: "https://example.com/appcast.xml", asset: nil),
            .electronUpdater(url: "https://example.com/latest-mac.yml", asset: "\\.dmg$"),
            .json(url: "https://example.com/latest.json", version: "data.version", versionPattern: "v(.+)", download: "data.url"),
            .homebrewCask(token: "ollama"),
            .redirect(url: "https://example.com/download/latest", versionPattern: nil),
            .html(
                checks: [UpdateRecipe.HTMLCheck(url: "https://example.com/dl", pattern: "App-([0-9.]+)\\.dmg")],
                select: .max,
                download: UpdateRecipe.HTMLDownload(url: nil, pattern: "(https://example\\.com/App-[0-9.]+\\.dmg)")
            ),
            .none(reason: .selfUpdatesOnly),
            .heuristic(url: URL(string: "https://example.com/page")!, detector: .webPage),
        ]
        let recipes = sources.enumerated().map { index, source in
            UpdateRecipe(
                id: "com.example.app\(index)",
                name: "App \(index)",
                revision: index + 1,
                baseRevision: index.isMultiple(of: 2) ? nil : index,
                notes: "说明 \(index)",
                match: UpdateRecipe.Match(
                    bundleIdentifier: "com.example.app\(index)",
                    appName: nil,
                    teamIdentifier: "TEAM\(index)"
                ),
                installedVersion: index.isMultiple(of: 2) ? .buildVersion : nil,
                source: source,
                packageURL: ArchString("https://example.com/{version}/App.dmg"),
                updatePageURL: URL(string: "https://example.com/page\(index)")
            )
        }

        for recipe in recipes {
            try store.saveUserRecipe(recipe)
        }
        let report = try store.loadReport()

        XCTAssertEqual(report.failures, [])
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: report.recipes.map { ($0.id, $0) }),
                       Dictionary(uniqueKeysWithValues: recipes.map { ($0.id, $0) }))
        XCTAssertEqual(report.userRecipeIDs, Set(recipes.map(\.id)))
    }

    func testSaveUserRecipeReplacesFileOfSameID() throws {
        let userDirectory = try makeTemporaryDirectory()
        let store = FileUpdateRecipeStore(builtInDirectoryURLs: [], userDirectoryURL: userDirectory)
        try store.saveUserRecipe(makeRecipe(id: "com.example.app", name: "Old"))
        let replacement = makeRecipe(id: "com.example.app", name: "New", revision: 2)

        try store.saveUserRecipe(replacement)

        XCTAssertEqual(try store.loadReport().recipes, [replacement])
    }

    func testSavedRecipeFileDeclaresEveryTopLevelKey() throws {
        let userDirectory = try makeTemporaryDirectory()
        let store = FileUpdateRecipeStore(builtInDirectoryURLs: [], userDirectoryURL: userDirectory)
        try store.saveUserRecipe(makeRecipe(id: "com.example.app", name: "App"))

        let data = try Data(contentsOf: userDirectory.appendingPathComponent(
            FileUpdateRecipeStore.fileName(forRecipeID: "com.example.app")
        ))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(
            Set(object.keys),
            [
                "schemaVersion", "id", "name", "revision", "baseRevision", "notes", "match",
                "installedVersion", "source", "packageURL", "updatePageURL",
            ]
        )
        XCTAssertEqual(object["schemaVersion"] as? Int, 2)
    }

    func testFileNameSanitizesRecipeID() {
        XCTAssertEqual(FileUpdateRecipeStore.fileName(forRecipeID: "com.example/App name"), "com.example-App-name.json")
    }

    // MARK: - 缓存

    func testCachedStoreReadsOnceAndInvalidatesAfterSave() throws {
        let base = CountingRecipeStore()
        let store = CachedUpdateRecipeStore(base: base)

        _ = try store.loadReport()
        _ = try store.loadReport()
        XCTAssertEqual(base.loadCount, 1)

        try store.saveUserRecipe(makeRecipe(id: "com.example.app", name: "App"))
        _ = try store.loadReport()

        XCTAssertEqual(base.loadCount, 2)
        XCTAssertEqual(base.savedIDs, ["com.example.app"])
    }

    // MARK: - Helpers

    private func makeRecipe(
        id: String,
        name: String,
        revision: Int = 1,
        baseRevision: Int? = nil,
        source: UpdateRecipe.Source = .none(reason: .noPublicChannel)
    ) -> UpdateRecipe {
        UpdateRecipe(
            id: id,
            name: name,
            revision: revision,
            baseRevision: baseRevision,
            match: UpdateRecipe.Match(bundleIdentifier: id),
            source: source
        )
    }

    private func write(_ recipe: UpdateRecipe, named fileName: String, to directory: URL) throws {
        try JSONEncoder().encode(recipe).write(to: directory.appendingPathComponent(fileName))
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}

private final class CountingRecipeStore: UpdateRecipeStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var loads = 0
    private var saved: [String] = []

    var loadCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return loads
    }

    var savedIDs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return saved
    }

    func loadReport() throws -> RecipeLoadReport {
        lock.lock()
        loads += 1
        lock.unlock()
        return RecipeLoadReport()
    }

    func saveUserRecipe(_ recipe: UpdateRecipe) throws {
        lock.lock()
        saved.append(recipe.id)
        lock.unlock()
    }
}
