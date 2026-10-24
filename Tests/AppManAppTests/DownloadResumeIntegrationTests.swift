import CryptoKit
import XCTest
@testable import AppManApp

private let integrationFileSize = 2 * 1024 * 1024

private func integrationFileData() -> Data {
    Data((0..<integrationFileSize).map { UInt8(($0 * 7 + 3) % 256) })
}

private final class RangeTestServer {
    private let process = Process()
    let port: Int
    let logURL: URL

    static var isAvailable: Bool {
        Bundle.module.url(forResource: "range_server", withExtension: "py", subdirectory: "Fixtures") != nil
            && FileManager.default.isExecutableFile(atPath: "/usr/bin/env")
    }

    init(drops: Int) throws {
        logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("appman-range-log-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        guard let scriptURL = Bundle.module.url(
            forResource: "range_server",
            withExtension: "py",
            subdirectory: "Fixtures"
        ) else {
            throw NSError(domain: "RangeTestServer", code: 2)
        }
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", scriptURL.path, logURL.path, String(drops)]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()

        var output = Data()
        while let line = try pipe.fileHandleForReading.read(upToCount: 1), !line.isEmpty {
            if line == Data([0x0A]) {
                break
            }
            output.append(line)
        }
        let text = String(data: output, encoding: .utf8) ?? ""
        guard let port = Int(text.split(separator: " ").last ?? "") else {
            throw NSError(domain: "RangeTestServer", code: 1)
        }
        self.port = port
    }

    func stop() {
        process.terminate()
        process.waitUntilExit()
    }

    var requests: [String] {
        (try? String(contentsOf: logURL, encoding: .utf8))?
            .split(separator: "\n")
            .map(String.init) ?? []
    }
}

final class DownloadResumeIntegrationTests: XCTestCase {
    func testCancelledDownloadResumesFromPartialFiles() async throws {
        try XCTSkipUnless(RangeTestServer.isAvailable, "需要 python3 才能启动测试服务器")
        let server = try RangeTestServer(drops: 0)
        defer { server.stop() }
        let baseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppManResume-\(UUID().uuidString)", isDirectory: true)
        let url = URL(string: "http://127.0.0.1:\(server.port)/file.bin")!

        let task = Task {
            try await streamDownloadData(from: url, partialBaseDirectory: baseDirectory) { _ in }
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("下载应被取消")
        } catch {}

        let partialBytes = try partialFileBytes(in: baseDirectory)
        XCTAssertGreaterThan(partialBytes, 0, "取消后应保留已下载的分片")

        let data = try await streamDownloadData(from: url, partialBaseDirectory: baseDirectory) { _ in }
        XCTAssertEqual(SHA256.hash(data: data), SHA256.hash(data: integrationFileData()))
        XCTAssertEqual(try partialFileBytes(in: baseDirectory), 0, "完成后应清理临时分片")

        let resumedRequests = server.requests.filter { request in
            guard let match = request.range(
                of: #"bytes=(\d+)-"#,
                options: .regularExpression
            ) else {
                return false
            }
            let text = String(request[match])
            let start = Int(text.dropFirst("bytes=".count).dropLast()) ?? 0
            return start > 0 && ![419_430, 838_860, 1_258_291, 1_677_721].contains(start)
        }
        XCTAssertFalse(resumedRequests.isEmpty, "重试时应从已下载偏移续传")
    }

    func testDroppedConnectionsAreRetriedAndResumed() async throws {
        try XCTSkipUnless(RangeTestServer.isAvailable, "需要 python3 才能启动测试服务器")
        let server = try RangeTestServer(drops: 3)
        defer { server.stop() }
        let baseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppManResume-\(UUID().uuidString)", isDirectory: true)
        let url = URL(string: "http://127.0.0.1:\(server.port)/file.bin")!

        let data = try await streamDownloadData(from: url, partialBaseDirectory: baseDirectory) { _ in }

        XCTAssertEqual(SHA256.hash(data: data), SHA256.hash(data: integrationFileData()))
        XCTAssertTrue(server.requests.contains { $0.hasPrefix("DROPPED") })
        XCTAssertEqual(try partialFileBytes(in: baseDirectory), 0)
    }

    private func partialFileBytes(in baseDirectory: URL) throws -> Int64 {
        guard FileManager.default.fileExists(atPath: baseDirectory.path) else {
            return 0
        }
        let enumerator = FileManager.default.enumerator(
            at: baseDirectory,
            includingPropertiesForKeys: [.fileSizeKey]
        )
        var total: Int64 = 0
        while let url = enumerator?.nextObject() as? URL {
            guard url.lastPathComponent.hasPrefix("part-") else {
                continue
            }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(size)
        }
        return total
    }
}
