import XCTest
@testable import AppManApp

final class AppVersionInfoTests: XCTestCase {
    func testReadsVersionBuildAndCopyrightFromInfoDictionary() {
        let info = AppVersionInfo(infoDictionary: [
            "CFBundleName": "AppMan",
            "CFBundleShortVersionString": "1.0.19",
            "CFBundleVersion": "20261106131415",
            "NSHumanReadableCopyright": "作者：测试"
        ])

        XCTAssertEqual(info.name, "AppMan")
        XCTAssertEqual(info.versionText, "版本 1.0.19（20261106131415）")
        XCTAssertEqual(info.copyright, "作者：测试")
    }

    func testPrefersDisplayNameOverBundleName() {
        let info = AppVersionInfo(infoDictionary: [
            "CFBundleDisplayName": "应用管家",
            "CFBundleName": "AppMan"
        ])

        XCTAssertEqual(info.name, "应用管家")
    }

    func testOmitsBuildWhenMissingOrSameAsVersion() {
        XCTAssertEqual(
            AppVersionInfo(infoDictionary: ["CFBundleShortVersionString": "2.0"]).versionText,
            "版本 2.0"
        )
        XCTAssertEqual(
            AppVersionInfo(infoDictionary: [
                "CFBundleShortVersionString": "2.0",
                "CFBundleVersion": "2.0"
            ]).versionText,
            "版本 2.0"
        )
    }

    func testFallsBackWhenInfoDictionaryIsUnavailable() {
        let info = AppVersionInfo(infoDictionary: nil)

        XCTAssertEqual(info.name, "AppMan")
        XCTAssertEqual(info.versionText, "版本 未知")
        XCTAssertNil(info.copyright)
    }
}
