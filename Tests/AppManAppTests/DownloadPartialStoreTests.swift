import XCTest
@testable import AppManApp

final class DownloadPartialStoreTests: XCTestCase {
    private var baseURL: URL!
    private let fileManager = FileManager.default

    override func setUpWithError() throws {
        baseURL = fileManager.temporaryDirectory
            .appendingPathComponent("AppManPartialTests-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: baseURL, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fileManager.removeItem(at: baseURL)
    }

    private func makeStore(
        totalBytes: Int64 = 10,
        urlString: String = "https://example.com/a.zip",
        etag: String? = "v1"
    ) -> DownloadPartialStore {
        DownloadPartialStore(
            baseDirectory: baseURL,
            url: URL(string: urlString)!,
            totalBytes: totalBytes,
            etag: etag,
            lastModified: nil,
            fileManager: fileManager
        )
    }

    func testStoreStartsEmpty() throws {
        let store = makeStore()
        try store.prepare()

        XCTAssertEqual(store.partLength(index: 0), 0)
        XCTAssertEqual(store.partLength(index: 4), 0)
        XCTAssertEqual(store.existingBytes(partCount: 5), 0)
    }

    func testAppendedBytesSurviveNewStoreInstance() throws {
        let first = makeStore()
        try first.prepare()
        try first.append(Data(repeating: 0xAA, count: 4), toPart: 1)

        // 模拟 App 重启：同一 URL 重新构造 store。
        let second = makeStore()
        try second.prepare()

        XCTAssertEqual(second.partLength(index: 1), 4)
        XCTAssertEqual(second.existingBytes(partCount: 5), 4)
    }

    func testPrepareResetsPartialDataWhenETagChanges() throws {
        let first = makeStore(etag: "v1")
        try first.prepare()
        try first.append(Data(repeating: 0xAA, count: 6), toPart: 0)

        let second = makeStore(etag: "v2")
        try second.prepare()

        XCTAssertEqual(second.partLength(index: 0), 0)
    }

    func testPrepareResetsPartialDataWhenTotalSizeChanges() throws {
        let first = makeStore(totalBytes: 10)
        try first.prepare()
        try first.append(Data(repeating: 0xAA, count: 6), toPart: 0)

        let second = makeStore(totalBytes: 20)
        try second.prepare()

        XCTAssertEqual(second.partLength(index: 0), 0)
    }

    func testPrepareResetsPartialDataWhenMetadataIsCorrupted() throws {
        let store = makeStore()
        try store.prepare()
        try store.append(Data(repeating: 0xAA, count: 6), toPart: 0)
        try Data("not json".utf8).write(
            to: store.directoryURL.appendingPathComponent("metadata.json")
        )

        let reopened = makeStore()
        try reopened.prepare()

        XCTAssertEqual(reopened.partLength(index: 0), 0)
    }

    func testDifferentURLsUseDifferentStores() throws {
        let first = makeStore(urlString: "https://example.com/a.zip")
        let second = makeStore(urlString: "https://example.com/b.zip")
        try first.prepare()
        try second.prepare()
        try first.append(Data(repeating: 0xAA, count: 3), toPart: 0)

        XCTAssertNotEqual(first.directoryURL, second.directoryURL)
        XCTAssertEqual(second.partLength(index: 0), 0)
    }

    func testMergedDataJoinsPartsInIndexOrder() throws {
        let store = makeStore(totalBytes: 6)
        try store.prepare()
        try store.append(Data([0, 1]), toPart: 0)
        try store.append(Data([2, 3]), toPart: 1)
        try store.append(Data([4, 5]), toPart: 2)

        XCTAssertEqual(
            try store.mergedData(partCount: 3, expectedTotalBytes: 6),
            Data([0, 1, 2, 3, 4, 5])
        )
    }

    func testMergedDataThrowsWhenPartsAreIncomplete() throws {
        let store = makeStore(totalBytes: 6)
        try store.prepare()
        try store.append(Data([0, 1]), toPart: 0)
        try store.append(Data([2, 3]), toPart: 1)

        XCTAssertThrowsError(
            try store.mergedData(partCount: 3, expectedTotalBytes: 6)
        )
    }

    func testRemoveAllDeletesStoreDirectory() throws {
        let store = makeStore()
        try store.prepare()
        try store.append(Data(repeating: 0xAA, count: 3), toPart: 0)

        store.removeAll()

        XCTAssertFalse(fileManager.fileExists(atPath: store.directoryURL.path))
    }

    func testMergeToFileJoinsPartsInIndexOrder() throws {
        let store = makeStore(totalBytes: 6)
        try store.prepare()
        try store.append(Data([0, 1]), toPart: 0)
        try store.append(Data([2, 3]), toPart: 1)
        try store.append(Data([4, 5]), toPart: 2)

        let destinationURL = baseURL.appendingPathComponent("merged.zip")
        try store.mergeToFile(partCount: 3, expectedTotalBytes: 6, destinationURL: destinationURL)

        XCTAssertEqual(try Data(contentsOf: destinationURL), Data([0, 1, 2, 3, 4, 5]))
    }

    func testBufferedPartWriterFlushesAcrossThreshold() throws {
        let store = makeStore(totalBytes: 600_000)
        try store.prepare()
        let writer = try store.makeWriter(index: 0)
        let chunk = Data(repeating: 0x5A, count: 100_000)
        for _ in 0..<6 {
            XCTAssertTrue(writer.append(chunk))
        }
        try writer.close()

        XCTAssertEqual(store.partLength(index: 0), 600_000)
    }
}

final class DownloadResumeRangeTests: XCTestCase {
    func testRemainingRangeStartsAtDownloadedOffset() {
        let range = DownloadByteRange(lowerBound: 100, upperBound: 199)

        XCTAssertEqual(
            range.remaining(afterDownloaded: 40),
            DownloadByteRange(lowerBound: 140, upperBound: 199)
        )
    }

    func testRemainingRangeIsNilWhenAlreadyComplete() {
        let range = DownloadByteRange(lowerBound: 100, upperBound: 199)

        XCTAssertNil(range.remaining(afterDownloaded: 100))
    }

    func testRemainingRangeRestartsWhenDownloadedExceedsExpected() {
        let range = DownloadByteRange(lowerBound: 100, upperBound: 199)

        XCTAssertEqual(
            range.remaining(afterDownloaded: 120),
            range
        )
    }

    func testRemainingRangeTreatsNegativeOffsetAsStart() {
        let range = DownloadByteRange(lowerBound: 50, upperBound: 99)

        XCTAssertEqual(
            range.remaining(afterDownloaded: -10),
            range
        )
    }
}
