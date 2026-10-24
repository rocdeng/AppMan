import XCTest
@testable import AppManCore

final class AppRecordCacheTests: XCTestCase {
    func testLoadsEmptyArrayWhenCacheDoesNotExist() throws {
        let cache = AppRecordCache(cacheURL: temporaryCacheURL())

        let apps = try cache.load()

        XCTAssertEqual(apps, [])
    }

    func testSavesAndLoadsAppRecords() throws {
        let cacheURL = temporaryCacheURL()
        let cache = AppRecordCache(cacheURL: cacheURL)
        let apps = [
            AppRecord(
                id: "com.example.test",
                name: "Test",
                bundleIdentifier: "com.example.test",
                shortVersion: "1.0",
                buildVersion: "100",
                path: URL(fileURLWithPath: "/Applications/Test.app"),
                sizeBytes: 123,
                installSource: .homebrewCask(token: "test"),
                updateStatus: .updateAvailable(installedVersion: "1.0", latestVersion: "1.1")
            )
        ]

        try cache.save(apps)
        let loadedApps = try cache.load()

        XCTAssertEqual(loadedApps, apps)
    }

    func testLoadsCurrentSchemaCacheWithoutDirectDownloadFlag() throws {
        let cacheURL = temporaryCacheURL()
        try FileManager.default.createDirectory(
            at: cacheURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let json = """
        {
          "apps" : [
            {
              "buildVersion" : "100",
              "bundleIdentifier" : "com.example.test",
              "id" : "com.example.test",
              "installSource" : {
                "homebrewCask" : {
                  "token" : "test"
                }
              },
              "name" : "Test",
              "path" : "/Applications/Test.app",
              "shortVersion" : "1.0",
              "sizeBytes" : 123,
              "updateStatus" : {
                "notChecked" : {
                }
              },
              "updateURL" : "https://example.com/download"
            }
          ],
          "schemaVersion" : 2
        }
        """
        try Data(json.utf8).write(to: cacheURL)
        let cache = AppRecordCache(cacheURL: cacheURL)

        let apps = try cache.load()

        XCTAssertEqual(apps.count, 1)
        XCTAssertFalse(apps[0].updateURLIsDirectDownload)
    }

    func testIgnoresLegacyArrayCache() throws {
        let cacheURL = temporaryCacheURL()
        try FileManager.default.createDirectory(
            at: cacheURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let legacyData = try JSONEncoder().encode([
            AppRecord(
                id: "com.example.legacy",
                name: "Legacy",
                bundleIdentifier: "com.example.legacy",
                shortVersion: nil,
                buildVersion: nil,
                path: URL(fileURLWithPath: "/Applications/Legacy.app"),
                sizeBytes: 0
            )
        ])
        try legacyData.write(to: cacheURL)
        let cache = AppRecordCache(cacheURL: cacheURL)

        let apps = try cache.load()

        XCTAssertEqual(apps, [])
    }

    func testLoadSkipsUndecodableRecordsInsteadOfDroppingEntireCache() throws {
        let cacheURL = temporaryCacheURL()
        try FileManager.default.createDirectory(
            at: cacheURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let good = AppRecord(
            id: "com.example.good",
            name: "Good",
            bundleIdentifier: "com.example.good",
            shortVersion: "1.0",
            buildVersion: "1",
            path: URL(fileURLWithPath: "/Applications/Good.app"),
            sizeBytes: 1,
            updateStatus: .updateAvailable(installedVersion: "1.0", latestVersion: "2.0")
        )
        let goodJSON = String(data: try JSONEncoder().encode(good), encoding: .utf8)!
        let json = """
        {
          "schemaVersion" : 2,
          "apps" : [ {}, \(goodJSON) ]
        }
        """
        try json.write(to: cacheURL, atomically: true, encoding: .utf8)

        let loaded = try AppRecordCache(cacheURL: cacheURL).load()

        XCTAssertEqual(loaded, [good])
    }

    private func temporaryCacheURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("apps-cache.json")
    }
}
