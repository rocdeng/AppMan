import XCTest
@testable import AppManCore

final class UpdateRecipeCoverageTests: XCTestCase {
    func testBundledRecipesLoadWithoutFailures() throws {
        let report = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [Self.bundledRecipeDirectory],
            userDirectoryURL: temporaryRecipeDirectory()
        ).loadReport()

        XCTAssertEqual(report.failures.map { "\($0.fileURL.lastPathComponent): \($0.message)" }, [])
        XCTAssertFalse(report.recipes.isEmpty)
    }

    func testEveryBundledRecipeUsesSchemaVersion2() throws {
        let recipeURLs = try FileManager.default.contentsOfDirectory(
            at: Self.bundledRecipeDirectory,
            includingPropertiesForKeys: nil
        )
        .filter { $0.pathExtension == "json" }
        XCTAssertFalse(recipeURLs.isEmpty)

        let notV2 = try recipeURLs.compactMap { url -> String? in
            let data = try Data(contentsOf: url)
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return object?["schemaVersion"] as? Int == 2 ? nil : url.lastPathComponent
        }

        XCTAssertEqual(notV2.sorted(), [])
    }

    func testBundledRecipesHaveUniqueIDs() throws {
        let recipes = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [Self.bundledRecipeDirectory],
            userDirectoryURL: temporaryRecipeDirectory()
        ).load()

        let duplicateIDs = Dictionary(grouping: recipes, by: \.id).filter { $1.count > 1 }.keys.sorted()

        XCTAssertEqual(duplicateIDs, [])
    }

    func testBundledRecipesCoverScannedSelfInstalledApps() throws {
        let recipes = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [Self.bundledRecipeDirectory],
            userDirectoryURL: temporaryRecipeDirectory()
        ).load()

        let missingBundleIdentifiers = scannedSelfInstalledApps.compactMap { app in
            UpdateRecipeMatcher.bestRecipe(for: app, in: recipes, signatureReader: NoSignatureReader()) == nil
                ? app.bundleIdentifier
                : nil
        }

        XCTAssertEqual(missingBundleIdentifiers, [])
    }

    func testKnownPublicRecipesDeclareVersionSources() throws {
        let recipes = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [Self.bundledRecipeDirectory],
            userDirectoryURL: temporaryRecipeDirectory()
        ).load()
        let recipesByID = Dictionary(uniqueKeysWithValues: recipes.map { ($0.id, $0) })
        let expectedPublicRecipeIDs = [
            "com.yetone.alma",
            "ai.storyteller.craft-anything",
            "com.bot.pc.doubao",
            "com.google.GeminiMacOS",
            "sh.kero",
            "com.oteam.super-ai",
            "com.egoist.pulse",
            "com.utmapp.UTM",
            "com.openai.codex",
            "com.google.android.studio",
            "com.google.Chrome",
            "com.microsoft.edgemac",
            "com.tencent.qq",
            "com.tencent.Lemon",
            "com.tencent.xinWeChat",
            "dev.warp.Warp-Stable",
            "com.todesktop.241012ess7yxs0e",
            "com.xingyuzhong.deepseekgui",
            "com.ccswitch.desktop",
            "party.mihomo.app",
            "app.omlx",
            "com.docker.docker",
            "com.jgraph.drawio.desktop",
            "download.mkvtoolnix.MKVToolNix",
            "com.openworker.desktop",
            "org.openscad.OpenSCAD",
            "org.torproject.torbrowser",
            "dev.kiro.desktop",
            "com.amazon.codewhisperer",
            "com.amazon.kiro.crew",
            "com.crisp.app",
            "com.tencent.workbuddy.mac",
            "com.work.pc.doubao",
            "com.anthropic.claudefordesktop",
            "com.baidu.BaiduNetdisk-mac",
            "com.agentskills.desktop",
            "com.kingsoft.wpsoffice.mac",
            "com.autodesk.dls.streamer.scriptapp.Autodesk-Fusion",
            "com.autodesk.dls.streamer.scriptapp.Autodesk-Fusion-Service-Utility",
            "com.autodesk.dls.streamer.scriptapp.Remove-Autodesk-Fusion",
            "dev.kdrag0n.MacVirt",
            "com.netease.uuremote",
            "org.blenderfoundation.blender",
            "com.deepseek.dsh",
            "com.trae.app",
        ]

        let missingSources = expectedPublicRecipeIDs.filter { id in
            guard let recipe = recipesByID[id] else {
                return true
            }
            return recipe.source.isNone
        }

        XCTAssertEqual(missingSources, [])
    }

    func testBundledBlenderRecipeBuildsDownloadLinkOnOfficialHost() throws {
        let recipe = try bundledRecipe(id: "org.blenderfoundation.blender")
        let pageURL = "https://www.blender.org/download/"
        let html = """
        <a href="https://www.blender.org/download/release/Blender5.2/blender-5.2.3-macos-arm64.dmg">Download</a>
        """
        let runner = UpdateRecipeRunner(
            fetchData: { url in
                guard url.absoluteString == pageURL else { throw URLError(.badURL) }
                return Data(html.utf8)
            },
            architecture: .appleSilicon
        )

        let release = try runner.latestRelease(
            using: recipe,
            for: makeApp(name: "Blender", bundleIdentifier: "org.blenderfoundation.blender")
        )

        XCTAssertEqual(release?.latestVersion, "5.2.3")
        // www.blender.org 的链接是 HTML 中转页，下载地址必须指向真实的 dmg 主机。
        XCTAssertEqual(
            release?.packageURL,
            URL(string: "https://download.blender.org/release/Blender5.2/blender-5.2.3-macos-arm64.dmg")
        )
    }

    func testBundledDeepSeekHarnessRecipeReadsLatestReleaseTag() throws {
        let recipe = try bundledRecipe(id: "com.deepseek.dsh")
        let api = "https://api.github.com/repos/deepseek-ai/deepseek-harness/releases?per_page=1"
        let json = #"[{"tag_name":"dsh-v0.2.2-rc.1","prerelease":true}]"#
        let runner = UpdateRecipeRunner(
            fetchData: { url in
                guard url.absoluteString == api else { throw URLError(.badURL) }
                return Data(json.utf8)
            },
            architecture: .appleSilicon
        )

        let release = try runner.latestRelease(
            using: recipe,
            for: makeApp(name: "DeepSeek Harness", bundleIdentifier: "com.deepseek.dsh")
        )

        XCTAssertEqual(release?.latestVersion, "0.2.2-rc.1")
        XCTAssertEqual(
            release?.packageURL,
            URL(string: "https://download.deepseek.com/desktop/dsh-latest-macos-arm64.dmg")
        )
    }

    func testBundledAlmaAndOTeamRecipesSelectDiskImagesForBothArchitectures() throws {
        let cases = [
            ("com.yetone.alma", "https://updates.alma.now/latest-mac.yml", "0.4.704",
             "alma-0.4.704-mac-arm64", "alma-0.4.704-mac-x64"),
            ("com.oteam.super-ai", "https://oteam.kingsoft.com/electron/mac/latest-mac.yml", "3.10.38",
             "OTeam_3.10.38_arm64", "OTeam_3.10.38_x64"),
        ]

        for (id, feedURL, version, armName, intelName) in cases {
            let recipe = try bundledRecipe(id: id)
            // 上游 feed 同时列出两个架构的 zip 和 dmg，且顺序不固定。
            let feed = """
            version: \(version)
            files:
              - url: \(intelName).zip
              - url: \(armName).zip
              - url: \(intelName).dmg
              - url: \(armName).dmg
            path: \(intelName).zip
            """
            for architecture in [PackageTargetArchitecture.appleSilicon, .intel] {
                let runner = UpdateRecipeRunner(fetchData: { url in
                    guard url.absoluteString == feedURL else { throw URLError(.badURL) }
                    return Data(feed.utf8)
                }, architecture: architecture)
                let release = try runner.latestRelease(
                    using: recipe, for: makeApp(name: recipe.name, bundleIdentifier: id)
                )
                let filename = architecture == .appleSilicon ? armName : intelName
                XCTAssertEqual(release?.latestVersion, version, id)
                XCTAssertEqual(
                    release?.packageURL,
                    URL(string: filename + ".dmg", relativeTo: URL(string: feedURL))?.absoluteURL,
                    id
                )
            }
        }
    }

    func testBundledCraftAnythingRecipeExcludesCLIAndWebArchives() throws {
        let recipe = try bundledRecipe(id: "ai.storyteller.craft-anything")
        let baseURL = "https://github.com/storytold/craft-anything/releases/download/v0.6.1/"
        let json = """
        {"tag_name":"v0.6.1","assets":[
          {"browser_download_url":"\(baseURL)craft-anything-cli-0.6.1-macos-universal.zip"},
          {"browser_download_url":"\(baseURL)craft-anything-web-0.6.1.zip"},
          {"browser_download_url":"\(baseURL)craft-anything-0.6.1-macos-universal.dmg"}
        ]}
        """
        for architecture in [PackageTargetArchitecture.appleSilicon, .intel] {
            let runner = UpdateRecipeRunner(fetchData: { url in
                guard url.absoluteString == "https://api.github.com/repos/storytold/craft-anything/releases/latest"
                else { throw URLError(.badURL) }
                return Data(json.utf8)
            }, architecture: architecture)
            let release = try runner.latestRelease(
                using: recipe, for: makeApp(name: recipe.name, bundleIdentifier: recipe.id)
            )
            XCTAssertEqual(release?.latestVersion, "0.6.1")
            XCTAssertEqual(release?.packageURL, URL(string: baseURL + "craft-anything-0.6.1-macos-universal.dmg"))
        }
    }

    func testBundledTorBrowserRecipeChecksVersionWithoutContactingTorHosts() throws {
        let recipe = try bundledRecipe(id: "org.torproject.torbrowser")
        let packageURL = "https://www.torproject.org/dist/torbrowser/16.0.1/tor-browser-macos-16.0.1.dmg"
        let sha256 = "f7c1f995969e6588a770d2096591ac397cd2cbb8a85b8c0c30ec206290ec2b90"
        let json = """
        {"version":"16.0.1","url":"\(packageURL)","sha256":"\(sha256)"}
        """
        for architecture in [PackageTargetArchitecture.appleSilicon, .intel] {
            let runner = UpdateRecipeRunner(fetchData: { url in
                guard url.absoluteString == "https://formulae.brew.sh/api/cask/tor-browser.json"
                else { throw URLError(.secureConnectionFailed) }
                return Data(json.utf8)
            }, architecture: architecture)
            let release = try XCTUnwrap(runner.latestRelease(
                using: recipe, for: makeApp(name: recipe.name, bundleIdentifier: recipe.id)
            ))

            XCTAssertEqual(release.latestVersion, "16.0.1")
            XCTAssertEqual(release.packageURL, URL(string: packageURL))
            XCTAssertEqual(release.sha256, sha256)
        }
    }

    private func bundledRecipe(id: String) throws -> UpdateRecipe {
        let recipes = try FileUpdateRecipeStore(
            builtInDirectoryURLs: [Self.bundledRecipeDirectory],
            userDirectoryURL: temporaryRecipeDirectory()
        ).load()
        return try XCTUnwrap(recipes.first { $0.id == id })
    }

    private var scannedSelfInstalledApps: [AppRecord] {
        [
            makeApp(name: "Alma", bundleIdentifier: "com.yetone.alma"),
            makeApp(name: "Craft Anything", bundleIdentifier: "ai.storyteller.craft-anything"),
            makeApp(name: "Doubao", bundleIdentifier: "com.bot.pc.doubao"),
            makeApp(name: "Gemini", bundleIdentifier: "com.google.GeminiMacOS"),
            makeApp(name: "Kero", bundleIdentifier: "sh.kero"),
            makeApp(name: "OTeam", bundleIdentifier: "com.oteam.super-ai"),
            makeApp(name: "Pulse", bundleIdentifier: "com.egoist.pulse"),
            makeApp(name: "UTM", bundleIdentifier: "com.utmapp.UTM"),
            makeApp(name: "Android Studio", bundleIdentifier: "com.google.android.studio"),
            makeApp(name: "AppCleaner", bundleIdentifier: "net.freemacsoft.AppCleaner"),
            makeApp(name: "Autodesk Fusion", bundleIdentifier: "com.autodesk.dls.streamer.scriptapp.Autodesk-Fusion"),
            makeApp(
                name: "Autodesk Fusion Service Utility",
                bundleIdentifier: "com.autodesk.dls.streamer.scriptapp.Autodesk-Fusion-Service-Utility"
            ),
            makeApp(name: "Avast", bundleIdentifier: "com.avast.AAFM"),
            makeApp(name: "BaiduNetdisk_mac", bundleIdentifier: "com.baidu.BaiduNetdisk-mac"),
            makeApp(name: "Bambu Studio", bundleIdentifier: "com.bambulab.bambu-studio"),
            makeApp(name: "BetterDisplay", bundleIdentifier: "pro.betterdisplay.BetterDisplay"),
            makeApp(name: "BetterTouchTool", bundleIdentifier: "com.hegenberg.BetterTouchTool"),
            makeApp(name: "Beyond Compare", bundleIdentifier: "com.ScooterSoftware.BeyondCompare"),
            makeApp(name: "BLEUnlock", bundleIdentifier: "jp.sone.BLEUnlock"),
            makeApp(name: "CC Switch", bundleIdentifier: "com.ccswitch.desktop"),
            makeApp(name: "Cherry Studio", bundleIdentifier: "com.kangfenmao.CherryStudio"),
            makeApp(name: "Clash Verge", bundleIdentifier: "io.github.clash-verge-rev.clash-verge-rev"),
            makeApp(name: "Clash Party", bundleIdentifier: "party.mihomo.app"),
            makeApp(name: "Claude", bundleIdentifier: "com.anthropic.claudefordesktop"),
            makeApp(name: "Claude Code URL Handler", bundleIdentifier: "com.anthropic.claude-code-url-handler"),
            makeApp(name: "CocosDashboard", bundleIdentifier: "com.cocos.dashboard"),
            makeApp(name: "Code", bundleIdentifier: "com.microsoft.VSCode"),
            makeApp(name: "Codex", bundleIdentifier: "com.openai.codex"),
            makeApp(name: "Codex Provider Switch", bundleIdentifier: "local.codex-provider-switch"),
            makeApp(name: "com.avast.av.uninstaller", bundleIdentifier: "com.avast.av.uninstaller"),
            makeApp(name: "ComfyUI", bundleIdentifier: "com.todesktop.241012ess7yxs0e"),
            makeApp(name: "CoolEmby", bundleIdentifier: "dev.coolmby.coolemby"),
            makeApp(name: "CoolMega", bundleIdentifier: "com.futuredream.coolmega"),
            makeApp(name: "CrossOver", bundleIdentifier: "com.codeweavers.CrossOver"),
            makeApp(name: "Crisp", bundleIdentifier: "com.crisp.app"),
            makeApp(name: "Devin", bundleIdentifier: "com.exafunction.windsurf"),
            makeApp(name: "Docker", bundleIdentifier: "com.docker.docker"),
            makeApp(name: "DoubaoWork", bundleIdentifier: "com.work.pc.doubao"),
            makeApp(name: "draw.io", bundleIdentifier: "com.jgraph.drawio.desktop"),
            makeApp(name: "FlClash", bundleIdentifier: "com.follow.clash"),
            makeApp(name: "Fork", bundleIdentifier: "com.DanPristupov.Fork"),
            makeApp(name: "Ghostty", bundleIdentifier: "com.mitchellh.ghostty"),
            makeApp(name: "Godot", bundleIdentifier: "org.godotengine.godot"),
            makeApp(name: "Google Chrome", bundleIdentifier: "com.google.Chrome"),
            makeApp(name: "IINA", bundleIdentifier: "com.colliderli.iina"),
            makeApp(name: "iTerm2", bundleIdentifier: "com.googlecode.iterm2"),
            makeApp(name: "Keka", bundleIdentifier: "com.aone.keka"),
            makeApp(name: "Kiro CLI", bundleIdentifier: "com.amazon.codewhisperer"),
            makeApp(name: "Kiro Crew", bundleIdentifier: "com.amazon.kiro.crew"),
            makeApp(name: "Kun", bundleIdentifier: "com.xingyuzhong.deepseekgui"),
            makeApp(name: "Lark", bundleIdentifier: "com.electron.lark"),
            makeApp(name: "LlamaBarnNG", bundleIdentifier: "app.llamabarnng.LlamaBarnNG"),
            makeApp(name: "Microsoft Edge", bundleIdentifier: "com.microsoft.edgemac"),
            makeApp(name: "MKVToolNix", bundleIdentifier: "download.mkvtoolnix.MKVToolNix"),
            makeApp(name: "modelQL", bundleIdentifier: "com.dengpeng.modelQL"),
            makeApp(name: "Obsidian", bundleIdentifier: "md.obsidian"),
            makeApp(name: "Ollama", bundleIdentifier: "com.electron.ollama"),
            makeApp(name: "oMLX", bundleIdentifier: "app.omlx"),
            makeApp(name: "OpenSCAD", bundleIdentifier: "org.openscad.OpenSCAD"),
            makeApp(name: "OpenWorker", bundleIdentifier: "com.openworker.desktop"),
            makeApp(name: "pcsuite", bundleIdentifier: "com.vivo.pcsuite"),
            makeApp(name: "Pen", bundleIdentifier: "dev.pencil.desktop"),
            makeApp(name: "QQ", bundleIdentifier: "com.tencent.qq"),
            makeApp(name: "Remove Autodesk Fusion", bundleIdentifier: "com.autodesk.dls.streamer.scriptapp.Remove-Autodesk-Fusion"),
            makeApp(name: "skills-manager", bundleIdentifier: "com.agentskills.desktop"),
            makeApp(name: "Sniffnet", bundleIdentifier: "io.github.gyulyvgc.sniffnet"),
            makeApp(name: "Stats", bundleIdentifier: "eu.exelban.Stats"),
            makeApp(name: "Sword Shield Dog Test", bundleIdentifier: "com.test.dog"),
            makeApp(name: "Synergy", bundleIdentifier: "com.symless.synergy"),
            makeApp(name: "Tabbit", bundleIdentifier: "com.tabbit-ai.Tabbit"),
            makeApp(name: "Tabby", bundleIdentifier: "org.tabby"),
            makeApp(name: "Telegram", bundleIdentifier: "ru.keepcoder.Telegram"),
            makeApp(name: "Tencent Lemon", bundleIdentifier: "com.tencent.Lemon"),
            makeApp(name: "TRAE SOLO", bundleIdentifier: "com.trae.solo.app"),
            makeApp(name: "Transmit", bundleIdentifier: "com.panic.Transmit"),
            makeApp(name: "Typeless", bundleIdentifier: "now.typeless.desktop"),
            makeApp(name: "Unsloth Studio", bundleIdentifier: "ai.unsloth.studio"),
            makeApp(name: "v2rayN", bundleIdentifier: "2dust.v2rayN"),
            makeApp(name: "VoiceInput", bundleIdentifier: "com.voiceinput.app"),
            makeApp(name: "Warp", bundleIdentifier: "dev.warp.Warp-Stable"),
            makeApp(name: "WeChat", bundleIdentifier: "com.tencent.xinWeChat"),
            makeApp(name: "WorkBuddy", bundleIdentifier: "com.tencent.workbuddy.mac"),
            makeApp(name: "wpsoffice", bundleIdentifier: "com.kingsoft.wpsoffice.mac"),
            makeApp(name: "xiezuo", bundleIdentifier: "com.kingsoft.xiezuo"),
        ]
    }

    private func makeApp(name: String, bundleIdentifier: String) -> AppRecord {
        AppRecord(
            id: bundleIdentifier,
            name: name,
            bundleIdentifier: bundleIdentifier,
            shortVersion: "1.0",
            buildVersion: nil,
            path: URL(fileURLWithPath: "/Applications/\(name).app"),
            sizeBytes: 1,
            installSource: .manual(reason: "unknown")
        )
    }

    private func temporaryRecipeDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private static var bundledRecipeDirectory: URL {
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("Resources/UpdateRecipes", isDirectory: true)
    }
}

private struct NoSignatureReader: CodeSignatureReading {
    func teamIdentifier(at appURL: URL) -> String? { nil }
}
