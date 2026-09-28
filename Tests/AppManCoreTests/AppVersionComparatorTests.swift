import XCTest
@testable import AppManCore

final class AppVersionComparatorTests: XCTestCase {
    func testIgnoresBuildSuffixWhenComparingVersions() {
        XCTAssertFalse(AppVersionComparator.isLatestVersion("4.42.0", newerThan: "4.42.0 (625)"))
        XCTAssertFalse(AppVersionComparator.isLatestVersion("4.42.0 (700)", newerThan: "4.42.0 (625)"))
        XCTAssertTrue(AppVersionComparator.isLatestVersion("4.43.0", newerThan: "4.42.0 (625)"))
    }
}
