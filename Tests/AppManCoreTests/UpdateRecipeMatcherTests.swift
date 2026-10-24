import XCTest
@testable import AppManCore

final class UpdateRecipeMatcherTests: XCTestCase {
    func testBundleIdentifierMatchIgnoresDifferingName() {
        let recipe = makeRecipe(id: "a", name: "Recipe Name", bundleIdentifier: "com.example.app")

        let matched = UpdateRecipeMatcher.bestRecipe(
            for: makeApp(name: "Renamed By User", bundleIdentifier: "com.example.app"),
            in: [recipe],
            signatureReader: StubSignatureReader(teamIdentifier: nil)
        )

        XCTAssertEqual(matched, recipe)
    }

    func testDifferentBundleIdentifierDoesNotMatch() {
        let recipe = makeRecipe(id: "a", name: "App", bundleIdentifier: "com.example.app")

        let matched = UpdateRecipeMatcher.bestRecipe(
            for: makeApp(name: "App", bundleIdentifier: "com.example.other"),
            in: [recipe],
            signatureReader: StubSignatureReader(teamIdentifier: nil)
        )

        XCTAssertNil(matched)
    }

    func testBundleIdentifierRecipeDoesNotFallBackToAppName() {
        // 声明了 bundleIdentifier 后只比较它，即使名称相同。
        let recipe = UpdateRecipe(
            id: "a",
            name: "App",
            match: UpdateRecipe.Match(bundleIdentifier: "com.example.app", appName: "Shared Name"),
            source: .none(reason: .noPublicChannel)
        )

        let matched = UpdateRecipeMatcher.bestRecipe(
            for: makeApp(name: "Shared Name", bundleIdentifier: "com.example.other"),
            in: [recipe],
            signatureReader: StubSignatureReader(teamIdentifier: nil)
        )

        XCTAssertNil(matched)
    }

    func testAppNameIsUsedWhenRecipeHasNoBundleIdentifierAndIgnoresCase() {
        let recipe = makeRecipe(id: "a", name: "Name Only", appName: "name only")

        let matched = UpdateRecipeMatcher.bestRecipe(
            for: makeApp(name: "Name Only", bundleIdentifier: "com.example.any"),
            in: [recipe],
            signatureReader: StubSignatureReader(teamIdentifier: nil)
        )

        XCTAssertEqual(matched, recipe)
    }

    func testAppNameRecipeMatchesAppWithoutBundleIdentifier() {
        let recipe = makeRecipe(id: "a", name: "Name Only", appName: "Name Only")

        let matched = UpdateRecipeMatcher.bestRecipe(
            for: makeApp(name: "Name Only", bundleIdentifier: nil),
            in: [recipe],
            signatureReader: StubSignatureReader(teamIdentifier: nil)
        )

        XCTAssertEqual(matched, recipe)
    }

    func testNameOnlyRecipeDoesNotMatchDifferentNameWithSharedPrefix() {
        let recipe = makeRecipe(id: "a", name: "Doubao", appName: "Doubao")

        let matched = UpdateRecipeMatcher.bestRecipe(
            for: makeApp(name: "DoubaoWork", bundleIdentifier: "com.work.pc.doubao"),
            in: [recipe],
            signatureReader: StubSignatureReader(teamIdentifier: nil)
        )

        XCTAssertNil(matched)
    }

    func testBundleIdentifierRecipeIsPreferredOverEarlierNameOnlyRecipe() {
        // DoubaoWork 回归：同名规则不能抢走带 Bundle ID 的专用规则。
        let nameOnly = makeRecipe(id: "name-only", name: "Doubao", appName: "Doubao")
        let exact = makeRecipe(id: "exact", name: "Doubao", bundleIdentifier: "com.bot.pc.doubao")

        let matched = UpdateRecipeMatcher.bestRecipe(
            for: makeApp(name: "Doubao", bundleIdentifier: "com.bot.pc.doubao"),
            in: [nameOnly, exact],
            signatureReader: StubSignatureReader(teamIdentifier: nil)
        )

        XCTAssertEqual(matched?.id, "exact")
    }

    func testBundleRecipeDoesNotMatchSameNamedAppWithDifferentBundleIdentifier() {
        let doubao = makeRecipe(id: "doubao", name: "Doubao", bundleIdentifier: "com.bot.pc.doubao")

        let matched = UpdateRecipeMatcher.bestRecipe(
            for: makeApp(name: "Doubao", bundleIdentifier: "com.work.pc.doubao"),
            in: [doubao],
            signatureReader: StubSignatureReader(teamIdentifier: nil)
        )

        XCTAssertNil(matched)
    }

    func testEarlierRecipeWinsAmongEqualSpecificity() {
        let user = makeRecipe(id: "user", name: "App", bundleIdentifier: "com.example.app")
        let builtIn = makeRecipe(id: "builtin", name: "App", bundleIdentifier: "com.example.app")

        let matched = UpdateRecipeMatcher.bestRecipe(
            for: makeApp(name: "App", bundleIdentifier: "com.example.app"),
            in: [user, builtIn],
            signatureReader: StubSignatureReader(teamIdentifier: nil)
        )

        XCTAssertEqual(matched?.id, "user")
    }

    func testTeamIdentifierMismatchRejectsRecipe() {
        let recipe = makeRecipe(id: "a", name: "App", bundleIdentifier: "com.example.app", teamIdentifier: "TEAM123456")

        let matched = UpdateRecipeMatcher.bestRecipe(
            for: makeApp(name: "App", bundleIdentifier: "com.example.app"),
            in: [recipe],
            signatureReader: StubSignatureReader(teamIdentifier: "OTHERTEAM1")
        )

        XCTAssertNil(matched)
    }

    func testUnsignedAppIsRejectedByRecipeThatRequiresTeamIdentifier() {
        let recipe = makeRecipe(id: "a", name: "App", bundleIdentifier: "com.example.app", teamIdentifier: "TEAM123456")

        let matched = UpdateRecipeMatcher.bestRecipe(
            for: makeApp(name: "App", bundleIdentifier: "com.example.app"),
            in: [recipe],
            signatureReader: StubSignatureReader(teamIdentifier: nil)
        )

        XCTAssertNil(matched)
    }

    func testTeamIdentifierMatchAcceptsRecipe() {
        let recipe = makeRecipe(id: "a", name: "App", bundleIdentifier: "com.example.app", teamIdentifier: "TEAM123456")

        let matched = UpdateRecipeMatcher.bestRecipe(
            for: makeApp(name: "App", bundleIdentifier: "com.example.app"),
            in: [recipe],
            signatureReader: StubSignatureReader(teamIdentifier: "TEAM123456")
        )

        XCTAssertEqual(matched, recipe)
    }

    func testTeamIdentifierMismatchFallsThroughToNextRecipe() {
        let pinned = makeRecipe(id: "pinned", name: "App", bundleIdentifier: "com.example.app", teamIdentifier: "TEAM123456")
        let unpinned = makeRecipe(id: "unpinned", name: "App", bundleIdentifier: "com.example.app")

        let matched = UpdateRecipeMatcher.bestRecipe(
            for: makeApp(name: "App", bundleIdentifier: "com.example.app"),
            in: [pinned, unpinned],
            signatureReader: StubSignatureReader(teamIdentifier: "OTHERTEAM1")
        )

        XCTAssertEqual(matched?.id, "unpinned")
    }

    func testSignatureIsNotReadWhenNoRecipeDeclaresTeamIdentifier() {
        let recipe = makeRecipe(id: "a", name: "App", bundleIdentifier: "com.example.app")

        let matched = UpdateRecipeMatcher.bestRecipe(
            for: makeApp(name: "App", bundleIdentifier: "com.example.app"),
            in: [recipe],
            signatureReader: FailingSignatureReader()
        )

        XCTAssertEqual(matched, recipe)
    }

    func testRecipeWithoutAnyIdentityNeverMatches() {
        let recipe = UpdateRecipe(
            id: "a",
            name: "App",
            match: UpdateRecipe.Match(bundleIdentifier: nil),
            source: .none(reason: .noPublicChannel)
        )

        let matched = UpdateRecipeMatcher.bestRecipe(
            for: makeApp(name: "App", bundleIdentifier: nil),
            in: [recipe],
            signatureReader: StubSignatureReader(teamIdentifier: nil)
        )

        XCTAssertNil(matched)
    }

    private func makeRecipe(
        id: String,
        name: String,
        bundleIdentifier: String? = nil,
        appName: String? = nil,
        teamIdentifier: String? = nil
    ) -> UpdateRecipe {
        UpdateRecipe(
            id: id,
            name: name,
            match: UpdateRecipe.Match(
                bundleIdentifier: bundleIdentifier,
                appName: appName,
                teamIdentifier: teamIdentifier
            ),
            source: .none(reason: .noPublicChannel)
        )
    }

    private func makeApp(name: String, bundleIdentifier: String?) -> AppRecord {
        AppRecord(
            id: bundleIdentifier ?? name,
            name: name,
            bundleIdentifier: bundleIdentifier,
            shortVersion: "1.0",
            buildVersion: nil,
            path: URL(fileURLWithPath: "/Applications/\(name).app"),
            sizeBytes: 1,
            installSource: .manual(reason: "unknown")
        )
    }
}

private struct StubSignatureReader: CodeSignatureReading {
    private let team: String?

    init(teamIdentifier: String?) {
        team = teamIdentifier
    }

    func teamIdentifier(at appURL: URL) -> String? {
        team
    }
}

private struct FailingSignatureReader: CodeSignatureReading {
    func teamIdentifier(at appURL: URL) -> String? {
        XCTFail("没有 Recipe 声明 teamIdentifier 时不应读取签名")
        return nil
    }
}
