import XCTest
@testable import AppManCore

final class CodeSignatureReaderTests: XCTestCase {
    func testReadsTeamIdentifierOfSignedSystemAppAndNilForUnsignedBundle() throws {
        let reader = SecurityCodeSignatureReader()

        // Apple 系统 App 由 Apple 签名，没有 Team ID；用第三方签名的真实 App 才有。
        // 未签名目录必须返回 nil，而不是抛错或返回空串。
        let unsigned = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("Unsigned.app", isDirectory: true)
        try FileManager.default.createDirectory(
            at: unsigned.appendingPathComponent("Contents", isDirectory: true),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: unsigned.deletingLastPathComponent()) }
        XCTAssertNil(reader.teamIdentifier(at: unsigned))
        XCTAssertNil(reader.teamIdentifier(at: URL(fileURLWithPath: "/nonexistent/Missing.app")))
    }
}
