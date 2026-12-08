import XCTest
@testable import AppManCore

final class UpdateRecipeValidationServiceTests: XCTestCase {
    func testValidationReturnsLatestVersionAndValidatedPackage() throws {
        let checkURL = URL(string: "https://example.com/releases")!
        let packageURL = URL(string: "https://example.com/App-2.0-arm64.dmg")!
        let recipe = makeRecipe(checkURL: checkURL, packageURL: packageURL)
        let service = UpdateRecipeValidationService(
            recipeStore: StubRecipeStore(recipes: [recipe]),
            fetchData: { url in
                XCTAssertEqual(url, checkURL)
                return Data("Latest version 2.0".utf8)
            },
            probeDownload: { url in
                XCTAssertEqual(url, packageURL)
                return "HTTP 200，大小 12 MB"
            }
        )

        let app = makeApp()
        XCTAssertEqual(try service.matchingRecipe(for: app), recipe)

        let result = try service.validate(app: app, recipe: recipe)
        XCTAssertEqual(result.latestVersion, "2.0")
        XCTAssertEqual(result.packageURL, packageURL)
        XCTAssertTrue(result.downloadIsValid)
        XCTAssertEqual(result.downloadValidationMessage, "HTTP 200，大小 12 MB")
    }

    func testValidationReportsMissingPackageURL() throws {
        let recipe = makeRecipe(checkURL: URL(string: "https://example.com/releases")!, packageURL: nil)
        let service = UpdateRecipeValidationService(
            recipeStore: StubRecipeStore(recipes: [recipe]),
            fetchData: { _ in Data("Latest version 2.0".utf8) },
            probeDownload: { _ in XCTFail("不应校验不存在的安装包"); return "" }
        )

        let result = try service.validate(app: makeApp(), recipe: recipe)
        XCTAssertEqual(result.latestVersion, "2.0")
        XCTAssertNil(result.packageURL)
        XCTAssertFalse(result.downloadIsValid)
    }

    func testValidationProbesExtensionlessRedirectDownload() throws {
        let downloadURL = URL(string: "https://example.com/latest/stable")!
        let recipe = makeRecipe(checkURL: URL(string: "https://example.com/releases")!, packageURL: downloadURL)
        let service = UpdateRecipeValidationService(
            recipeStore: StubRecipeStore(recipes: [recipe]),
            fetchData: { _ in Data("Latest version 2.0".utf8) },
            probeDownload: { url in
                XCTAssertEqual(url, downloadURL)
                return "HTTP 200，已跟随重定向"
            }
        )

        let result = try service.validate(app: makeApp(), recipe: recipe)
        XCTAssertTrue(result.downloadIsValid)
        XCTAssertEqual(result.packageURL, downloadURL)
    }

    func testValidationReportsFailedDownloadProbe() throws {
        let packageURL = URL(string: "https://example.com/App-2.0.dmg")!
        let recipe = makeRecipe(checkURL: URL(string: "https://example.com/releases")!, packageURL: packageURL)
        let service = UpdateRecipeValidationService(
            recipeStore: StubRecipeStore(recipes: [recipe]),
            fetchData: { _ in Data("Latest version 2.0".utf8) },
            probeDownload: { _ in throw URLError(.fileDoesNotExist) }
        )

        let result = try service.validate(app: makeApp(), recipe: recipe)

        XCTAssertEqual(result.latestVersion, "2.0")
        XCTAssertEqual(result.packageURL, packageURL)
        XCTAssertFalse(result.downloadIsValid)
    }

    func testValidationRejectsPackageForOtherArchitectureWithoutProbing() throws {
        let otherArchitecturePackage: String
        switch PackageTargetArchitecture.current {
        case .appleSilicon:
            otherArchitecturePackage = "https://example.com/App-2.0-x86_64.dmg"
        case .intel:
            otherArchitecturePackage = "https://example.com/App-2.0-arm64.dmg"
        }
        let recipe = makeRecipe(
            checkURL: URL(string: "https://example.com/releases")!,
            packageURL: URL(string: otherArchitecturePackage)!
        )
        let service = UpdateRecipeValidationService(
            recipeStore: StubRecipeStore(recipes: [recipe]),
            fetchData: { _ in Data("Latest version 2.0".utf8) },
            probeDownload: { _ in XCTFail("架构不匹配的安装包不应探测"); return "" }
        )

        let result = try service.validate(app: makeApp(), recipe: recipe)

        XCTAssertEqual(result.latestVersion, "2.0")
        XCTAssertFalse(result.downloadIsValid)
    }

    func testValidationReportsFetchFailureWithoutVersion() throws {
        let recipe = makeRecipe(checkURL: URL(string: "https://example.com/releases")!, packageURL: nil)
        let service = UpdateRecipeValidationService(
            recipeStore: StubRecipeStore(recipes: [recipe]),
            fetchData: { _ in throw URLError(.timedOut) },
            probeDownload: { _ in XCTFail("取不到版本时不应探测"); return "" }
        )

        let result = try service.validate(app: makeApp(), recipe: recipe)

        XCTAssertNil(result.latestVersion)
        XCTAssertNil(result.packageURL)
        XCTAssertFalse(result.downloadIsValid)
    }

    func testValidationReportsPageWithoutVersionMatch() throws {
        let recipe = makeRecipe(checkURL: URL(string: "https://example.com/releases")!, packageURL: nil)
        let service = UpdateRecipeValidationService(
            recipeStore: StubRecipeStore(recipes: [recipe]),
            fetchData: { _ in Data("no version here".utf8) },
            probeDownload: { _ in XCTFail("取不到版本时不应探测"); return "" }
        )

        let result = try service.validate(app: makeApp(), recipe: recipe)

        XCTAssertNil(result.latestVersion)
        XCTAssertFalse(result.downloadIsValid)
    }

    func testValidationOfNoneSourceNeverFetchesOrProbes() throws {
        let recipe = UpdateRecipe(
            id: "com.example.App",
            name: "App",
            match: UpdateRecipe.Match(bundleIdentifier: "com.example.App"),
            source: .none(reason: .noPublicChannel)
        )
        let service = UpdateRecipeValidationService(
            recipeStore: StubRecipeStore(recipes: [recipe]),
            fetchData: { url in XCTFail("none 来源不应抓取：\(url)"); return Data() },
            probeDownload: { _ in XCTFail("none 来源不应探测"); return "" }
        )

        let result = try service.validate(app: makeApp(), recipe: recipe)

        XCTAssertNil(result.latestVersion)
        XCTAssertNil(result.packageURL)
        XCTAssertFalse(result.downloadIsValid)
    }

    func testMatchingRecipeReturnsNilWhenNothingMatches() throws {
        let recipe = makeRecipe(checkURL: URL(string: "https://example.com/releases")!, packageURL: nil)
        let service = UpdateRecipeValidationService(
            recipeStore: StubRecipeStore(recipes: [recipe]),
            fetchData: { _ in Data() },
            probeDownload: { _ in "" }
        )
        let otherApp = AppRecord(
            id: "com.example.Other",
            name: "Other",
            bundleIdentifier: "com.example.Other",
            shortVersion: "1.0",
            buildVersion: nil,
            path: URL(fileURLWithPath: "/Applications/Other.app"),
            sizeBytes: 1
        )

        XCTAssertNil(try service.matchingRecipe(for: otherApp))
    }

    func testValidationSupportsExplicitDualArchitectureSelection() throws {
        let checkURL = URL(string: "https://example.com/releases")!
        let arm64URL = URL(string: "https://example.com/App-2.0-arm64.dmg")!
        let x86URL = URL(string: "https://example.com/App-2.0-x86_64.dmg")!
        let recipe = UpdateRecipe(
            id: "com.example.Dual",
            name: "Dual",
            match: UpdateRecipe.Match(bundleIdentifier: "com.example.Dual"),
            source: .html(
                checks: [
                    UpdateRecipe.HTMLCheck(
                        url: ArchString(checkURL.absoluteString),
                        pattern: ArchString(#"Latest version ([0-9.]+)"#)
                    ),
                ],
                select: .first,
                download: nil
            ),
            packageURL: ArchString(perArchitecture: [
                "arm64": arm64URL.absoluteString,
                "x86_64": x86URL.absoluteString,
            ]),
            updatePageURL: checkURL
        )
        let app = makeApp()

        let armService = UpdateRecipeValidationService(
            recipeStore: StubRecipeStore(recipes: [recipe]),
            architecture: .appleSilicon,
            fetchData: { _ in Data("Latest version 2.0".utf8) },
            probeDownload: { url in
                XCTAssertEqual(url, arm64URL)
                return "HTTP 206"
            }
        )
        let armResult = try armService.validate(app: app, recipe: recipe)
        XCTAssertEqual(armResult.packageURL, arm64URL)
        XCTAssertTrue(armResult.downloadIsValid)

        let intelService = UpdateRecipeValidationService(
            recipeStore: StubRecipeStore(recipes: [recipe]),
            architecture: .intel,
            fetchData: { _ in Data("Latest version 2.0".utf8) },
            probeDownload: { url in
                XCTAssertEqual(url, x86URL)
                return "HTTP 206"
            }
        )
        let intelResult = try intelService.validate(app: app, recipe: recipe)
        XCTAssertEqual(intelResult.packageURL, x86URL)
        XCTAssertTrue(intelResult.downloadIsValid)
    }

    func testValidationRejectsMismatchedPackageForExplicitArchitecture() throws {
        let checkURL = URL(string: "https://example.com/releases")!
        let armOnlyRecipe = makeRecipe(
            checkURL: checkURL,
            packageURL: URL(string: "https://example.com/App-2.0-arm64.dmg")!
        )
        let intelOnlyRecipe = makeRecipe(
            checkURL: checkURL,
            packageURL: URL(string: "https://example.com/App-2.0-x86_64.dmg")!
        )
        let service = UpdateRecipeValidationService(
            recipeStore: StubRecipeStore(recipes: [armOnlyRecipe, intelOnlyRecipe]),
            fetchData: { _ in Data("Latest version 2.0".utf8) },
            probeDownload: { _ in XCTFail("架构冲突时不应探测安装包"); return "" }
        )

        let intelMismatch = try service.validate(app: makeApp(), recipe: armOnlyRecipe, architecture: .intel)
        XCTAssertFalse(intelMismatch.downloadIsValid)
        XCTAssertTrue(intelMismatch.downloadValidationMessage.contains("x86_64"))

        let armMismatch = try service.validate(app: makeApp(), recipe: intelOnlyRecipe, architecture: .appleSilicon)
        XCTAssertFalse(armMismatch.downloadIsValid)
        XCTAssertTrue(armMismatch.downloadValidationMessage.contains("arm64"))
    }

    func testPackageTargetArchitectureParsesRecipeKey() {
        XCTAssertEqual(PackageTargetArchitecture(recipeKey: "arm64"), .appleSilicon)
        XCTAssertEqual(PackageTargetArchitecture(recipeKey: "x86_64"), .intel)
        XCTAssertEqual(PackageTargetArchitecture(recipeKey: " ARM64 "), .appleSilicon)
        XCTAssertNil(PackageTargetArchitecture(recipeKey: "universal"))
    }

    private func makeRecipe(checkURL: URL, packageURL: URL?) -> UpdateRecipe {
        UpdateRecipe(
            id: "com.example.App",
            name: "App",
            notes: "测试规则",
            match: UpdateRecipe.Match(bundleIdentifier: "com.example.App"),
            source: .html(
                checks: [
                    UpdateRecipe.HTMLCheck(
                        url: ArchString(checkURL.absoluteString),
                        pattern: ArchString(#"Latest version ([0-9.]+)"#)
                    ),
                ],
                select: .first,
                download: nil
            ),
            packageURL: packageURL.map { ArchString($0.absoluteString) },
            updatePageURL: checkURL
        )
    }

    private func makeApp() -> AppRecord {
        AppRecord(
            id: "com.example.App",
            name: "App",
            bundleIdentifier: "com.example.App",
            shortVersion: "1.0",
            buildVersion: nil,
            path: URL(fileURLWithPath: "/Applications/App.app"),
            sizeBytes: 1,
            installSource: .manual(reason: "测试")
        )
    }
}

private struct StubRecipeStore: UpdateRecipeStoring {
    let recipes: [UpdateRecipe]

    func loadReport() throws -> RecipeLoadReport {
        RecipeLoadReport(recipes: recipes)
    }

    func saveUserRecipe(_ recipe: UpdateRecipe) throws {}
}

final class ContentDispositionFilenameTests: XCTestCase {
    func testExtractsFilenameFromObjectStorageRedirect() {
        XCTAssertEqual(
            UpdateRecipeValidationService.filename(
                fromContentDisposition: "attachment; filename=Ollama-darwin.zip"
            ),
            "Ollama-darwin.zip"
        )
        XCTAssertEqual(
            UpdateRecipeValidationService.filename(
                fromContentDisposition: #"attachment; filename="My App 2.0.dmg""#
            ),
            "My App 2.0.dmg"
        )
        XCTAssertEqual(
            UpdateRecipeValidationService.filename(
                fromContentDisposition: "attachment; filename*=UTF-8''My%20App.dmg"
            ),
            "My App.dmg"
        )
    }

    func testReturnsNilWithoutFilename() {
        XCTAssertNil(UpdateRecipeValidationService.filename(fromContentDisposition: "inline"))
    }
}
