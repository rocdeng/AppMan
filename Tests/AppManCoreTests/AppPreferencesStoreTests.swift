import XCTest
@testable import AppManCore

final class AppPreferencesStoreTests: XCTestCase {
    func testLoadsDefaultPreferencesWhenFileDoesNotExist() throws {
        let store = AppPreferencesStore(storeURL: temporaryURL())

        XCTAssertEqual(try store.load(), AppPreferences())
    }

    func testDefaultsToSevenDayAutoScanWithoutLastScan() {
        let preferences = AppPreferences()

        XCTAssertEqual(preferences.autoScanIntervalDays, 7)
        XCTAssertNil(preferences.lastFullScanAt)
    }

    func testSavesAndLoadsPreferences() throws {
        let url = temporaryURL()
        let store = AppPreferencesStore(storeURL: url)
        let lastScan = Date(timeIntervalSince1970: 1_800_000_000)

        try store.save(AppPreferences(
            autoScanIntervalDays: 3,
            lastFullScanAt: lastScan,
            tinyFishAPIKey: "sk-test"
        ))

        XCTAssertEqual(
            try store.load(),
            AppPreferences(autoScanIntervalDays: 3, lastFullScanAt: lastScan, tinyFishAPIKey: "sk-test")
        )
    }

    func testMigratesLegacyAutoCheckFlagToOneDay() throws {
        let url = temporaryURL()
        try writeJSON(#"{"automaticallyChecksUpdatesOnLaunch":true,"tinyFishAPIKey":"k"}"#, to: url)

        let preferences = try AppPreferencesStore(storeURL: url).load()

        XCTAssertEqual(preferences.autoScanIntervalDays, 1)
        XCTAssertEqual(preferences.tinyFishAPIKey, "k")
    }

    func testLegacyDisabledFlagUsesDefaultSevenDays() throws {
        let url = temporaryURL()
        try writeJSON(#"{"automaticallyChecksUpdatesOnLaunch":false,"tinyFishAPIKey":""}"#, to: url)

        XCTAssertEqual(try AppPreferencesStore(storeURL: url).load().autoScanIntervalDays, 7)
    }

    func testNewFieldTakesPrecedenceOverLegacyFlag() throws {
        let url = temporaryURL()
        try writeJSON(
            #"{"automaticallyChecksUpdatesOnLaunch":true,"autoScanIntervalDays":0,"tinyFishAPIKey":""}"#,
            to: url
        )

        XCTAssertEqual(try AppPreferencesStore(storeURL: url).load().autoScanIntervalDays, 0)
    }

    func testNegativeIntervalIsClampedToZero() {
        XCTAssertEqual(AppPreferences(autoScanIntervalDays: -5).autoScanIntervalDays, 0)
    }

    func testDoesNotScanWhenIntervalIsZero() {
        let preferences = AppPreferences(autoScanIntervalDays: 0, lastFullScanAt: nil)

        XCTAssertFalse(preferences.isAutoScanDue(now: Date()))
    }

    func testScansImmediatelyWhenNeverScanned() {
        let preferences = AppPreferences(autoScanIntervalDays: 7, lastFullScanAt: nil)

        XCTAssertTrue(preferences.isAutoScanDue(now: Date()))
    }

    func testScansWhenIntervalHasElapsed() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let eightDaysAgo = now.addingTimeInterval(-8 * 86_400)
        let preferences = AppPreferences(autoScanIntervalDays: 7, lastFullScanAt: eightDaysAgo)

        XCTAssertTrue(preferences.isAutoScanDue(now: now))
    }

    func testDoesNotScanBeforeIntervalElapses() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let sixDaysAgo = now.addingTimeInterval(-6 * 86_400)
        let preferences = AppPreferences(autoScanIntervalDays: 7, lastFullScanAt: sixDaysAgo)

        XCTAssertFalse(preferences.isAutoScanDue(now: now))
    }

    func testScansExactlyAtIntervalBoundary() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let sevenDaysAgo = now.addingTimeInterval(-7 * 86_400)
        let preferences = AppPreferences(autoScanIntervalDays: 7, lastFullScanAt: sevenDaysAgo)

        XCTAssertTrue(preferences.isAutoScanDue(now: now))
    }

    func testScansWhenClockWentBackward() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let future = now.addingTimeInterval(3 * 86_400)
        let preferences = AppPreferences(autoScanIntervalDays: 7, lastFullScanAt: future)

        XCTAssertTrue(preferences.isAutoScanDue(now: now))
    }

    private func writeJSON(_ json: String, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try json.write(to: url, atomically: true, encoding: .utf8)
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("preferences.json")
    }
}
