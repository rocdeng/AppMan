import XCTest
@testable import AppManCore

final class SelfHostedUpdateCheckerTests: XCTestCase {
    // MARK: - 没有 Recipe：搜索官网

    func testMarksManualAppAsPendingConfirmationWhenSearchFindsCandidate() throws {
        let checker = SelfHostedUpdateChecker(
            googleSearcher: StubSelfUpdateSearcher(result: URL(string: "https://example.com/app")!),
            recipeStore: StubUpdateRecipeStore(recipes: []),
            fetchData: { _ in Data() }
        )

        let apps = try checker.checkUpdates(for: [makeManualApp()])

        XCTAssertEqual(
            apps.first?.updateStatus,
            .needsOfficialWebsiteConfirmation(candidateURL: URL(string: "https://example.com/app")!)
        )
    }

    func testMarksManualAppAsNeedingManualInputWhenSearchFindsNothing() throws {
        let checker = SelfHostedUpdateChecker(
            googleSearcher: StubSelfUpdateSearcher(result: nil),
            recipeStore: StubUpdateRecipeStore(recipes: []),
            fetchData: { _ in Data() }
        )

        let apps = try checker.checkUpdates(for: [makeManualApp()])

        XCTAssertEqual(apps.first?.updateStatus, .needsManualUpdateURL)
    }

    func testMarksManualAppAsNeedingManualInputWhenSearchFails() throws {
        let checker = SelfHostedUpdateChecker(
            googleSearcher: ThrowingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: []),
            fetchData: { _ in Data() }
        )

        let apps = try checker.checkUpdates(for: [makeManualApp()])

        XCTAssertEqual(apps.first?.updateStatus, .needsManualUpdateURL)
    }

    func testUnsupportedInstallChannelIsNotChecked() throws {
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [
                makeHTMLRecipe(checkURL: "https://example.com/latest", pattern: #"version: ([0-9.]+)"#),
            ]),
            fetchData: { _ in
                XCTFail("非手动安装的 App 不应抓取 Recipe 来源")
                return Data()
            }
        )
        var app = makeManualApp()
        app.installSource = .homebrewCask(token: "manual")

        let apps = try checker.checkUpdates(for: [app])

        guard case .unsupported = apps.first?.updateStatus else {
            return XCTFail("非手动安装渠道应标记为不支持，实际为 \(String(describing: apps.first?.updateStatus))")
        }
    }

    // MARK: - html 来源

    func testHTMLRecipeDetectsLatestVersionAndRelativePackageURLWithoutSearching() throws {
        let recipe = makeHTMLRecipe(
            id: "net.freemacsoft.AppCleaner",
            name: "AppCleaner",
            checkURL: "https://freemacsoft.net/appcleaner/",
            pattern: #"Version\s+([0-9]+(?:\.[0-9A-Za-z]+){1,5})"#,
            select: .max,
            download: UpdateRecipe.HTMLDownload(
                url: nil,
                pattern: #"href="([^"]*AppCleaner_[0-9.]+\.zip)""#
            )
        )
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [recipe]),
            fetchData: { url in
                XCTAssertEqual(url, URL(string: "https://freemacsoft.net/appcleaner/")!)
                return Data("""
                <h3>Downloads</h3>
                <strong>Version 3.6.8</strong>
                <a href="/appcleaner/AppCleaner_3.6.8.zip">Download</a>
                <strong>Version 3.6</strong>
                """.utf8)
            }
        )

        let apps = try checker.checkUpdates(for: [
            makeManualApp(bundleIdentifier: "net.freemacsoft.AppCleaner", name: "AppCleaner", shortVersion: "3.6"),
        ])

        XCTAssertEqual(
            apps.first?.updateStatus,
            .updateAvailable(installedVersion: "3.6", latestVersion: "3.6.8")
        )
        XCTAssertEqual(apps.first?.updateURL, URL(string: "https://freemacsoft.net/appcleaner/AppCleaner_3.6.8.zip"))
        XCTAssertEqual(apps.first?.updateURLIsDirectDownload, true)
    }

    func testMarksAppUpToDateWhenRecipeVersionMatchesInstalledVersion() throws {
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [
                makeHTMLRecipe(checkURL: "https://example.com/latest", pattern: #"version: ([0-9.]+)"#),
            ]),
            fetchData: { _ in Data("version: 1.0".utf8) }
        )

        let apps = try checker.checkUpdates(for: [makeManualApp(shortVersion: "1.0")])

        XCTAssertEqual(apps.first?.updateStatus, .upToDate)
        XCTAssertEqual(apps.first?.updateURLIsDirectDownload, false)
    }

    func testRecipeDownloadPrefersPackageMatchingLatestVersion() throws {
        let recipe = makeHTMLRecipe(
            checkURL: "https://example.com/appcast.xml",
            pattern: #"sparkle:version="([0-9]+(?:\.[0-9A-Za-z]+){1,5})""#,
            select: .max,
            download: UpdateRecipe.HTMLDownload(url: nil, pattern: #"url="([^"]*Manual-[^"]+\.zip)""#)
        )
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [recipe]),
            fetchData: { _ in Data("""
            <enclosure url="https://example.com/Manual-1.0.0.zip" sparkle:version="1.0.0" />
            <enclosure url="https://example.com/Manual-2.0.0.zip" sparkle:version="2.0.0" />
            """.utf8) }
        )

        let apps = try checker.checkUpdates(for: [makeManualApp(shortVersion: "1.0.0")])

        XCTAssertEqual(
            apps.first?.updateStatus,
            .updateAvailable(installedVersion: "1.0.0", latestVersion: "2.0.0")
        )
        XCTAssertEqual(apps.first?.updateURL, URL(string: "https://example.com/Manual-2.0.0.zip"))
        XCTAssertEqual(apps.first?.updateURLIsDirectDownload, true)
    }

    func testRecipeDownloadPrefersCurrentCPUArchitecturePackage() throws {
        let recipe = makeHTMLRecipe(
            id: "com.example.arch",
            name: "ArchApp",
            checkURL: "https://example.com/releases/latest",
            pattern: #""tag_name"\s*:\s*"v?([0-9]+(?:\.[0-9A-Za-z]+){1,5})""#,
            download: UpdateRecipe.HTMLDownload(
                url: nil,
                pattern: #""browser_download_url"\s*:\s*"([^"]*macos[^"]*\.dmg)""#
            )
        )
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [recipe]),
            fetchData: { _ in Data("""
            {
              "tag_name": "v2.0.0",
              "assets": [
                { "browser_download_url": "https://example.com/ArchApp-2.0.0-macos-amd64.dmg" },
                { "browser_download_url": "https://example.com/ArchApp-2.0.0-macos-arm64.dmg" }
              ]
            }
            """.utf8) }
        )

        let apps = try checker.checkUpdates(for: [
            makeManualApp(bundleIdentifier: "com.example.arch", name: "ArchApp", shortVersion: "1.0.0"),
        ])

        switch PackageTargetArchitecture.current {
        case .appleSilicon:
            XCTAssertEqual(apps.first?.updateURL, URL(string: "https://example.com/ArchApp-2.0.0-macos-arm64.dmg"))
        case .intel:
            XCTAssertEqual(apps.first?.updateURL, URL(string: "https://example.com/ArchApp-2.0.0-macos-amd64.dmg"))
        }
        XCTAssertEqual(apps.first?.updateURLIsDirectDownload, true)
    }

    func testRecipeDownloadPrefersCurrentMacOSVersionPackage() throws {
        let currentMajorVersion = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        let futureMajorVersion = currentMajorVersion + 1
        let recipe = makeHTMLRecipe(
            id: "com.example.system-version",
            name: "SystemVersionApp",
            checkURL: "https://example.com/releases/latest",
            pattern: #""tag_name"\s*:\s*"v?([0-9]+(?:\.[0-9A-Za-z]+){1,5})""#,
            download: UpdateRecipe.HTMLDownload(
                url: nil,
                pattern: #""browser_download_url"\s*:\s*"([^"]*\.dmg)""#
            )
        )
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [recipe]),
            fetchData: { _ in Data("""
            {
              "tag_name": "v2.0.0",
              "assets": [
                { "browser_download_url": "https://example.com/SystemVersionApp-2.0.0-macos\(futureMajorVersion).dmg" },
                { "browser_download_url": "https://example.com/SystemVersionApp-2.0.0-macos\(currentMajorVersion).dmg" }
              ]
            }
            """.utf8) }
        )

        let apps = try checker.checkUpdates(for: [
            makeManualApp(
                bundleIdentifier: "com.example.system-version",
                name: "SystemVersionApp",
                shortVersion: "1.0.0"
            ),
        ])

        XCTAssertEqual(
            apps.first?.updateURL,
            URL(string: "https://example.com/SystemVersionApp-2.0.0-macos\(currentMajorVersion).dmg")
        )
        XCTAssertEqual(apps.first?.updateURLIsDirectDownload, true)
    }

    func testHTMLDownloadURLTemplateUsesLatestVersion() throws {
        let recipe = makeHTMLRecipe(
            id: "com.example.template",
            name: "Template",
            checkURL: "https://example.com/releases/",
            pattern: #"href="([0-9]+\.[0-9]+)/""#,
            select: .max,
            download: UpdateRecipe.HTMLDownload(
                url: "https://example.com/releases/{version}/",
                pattern: #"href="([^"]+arm64\.dmg)""#
            )
        )
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [recipe]),
            fetchData: { url in
                if url.absoluteString == "https://example.com/releases/" {
                    return Data(#"<a href="99.0/">99.0</a><a href="100.0/">100.0</a>"#.utf8)
                }
                XCTAssertEqual(url.absoluteString, "https://example.com/releases/100.0/")
                return Data(#"<a href="Template-100.0-arm64.dmg">Download</a>"#.utf8)
            }
        )

        let apps = try checker.checkUpdates(for: [
            makeManualApp(bundleIdentifier: "com.example.template", name: "Template", shortVersion: "99.0"),
        ])

        XCTAssertEqual(apps.first?.updateURL, URL(string: "https://example.com/releases/100.0/Template-100.0-arm64.dmg"))
        XCTAssertEqual(apps.first?.updateURLIsDirectDownload, true)
    }

    func testFixedPackageURLOverridesSourcePackageAndExpandsVersion() throws {
        let recipe = makeHTMLRecipe(
            checkURL: "https://example.com/latest",
            pattern: #"version: ([0-9.]+)"#,
            download: UpdateRecipe.HTMLDownload(url: nil, pattern: #"(https://example\.com/Other-[0-9.]+\.dmg)"#),
            packageURL: "https://cdn.example.com/Manual-{version}.dmg"
        )
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [recipe]),
            fetchData: { _ in Data("version: 2.0 https://example.com/Other-2.0.dmg".utf8) }
        )

        let apps = try checker.checkUpdates(for: [makeManualApp(shortVersion: "1.0")])

        XCTAssertEqual(apps.first?.updateURL, URL(string: "https://cdn.example.com/Manual-2.0.dmg"))
        XCTAssertEqual(apps.first?.updateURLIsDirectDownload, true)
    }

    func testFixedPackageURLSelectsCurrentArchitecture() throws {
        let recipe = makeHTMLRecipe(
            checkURL: "https://example.com/latest",
            pattern: #"version: ([0-9.]+)"#,
            packageURL: ArchString(perArchitecture: [
                "arm64": "https://cdn.example.com/Manual-{version}-arm64.dmg",
                "x86_64": "https://cdn.example.com/Manual-{version}-x64.dmg",
            ])
        )
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [recipe]),
            fetchData: { _ in Data("version: 2.0".utf8) }
        )

        let apps = try checker.checkUpdates(for: [makeManualApp(shortVersion: "1.0")])

        switch PackageTargetArchitecture.current {
        case .appleSilicon:
            XCTAssertEqual(apps.first?.updateURL, URL(string: "https://cdn.example.com/Manual-2.0-arm64.dmg"))
        case .intel:
            XCTAssertEqual(apps.first?.updateURL, URL(string: "https://cdn.example.com/Manual-2.0-x64.dmg"))
        }
    }

    func testCheckURLWithoutCurrentArchitectureIsReportedAsUnsupported() throws {
        let otherArchitecture = PackageTargetArchitecture.current == .appleSilicon ? "x86_64" : "arm64"
        let recipe = UpdateRecipe(
            id: "com.example.manual",
            name: "Manual",
            match: UpdateRecipe.Match(bundleIdentifier: "com.example.manual"),
            source: .html(
                checks: [
                    UpdateRecipe.HTMLCheck(
                        url: ArchString(perArchitecture: [otherArchitecture: "https://example.com/other"]),
                        pattern: #"version: ([0-9.]+)"#
                    ),
                ],
                select: .first,
                download: nil
            )
        )
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [recipe]),
            fetchData: { url in
                XCTFail("不应请求其他架构的地址：\(url)")
                return Data()
            }
        )

        let apps = try checker.checkUpdates(for: [makeManualApp()])

        guard case .unsupported = apps.first?.updateStatus else {
            return XCTFail("当前架构没有可用来源时应为不支持，实际为 \(String(describing: apps.first?.updateStatus))")
        }
    }

    func testRecipeFetchFailureIsReportedAsCheckFailure() throws {
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [
                makeHTMLRecipe(checkURL: "https://example.com/latest", pattern: #"version: ([0-9.]+)"#),
            ]),
            fetchData: { _ in throw URLError(.badServerResponse) }
        )

        let apps = try checker.checkUpdates(for: [makeManualApp()])

        guard case .checkFailed = apps.first?.updateStatus else {
            return XCTFail("Recipe 请求失败应报告为检查失败，实际为 \(String(describing: apps.first?.updateStatus))")
        }
    }

    func testRecipeWithoutVersionMatchIsReportedAsCheckFailure() throws {
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [
                makeHTMLRecipe(checkURL: "https://example.com/latest", pattern: #"version: ([0-9.]+)"#),
            ]),
            fetchData: { _ in Data("nothing here".utf8) }
        )

        let apps = try checker.checkUpdates(for: [makeManualApp()])

        guard case .checkFailed = apps.first?.updateStatus else {
            return XCTFail("取不到版本号应报告为检查失败，实际为 \(String(describing: apps.first?.updateStatus))")
        }
    }

    func testSharedURLIsFetchedOnceAcrossAppsInOneCheck() throws {
        let log = FetchLog()
        let recipes = ["com.example.one", "com.example.two"].map {
            makeHTMLRecipe(
                id: $0,
                name: $0,
                checkURL: "https://example.com/shared",
                pattern: #"version: ([0-9.]+)"#
            )
        }
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: recipes),
            fetchData: { url in
                log.record(url)
                return Data("version: 2.0".utf8)
            }
        )

        let apps = try checker.checkUpdates(for: [
            makeManualApp(bundleIdentifier: "com.example.one", name: "One"),
            makeManualApp(bundleIdentifier: "com.example.two", name: "Two"),
        ])

        XCTAssertEqual(
            apps.map(\.updateStatus),
            [
                .updateAvailable(installedVersion: "1.0", latestVersion: "2.0"),
                .updateAvailable(installedVersion: "1.0", latestVersion: "2.0"),
            ]
        )
        XCTAssertEqual(log.urls, [URL(string: "https://example.com/shared")!])
    }

    // MARK: - 结构化来源

    func testGitHubReleaseSourceChoosesPackageForCurrentArchitecture() throws {
        let recipe = UpdateRecipe(
            id: "2dust.v2rayN",
            name: "v2rayN",
            match: UpdateRecipe.Match(bundleIdentifier: "2dust.v2rayN"),
            source: .githubRelease(repo: "2dust/v2rayN", tagPattern: nil, asset: nil)
        )
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [recipe]),
            fetchData: { url in
                XCTAssertEqual(url, URL(string: "https://api.github.com/repos/2dust/v2rayN/releases/latest")!)
                return Data("""
                {
                  "tag_name": "v7.22.7",
                  "assets": [
                    { "browser_download_url": "https://github.com/2dust/v2rayN/releases/download/7.22.7/v2rayN-windows-64.zip" },
                    { "browser_download_url": "https://github.com/2dust/v2rayN/releases/download/7.22.7/v2rayN-macos-64.dmg" },
                    { "browser_download_url": "https://github.com/2dust/v2rayN/releases/download/7.22.7/v2rayN-macos-arm64.dmg" }
                  ]
                }
                """.utf8)
            }
        )

        let apps = try checker.checkUpdates(for: [
            makeManualApp(bundleIdentifier: "2dust.v2rayN", name: "v2rayN", shortVersion: "7.20.4"),
        ])

        XCTAssertEqual(
            apps.first?.updateStatus,
            .updateAvailable(installedVersion: "7.20.4", latestVersion: "7.22.7")
        )
        switch PackageTargetArchitecture.current {
        case .appleSilicon:
            XCTAssertEqual(
                apps.first?.updateURL,
                URL(string: "https://github.com/2dust/v2rayN/releases/download/7.22.7/v2rayN-macos-arm64.dmg")
            )
        case .intel:
            XCTAssertEqual(
                apps.first?.updateURL,
                URL(string: "https://github.com/2dust/v2rayN/releases/download/7.22.7/v2rayN-macos-64.dmg")
            )
        }
        XCTAssertEqual(apps.first?.updateURLIsDirectDownload, true)
    }

    func testRedirectSourceUsesResolvedFinalPackageURL() throws {
        let updateURL = URL(string: "https://example.com/download/latest")!
        let finalURL = URL(string: "https://cdn.example.com/Manual-4.2.0.pkg")!
        let recipe = UpdateRecipe(
            id: "com.example.manual",
            name: "Manual",
            match: UpdateRecipe.Match(bundleIdentifier: "com.example.manual"),
            source: .redirect(url: ArchString(updateURL.absoluteString), versionPattern: nil)
        )
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [recipe]),
            fetchData: { url in
                XCTFail("Redirect 来源不应抓取页面：\(url)")
                return Data()
            },
            resolveFinalURL: { url in
                XCTAssertEqual(url, updateURL)
                return finalURL
            }
        )

        let apps = try checker.checkUpdates(for: [makeManualApp(shortVersion: "4.1.0")])

        XCTAssertEqual(
            apps.first?.updateStatus,
            .updateAvailable(installedVersion: "4.1.0", latestVersion: "4.2.0")
        )
        XCTAssertEqual(apps.first?.updateURL, finalURL)
        XCTAssertEqual(apps.first?.updateURLIsDirectDownload, true)
    }

    // MARK: - none

    func testNoPublicChannelFallsBackToManualInputWithoutSearchingOrFetching() throws {
        let recipe = UpdateRecipe(
            id: "com.example.manual",
            name: "Manual",
            match: UpdateRecipe.Match(bundleIdentifier: "com.example.manual"),
            source: .none(reason: .noPublicChannel),
            updatePageURL: URL(string: "https://example.com/download")!
        )
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [recipe]),
            fetchData: { url in
                XCTFail("none 来源不应抓取：\(url)")
                return Data()
            }
        )

        let apps = try checker.checkUpdates(for: [makeManualApp()])

        XCTAssertEqual(apps.first?.updateStatus, .needsManualUpdateURL)
        XCTAssertEqual(apps.first?.updateURL, URL(string: "https://example.com/download"))
    }

    func testBundledAndSelfUpdatingNoneSourcesAreUnsupportedWithoutManualInput() throws {
        for reason in [UpdateRecipe.NoneReason.bundled, .selfUpdatesOnly] {
            let recipe = UpdateRecipe(
                id: "com.example.manual",
                name: "Manual",
                match: UpdateRecipe.Match(bundleIdentifier: "com.example.manual"),
                source: .none(reason: reason)
            )
            let checker = SelfHostedUpdateChecker(
                googleSearcher: FailingSelfUpdateSearcher(),
                recipeStore: StubUpdateRecipeStore(recipes: [recipe]),
                fetchData: { _ in
                    XCTFail("none 来源不应抓取")
                    return Data()
                }
            )

            let apps = try checker.checkUpdates(for: [makeManualApp()])

            guard case .unsupported = apps.first?.updateStatus else {
                return XCTFail("\(reason) 应标记为不支持，实际为 \(String(describing: apps.first?.updateStatus))")
            }
        }
    }

    // MARK: - heuristic（用户确认的网址）

    func testHeuristicWebPageRecipeDetectsVersionAndPackageURL() throws {
        let pageURL = URL(string: "https://example.com/download")!
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [makeHeuristicRecipe(url: pageURL, detector: .webPage)]),
            fetchData: { url in
                XCTAssertEqual(url, pageURL)
                return Data("""
                <h1>Manual</h1>
                <p>Download version 2.4.0</p>
                <a href="/downloads/Manual-2.4.0.dmg">Download for macOS</a>
                """.utf8)
            }
        )

        let apps = try checker.checkUpdates(for: [makeManualApp(shortVersion: "2.3.0")])

        XCTAssertEqual(
            apps.first?.updateStatus,
            .updateAvailable(installedVersion: "2.3.0", latestVersion: "2.4.0")
        )
        XCTAssertEqual(apps.first?.updateURL, URL(string: "https://example.com/downloads/Manual-2.4.0.dmg"))
        XCTAssertEqual(apps.first?.updateURLIsDirectDownload, true)
    }

    func testHeuristicWebPageRecipeWithoutVersionIsUndetectable() throws {
        let pageURL = URL(string: "https://example.com/download")!
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [makeHeuristicRecipe(url: pageURL, detector: .webPage)]),
            fetchData: { _ in Data("Download the latest build".utf8) }
        )

        let apps = try checker.checkUpdates(for: [makeManualApp()])

        XCTAssertEqual(apps.first?.updateStatus, .undetectable)
        XCTAssertEqual(apps.first?.updateURL, pageURL)
    }

    func testHeuristicJSONRecipeDetectsVersionAndPackageURL() throws {
        let apiURL = URL(string: "https://example.com/api/latest")!
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [makeHeuristicRecipe(url: apiURL, detector: .json)]),
            fetchData: { _ in Data("""
            {
              "latestVersion": "3.1.0",
              "downloadUrl": "https://cdn.example.com/Manual-3.1.0.dmg"
            }
            """.utf8) }
        )

        let apps = try checker.checkUpdates(for: [makeManualApp(shortVersion: "3.0.0")])

        XCTAssertEqual(
            apps.first?.updateStatus,
            .updateAvailable(installedVersion: "3.0.0", latestVersion: "3.1.0")
        )
        XCTAssertEqual(apps.first?.updateURL, URL(string: "https://cdn.example.com/Manual-3.1.0.dmg"))
        XCTAssertEqual(apps.first?.updateURLIsDirectDownload, true)
    }

    func testHeuristicWithoutDetectorTriesGenericDetectors() throws {
        let apiURL = URL(string: "https://example.com/api/latest")!
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [makeHeuristicRecipe(url: apiURL, detector: nil)]),
            fetchData: { _ in Data("""
            {
              "latestVersion": "3.1.0",
              "downloadUrl": "https://cdn.example.com/Manual-3.1.0.dmg"
            }
            """.utf8) }
        )

        let apps = try checker.checkUpdates(for: [makeManualApp(shortVersion: "3.0.0")])

        XCTAssertEqual(
            apps.first?.updateStatus,
            .updateAvailable(installedVersion: "3.0.0", latestVersion: "3.1.0")
        )
    }

    // MARK: - 随包发布的 Recipe

    func testBundledTypelessRecipeDetectsMacArmPackageURL() throws {
        let recipe = try bundledRecipe(id: "now.typeless.desktop")
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [recipe]),
            fetchData: { url in
                XCTAssertEqual(url, URL(string: "https://typeless-static.com/desktop-release/arm64-mac.yml")!)
                return Data("""
                version: 1.8.0
                files:
                  - url: Typeless-1.8.0-arm64.zip
                    size: 163308866
                  - url: Typeless-1.8.0-arm64.dmg
                    size: 171020970
                path: Typeless-1.8.0-arm64.zip
                """.utf8)
            }
        )

        let apps = try checker.checkUpdates(for: [
            makeManualApp(bundleIdentifier: "now.typeless.desktop", name: "Typeless", shortVersion: "1.7.0"),
        ])

        XCTAssertEqual(
            apps.first?.updateStatus,
            .updateAvailable(installedVersion: "1.7.0", latestVersion: "1.8.0")
        )
        XCTAssertEqual(
            apps.first?.updateURL,
            URL(string: "https://typeless-static.com/desktop-release/Typeless-1.8.0-arm64.dmg")
        )
        XCTAssertEqual(apps.first?.updateURLIsDirectDownload, true)
    }

    func testBundledFlClashRecipePrefersMacArmPackageURL() throws {
        let recipe = try bundledRecipe(id: "com.follow.clash")
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [recipe]),
            fetchData: { url in
                XCTAssertEqual(url, URL(string: "https://api.github.com/repos/chen08209/FlClash/releases/latest")!)
                return Data("""
                {
                  "tag_name": "v0.8.93",
                  "assets": [
                    { "browser_download_url": "https://github.com/chen08209/FlClash/releases/download/v0.8.93/FlClash-0.8.93-macos-amd64.dmg" },
                    { "browser_download_url": "https://github.com/chen08209/FlClash/releases/download/v0.8.93/FlClash-0.8.93-macos-arm64.dmg" }
                  ]
                }
                """.utf8)
            }
        )

        let apps = try checker.checkUpdates(for: [
            makeManualApp(bundleIdentifier: "com.follow.clash", name: "FlClash", shortVersion: "0.8.92"),
        ])

        XCTAssertEqual(
            apps.first?.updateURL,
            URL(string: "https://github.com/chen08209/FlClash/releases/download/v0.8.93/FlClash-0.8.93-macos-arm64.dmg")
        )
        XCTAssertEqual(apps.first?.updateURLIsDirectDownload, true)
    }

    func testBundledSniffnetRecipeDetectsAppleSiliconPackageURL() throws {
        let recipe = try bundledRecipe(id: "io.github.gyulyvgc.sniffnet")
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [recipe]),
            fetchData: { url in
                XCTAssertEqual(url, URL(string: "https://api.github.com/repos/gyulyvgc/sniffnet/releases/latest")!)
                return Data("""
                {
                  "tag_name": "v1.5.0",
                  "assets": [
                    { "browser_download_url": "https://github.com/gyulyvgc/sniffnet/releases/download/v1.5.0/Sniffnet_macOS_Intel.dmg" },
                    { "browser_download_url": "https://github.com/gyulyvgc/sniffnet/releases/download/v1.5.0/Sniffnet_macOS_AppleSilicon.dmg" }
                  ]
                }
                """.utf8)
            }
        )

        let apps = try checker.checkUpdates(for: [
            makeManualApp(bundleIdentifier: "io.github.gyulyvgc.sniffnet", name: "Sniffnet", shortVersion: "1.4.0"),
        ])

        XCTAssertEqual(
            apps.first?.updateURL,
            URL(string: "https://github.com/gyulyvgc/sniffnet/releases/download/v1.5.0/Sniffnet_macOS_AppleSilicon.dmg")
        )
        XCTAssertEqual(apps.first?.updateURLIsDirectDownload, true)
    }

    func testBundledV2rayNRecipePrefersMacArmPackageURL() throws {
        let recipe = try bundledRecipe(id: "2dust.v2rayN")
        let checker = SelfHostedUpdateChecker(
            googleSearcher: FailingSelfUpdateSearcher(),
            recipeStore: StubUpdateRecipeStore(recipes: [recipe]),
            fetchData: { url in
                XCTAssertEqual(url, URL(string: "https://api.github.com/repos/2dust/v2rayN/releases/latest")!)
                return Data("""
                {
                  "tag_name": "7.22.7",
                  "assets": [
                    { "browser_download_url": "https://github.com/2dust/v2rayN/releases/download/7.22.7/v2rayN-macos-64.dmg" },
                    { "browser_download_url": "https://github.com/2dust/v2rayN/releases/download/7.22.7/v2rayN-macos-arm64.dmg" }
                  ]
                }
                """.utf8)
            }
        )

        let apps = try checker.checkUpdates(for: [
            makeManualApp(bundleIdentifier: "2dust.v2rayN", name: "v2rayN", shortVersion: "7.20.4"),
        ])

        XCTAssertEqual(
            apps.first?.updateURL,
            URL(string: "https://github.com/2dust/v2rayN/releases/download/7.22.7/v2rayN-macos-arm64.dmg")
        )
        XCTAssertEqual(apps.first?.updateURLIsDirectDownload, true)
    }

    // MARK: - 直接使用检测器

    func testGitHubDetectorPrefersAppleSiliconPackage() throws {
        let detector = GitHubReleaseUpdateDetector(targetArchitecture: .appleSilicon) { url in
            XCTAssertEqual(url, URL(string: "https://api.github.com/repos/2dust/v2rayN/releases/latest")!)
            return Self.v2rayNReleaseJSON
        }

        let release = try detector.detectRelease(
            for: makeManualApp(),
            updateURL: URL(string: "https://github.com/2dust/v2rayN/releases")!
        )

        XCTAssertEqual(release?.latestVersion, "7.22.7")
        XCTAssertEqual(
            release?.packageURL,
            URL(string: "https://github.com/2dust/v2rayN/releases/download/7.22.7/v2rayN-macos-arm64.dmg")
        )
    }

    func testGitHubDetectorPrefersIntelPackageForIntelArchitecture() throws {
        let detector = GitHubReleaseUpdateDetector(targetArchitecture: .intel) { _ in Self.v2rayNReleaseJSON }

        let release = try detector.detectRelease(
            for: makeManualApp(),
            updateURL: URL(string: "https://github.com/2dust/v2rayN/releases")!
        )

        XCTAssertEqual(
            release?.packageURL,
            URL(string: "https://github.com/2dust/v2rayN/releases/download/7.22.7/v2rayN-macos-64.dmg")
        )
    }

    func testGitHubDetectorIgnoresNonGitHubURL() throws {
        let detector = GitHubReleaseUpdateDetector(targetArchitecture: .appleSilicon) { url in
            XCTFail("非 GitHub 地址不应请求：\(url)")
            return Data()
        }

        let release = try detector.detectRelease(
            for: makeManualApp(),
            updateURL: URL(string: "https://example.com/releases")!
        )

        XCTAssertNil(release)
    }

    func testSparkleDetectorPicksHighestVersionFromAppcast() throws {
        let feedURL = URL(string: "https://example.com/appcast.xml")!
        let detector = SparkleFeedUpdateDetector { url in
            XCTAssertEqual(url, feedURL)
            return Data("""
            <?xml version="1.0" encoding="utf-8"?>
            <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
              <channel>
                <item>
                  <enclosure sparkle:shortVersionString="2.5.0" url="https://example.com/Manual-2.5.0.zip" />
                </item>
                <item>
                  <enclosure sparkle:shortVersionString="2.0.0" url="https://example.com/Manual-2.0.0.zip" />
                </item>
              </channel>
            </rss>
            """.utf8)
        }

        let release = try detector.detectRelease(for: makeManualApp(), updateURL: feedURL)

        XCTAssertEqual(
            release,
            SelfHostedRelease(
                latestVersion: "2.5.0",
                packageURL: URL(string: "https://example.com/Manual-2.5.0.zip")
            )
        )
    }

    func testJSONDetectorExtractsVersionAndPackageFromAPIResponse() throws {
        let detector = JSONAPIUpdateDetector { _ in Data("""
        {
          "latestVersion": "3.1.0",
          "downloadUrl": "https://cdn.example.com/Manual-3.1.0.dmg"
        }
        """.utf8) }

        let release = try detector.detectRelease(
            for: makeManualApp(),
            updateURL: URL(string: "https://example.com/api/latest")!
        )

        XCTAssertEqual(
            release,
            SelfHostedRelease(
                latestVersion: "3.1.0",
                packageURL: URL(string: "https://cdn.example.com/Manual-3.1.0.dmg")
            )
        )
    }

    func testJSONDetectorReturnsNilForNonJSONResponse() throws {
        let detector = JSONAPIUpdateDetector { _ in Data("<html>Version 3.1.0</html>".utf8) }

        let release = try detector.detectRelease(
            for: makeManualApp(),
            updateURL: URL(string: "https://example.com/api/latest")!
        )

        XCTAssertNil(release)
    }

    func testRedirectDetectorReadsVersionFromFinalPackageURL() throws {
        let updateURL = URL(string: "https://example.com/download/latest")!
        let finalURL = URL(string: "https://cdn.example.com/Manual-4.2.0.pkg")!
        let detector = RedirectDownloadUpdateDetector { url in
            XCTAssertEqual(url, updateURL)
            return finalURL
        }

        let release = try detector.detectRelease(for: makeManualApp(), updateURL: updateURL)

        XCTAssertEqual(release, SelfHostedRelease(latestVersion: "4.2.0", packageURL: finalURL))
    }

    func testRedirectDetectorIgnoresFinalURLThatIsNotAPackage() throws {
        let detector = RedirectDownloadUpdateDetector { _ in URL(string: "https://example.com/landing")! }

        let release = try detector.detectRelease(
            for: makeManualApp(),
            updateURL: URL(string: "https://example.com/download/latest")!
        )

        XCTAssertNil(release)
    }

    func testWebPageDetectorFindsVersionAndPackageLink() throws {
        let pageURL = URL(string: "https://example.com/download")!
        let detector = GenericWebPageUpdateDetector { _ in Data("""
        <h1>Manual</h1>
        <p>Download version 2.4.0</p>
        <a href="/downloads/Manual-2.4.0.dmg">Download for macOS</a>
        """.utf8) }

        let release = try detector.detectRelease(for: makeManualApp(), updateURL: pageURL)

        XCTAssertEqual(
            release,
            SelfHostedRelease(
                latestVersion: "2.4.0",
                packageURL: URL(string: "https://example.com/downloads/Manual-2.4.0.dmg")
            )
        )
    }

    func testWebPageDetectorReturnsNilWhenPageHasNoVersion() throws {
        let detector = GenericWebPageUpdateDetector { _ in Data("Download the latest build".utf8) }

        let release = try detector.detectRelease(
            for: makeManualApp(),
            updateURL: URL(string: "https://example.com/download")!
        )

        XCTAssertNil(release)
    }

    // MARK: - 搜索器

    func testTinyFishSearcherReturnsFirstAllowedCandidate() throws {
        let searcher = TinyFishSelfUpdateSearcher(apiKey: "sk-test") { url, headers in
            XCTAssertEqual(url.host, "api.search.tinyfish.ai")
            XCTAssertEqual(headers["X-API-Key"], "sk-test")
            XCTAssertTrue(url.absoluteString.contains("query=Manual"))
            return Data("""
            {
              "results": [
                {
                  "title": "Manual for Mac - Download",
                  "url": "https://manual.macupdate.com/"
                },
                {
                  "title": "Manual Official",
                  "url": "https://example.com/download?ref=search#top"
                }
              ]
            }
            """.utf8)
        }

        let url = try searcher.searchOfficialWebsite(for: makeManualApp())

        XCTAssertEqual(url, URL(string: "https://example.com/download"))
    }

    // MARK: - Helpers

    private static let v2rayNReleaseJSON = Data("""
    {
      "tag_name": "v7.22.7",
      "assets": [
        { "browser_download_url": "https://github.com/2dust/v2rayN/releases/download/7.22.7/v2rayN-macos-64.dmg" },
        { "browser_download_url": "https://github.com/2dust/v2rayN/releases/download/7.22.7/v2rayN-macos-arm64.dmg" }
      ]
    }
    """.utf8)

    private func makeManualApp(
        bundleIdentifier: String = "com.example.manual",
        name: String = "Manual",
        shortVersion: String = "1.0"
    ) -> AppRecord {
        AppRecord(
            id: bundleIdentifier,
            name: name,
            bundleIdentifier: bundleIdentifier,
            shortVersion: shortVersion,
            buildVersion: nil,
            path: URL(fileURLWithPath: "/Applications/\(name).app"),
            sizeBytes: 1,
            installSource: .manual(reason: "unknown")
        )
    }

    private func makeHTMLRecipe(
        id: String = "com.example.manual",
        name: String = "Manual",
        checkURL: String,
        pattern: String,
        select: UpdateRecipe.HTMLSelect = .first,
        download: UpdateRecipe.HTMLDownload? = nil,
        packageURL: ArchString? = nil
    ) -> UpdateRecipe {
        UpdateRecipe(
            id: id,
            name: name,
            match: UpdateRecipe.Match(bundleIdentifier: id),
            source: .html(
                checks: [UpdateRecipe.HTMLCheck(url: ArchString(checkURL), pattern: ArchString(pattern))],
                select: select,
                download: download
            ),
            packageURL: packageURL
        )
    }

    private func makeHeuristicRecipe(url: URL, detector: UpdateRecipe.HeuristicDetector?) -> UpdateRecipe {
        UpdateRecipe(
            id: "com.example.manual",
            name: "Manual",
            match: UpdateRecipe.Match(bundleIdentifier: "com.example.manual"),
            source: .heuristic(url: url, detector: detector),
            updatePageURL: url
        )
    }

    private func bundledRecipe(id: String) throws -> UpdateRecipe {
        let report = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [
                URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
                    .appendingPathComponent("Resources/UpdateRecipes", isDirectory: true),
            ],
            userDirectoryURL: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
        ).loadReport()
        return try XCTUnwrap(report.recipes.first { $0.id == id })
    }
}

private final class FetchLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URL] = []

    func record(_ url: URL) {
        lock.lock()
        recorded.append(url)
        lock.unlock()
    }

    var urls: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

private struct StubSelfUpdateSearcher: SelfUpdateSearching {
    let result: URL?

    func searchOfficialWebsite(for app: AppRecord) throws -> URL? {
        result
    }
}

private struct ThrowingSelfUpdateSearcher: SelfUpdateSearching {
    func searchOfficialWebsite(for app: AppRecord) throws -> URL? {
        throw URLError(.notConnectedToInternet)
    }
}

private struct FailingSelfUpdateSearcher: SelfUpdateSearching {
    func searchOfficialWebsite(for app: AppRecord) throws -> URL? {
        XCTFail("Recipe-backed checks should not search for a website first")
        return nil
    }
}

private struct StubUpdateRecipeStore: UpdateRecipeStoring {
    let recipes: [UpdateRecipe]

    func loadReport() throws -> RecipeLoadReport {
        RecipeLoadReport(recipes: recipes)
    }

    func saveUserRecipe(_ recipe: UpdateRecipe) throws {}
}
