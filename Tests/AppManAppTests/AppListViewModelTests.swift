import XCTest
@testable import AppManApp
import AppManCore

final class AppListViewModelTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = IsolatedSupportDirectory.install
    }

    func testMultipartByteRangesSplitFileIntoFiveContinuousParts() {
        XCTAssertEqual(
            multipartByteRanges(totalBytes: 13, partCount: 5),
            [
                DownloadByteRange(lowerBound: 0, upperBound: 1),
                DownloadByteRange(lowerBound: 2, upperBound: 4),
                DownloadByteRange(lowerBound: 5, upperBound: 6),
                DownloadByteRange(lowerBound: 7, upperBound: 9),
                DownloadByteRange(lowerBound: 10, upperBound: 12),
            ]
        )
    }

    func testMultipartByteRangesDoNotCreateEmptyParts() {
        XCTAssertEqual(
            multipartByteRanges(totalBytes: 3, partCount: 5),
            [
                DownloadByteRange(lowerBound: 0, upperBound: 0),
                DownloadByteRange(lowerBound: 1, upperBound: 1),
                DownloadByteRange(lowerBound: 2, upperBound: 2),
            ]
        )
    }

    func testScanMergeKeepsCachedUpdateInfoForSamePath() {
        let updateURL = URL(string: "https://example.com/Alpha.dmg")!
        let cached = makeRecord(
            path: "/Applications/Alpha.app",
            updateStatus: .updateAvailable(installedVersion: "1.0", latestVersion: "2.0"),
            updateURL: updateURL,
            updateURLIsDirectDownload: true,
            updatePackageSHA256: "abc123"
        )
        let scanned = makeRecord(path: "/Applications/Alpha.app", updateStatus: .notChecked)

        let merged = AppListViewModel.mergingCachedUpdateInfo([scanned], with: [cached])

        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(
            merged[0].updateStatus,
            .updateAvailable(installedVersion: "1.0", latestVersion: "2.0")
        )
        XCTAssertEqual(merged[0].updateURL, updateURL)
        XCTAssertTrue(merged[0].updateURLIsDirectDownload)
        XCTAssertEqual(merged[0].updatePackageSHA256, "abc123")
    }

    func testScanMergeLeavesNewAppsNotChecked() {
        let cached = makeRecord(path: "/Applications/Alpha.app")
        let scanned = makeRecord(path: "/Applications/Beta.app")

        let merged = AppListViewModel.mergingCachedUpdateInfo([scanned], with: [cached])

        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].path, URL(fileURLWithPath: "/Applications/Beta.app"))
        XCTAssertEqual(merged[0].updateStatus, .notChecked)
    }

    func testScanMergeDropsRecordsThatNoLongerExist() {
        let cached = makeRecord(
            path: "/Applications/Alpha.app",
            updateStatus: .updateAvailable(installedVersion: "1.0", latestVersion: "2.0")
        )

        let merged = AppListViewModel.mergingCachedUpdateInfo([], with: [cached])

        XCTAssertTrue(merged.isEmpty)
    }

    @MainActor
    func testQueuedUpdatesRunSeriallyAndReportPosition() async throws {
        let (viewModel, gate, cleanup) = try makeQueueViewModel()
        defer { cleanup() }
        let appA = makeQueuedApp("QueueA")
        let appB = makeQueuedApp("QueueB")

        let taskA = Task { await viewModel.update(appA) { _ in } }
        await gate.waitForStart("QueueA")
        XCTAssertEqual(viewModel.updateQueueSummary, UpdateQueueSummary(position: 1, total: 1))
        XCTAssertEqual(viewModel.updatingAppName, "QueueA")

        let taskB = Task { await viewModel.update(appB) { _ in } }
        await waitUntil { viewModel.updateQueueSummary?.total == 2 }
        XCTAssertEqual(viewModel.updateQueueSummary, UpdateQueueSummary(position: 1, total: 2))
        XCTAssertEqual(viewModel.updatingAppName, "QueueA")
        XCTAssertEqual(viewModel.updatingAppPath, appA.path)
        XCTAssertEqual(viewModel.queuedApps.map(\.name), ["QueueB"])

        await gate.finish("QueueA")
        await gate.waitForStart("QueueB")
        await waitUntil { viewModel.updatingAppName == "QueueB" }
        XCTAssertEqual(viewModel.updateQueueSummary, UpdateQueueSummary(position: 2, total: 2))
        XCTAssertEqual(viewModel.updatingAppName, "QueueB")
        XCTAssertEqual(viewModel.updatingAppPath, appB.path)
        XCTAssertTrue(viewModel.queuedApps.isEmpty)

        await gate.finish("QueueB")
        await taskA.value
        await taskB.value

        XCTAssertNil(viewModel.updateQueueSummary)
        XCTAssertNil(viewModel.updatingAppName)
        let startedOrder = await gate.startedOrder()
        XCTAssertEqual(startedOrder, ["QueueA", "QueueB"])
        XCTAssertNil(viewModel.errorMessage)
    }

    @MainActor
    func testDuplicateQueuedUpdateIsIgnored() async throws {
        let (viewModel, gate, cleanup) = try makeQueueViewModel()
        defer { cleanup() }
        let app = makeQueuedApp("QueueA")

        let task = Task { await viewModel.update(app) { _ in } }
        await gate.waitForStart("QueueA")
        await viewModel.update(app) { _ in }
        await gate.finish("QueueA")
        await task.value

        let startedOrder = await gate.startedOrder()
        XCTAssertEqual(startedOrder, ["QueueA"])
    }

    @MainActor
    func testFailedUpdateContinuesQueueAndSummarizes() async throws {
        let (viewModel, gate, cleanup) = try makeQueueViewModel()
        defer { cleanup() }
        let appFail = makeQueuedApp("QueueFail")
        let appB = makeQueuedApp("QueueB")

        let taskFail = Task { await viewModel.update(appFail) { _ in } }
        await gate.waitForStart("QueueFail")
        let taskB = Task { await viewModel.update(appB) { _ in } }
        await waitUntil { viewModel.updateQueueSummary?.total == 2 }

        await gate.finish("QueueFail")
        await gate.waitForStart("QueueB")
        XCTAssertEqual(viewModel.updateQueueSummary, UpdateQueueSummary(position: 2, total: 2))

        await gate.finish("QueueB")
        await taskFail.value
        await taskB.value

        let startedOrder = await gate.startedOrder()
        XCTAssertEqual(startedOrder, ["QueueFail", "QueueB"])
        XCTAssertTrue(viewModel.errorMessage?.contains("QueueFail") == true)
        XCTAssertNil(viewModel.downloadFailurePrompt)
    }

    @MainActor
    func testCancelUpdateOnlyCancelsCurrentTaskAndContinuesQueue() async throws {
        let (viewModel, gate, cleanup) = try makeQueueViewModel()
        defer { cleanup() }
        let appA = makeQueuedApp("QueueA")
        let appB = makeQueuedApp("QueueB")
        let appC = makeQueuedApp("QueueC")

        let taskA = Task { await viewModel.update(appA) { _ in } }
        await gate.waitForStart("QueueA")
        let taskB = Task { await viewModel.update(appB) { _ in } }
        let taskC = Task { await viewModel.update(appC) { _ in } }
        await waitUntil { viewModel.updateQueueSummary?.total == 3 }

        viewModel.cancelUpdate()
        await gate.waitForStart("QueueB")
        XCTAssertEqual(viewModel.updatingAppName, "QueueB")
        XCTAssertEqual(viewModel.queuedApps.map(\.name), ["QueueC"])

        await gate.finish("QueueB")
        await gate.waitForStart("QueueC")
        await gate.finish("QueueC")
        await taskA.value
        await taskB.value
        await taskC.value

        let startedOrder = await gate.startedOrder()
        XCTAssertEqual(startedOrder, ["QueueA", "QueueB", "QueueC"])
        XCTAssertNil(viewModel.updateQueueSummary)
        XCTAssertEqual(viewModel.statusMessage, "已取消下载")
        XCTAssertNil(viewModel.errorMessage)
    }

    @MainActor
    func testCancelAllUpdatesClearsQueuedTasks() async throws {
        let (viewModel, gate, cleanup) = try makeQueueViewModel()
        defer { cleanup() }
        let appA = makeQueuedApp("QueueA")
        let appB = makeQueuedApp("QueueB")

        let taskA = Task { await viewModel.update(appA) { _ in } }
        await gate.waitForStart("QueueA")
        let taskB = Task { await viewModel.update(appB) { _ in } }
        await waitUntil { viewModel.updateQueueSummary?.total == 2 }

        viewModel.cancelAllUpdates()
        await gate.finish("QueueA")
        await taskA.value
        await taskB.value

        let startedOrder = await gate.startedOrder()
        XCTAssertEqual(startedOrder, ["QueueA"])
        XCTAssertNil(viewModel.updateQueueSummary)
    }

    @MainActor
    func testUpdateAllEnqueuesAllAvailableUpdates() async throws {
        let (viewModel, gate, cleanup) = try makeQueueViewModel()
        defer { cleanup() }
        let appA = makeQueuedApp("QueueA")
        let appB = makeQueuedApp("QueueB")
        viewModel.replaceAppsForTesting([appA, appB])

        let task = Task { await viewModel.updateAll { _ in } }
        await gate.waitForStart("QueueA")
        XCTAssertEqual(viewModel.updateQueueSummary, UpdateQueueSummary(position: 1, total: 2))

        await gate.finish("QueueA")
        await gate.waitForStart("QueueB")
        await waitUntil { viewModel.updatingAppName == "QueueB" }
        XCTAssertEqual(viewModel.updateQueueSummary, UpdateQueueSummary(position: 2, total: 2))

        await gate.finish("QueueB")
        await task.value

        let startedOrder = await gate.startedOrder()
        XCTAssertEqual(startedOrder, ["QueueA", "QueueB"])
        XCTAssertNil(viewModel.updateQueueSummary)
    }

    func testRecommendedMultipartPartCountScalesWithFileSize() {
        XCTAssertEqual(recommendedMultipartPartCount(for: 128 * 1024), 1)
        XCTAssertEqual(recommendedMultipartPartCount(for: 512 * 1024), 5)
        XCTAssertEqual(recommendedMultipartPartCount(for: 2 * 1024 * 1024), 5)
        XCTAssertEqual(recommendedMultipartPartCount(for: 16 * 1024 * 1024), 8)
        XCTAssertEqual(recommendedMultipartPartCount(for: 200 * 1024 * 1024), 8)
    }

    @MainActor
    func testNextQueuedAppStartsDownloadingWhileCurrentAppInstalls() async throws {
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let appA = makeQueuedApp("PipeA")
        let appB = makeQueuedApp("PipeB")
        let downloadGate = DownloadGate()
        let installEntered = DispatchSemaphore(value: 0)
        let allowInstallFinish = DispatchSemaphore(value: 0)

        let installer = StubDownloadedAppInstaller(result: .requiresManualInstallation) { _, app in
            if app.name == "PipeA" {
                installEntered.signal()
                allowInstallFinish.wait()
            }
        }
        let viewModel = AppListViewModel(
            downloadedAppInstaller: installer,
            fileManager: .default,
            downloadsDirectory: temporaryDirectory,
            downloadData: { url, reportProgress in
                let name = url.deletingPathExtension().lastPathComponent
                await downloadGate.markStarted(name)
                await reportProgress(DownloadProgress(bytesReceived: 512, totalBytes: 1024))
                try await downloadGate.waitForFinish(name)
                return Data("package".utf8)
            },
            openDownloadedPackage: { _ in }
        )
        viewModel.replaceAppsForTesting([appA, appB])

        let updateTask = Task { await viewModel.updateAll { _ in } }
        await downloadGate.waitForStart("PipeA")
        await downloadGate.finish("PipeA")

        // 等待 PipeA 进入安装阶段，并验证 PipeB 已在后台开始下载。
        await Task.detached { installEntered.wait() }.value
        await downloadGate.waitForStart("PipeB")
        XCTAssertEqual(viewModel.updatingAppName, "PipeA")
        await waitUntil { viewModel.backgroundDownloadText?.contains("PipeB") == true }
        XCTAssertTrue(viewModel.backgroundDownloadText?.contains("PipeB") == true)

        // 后台下载在 PipeA 安装期间即可完成。
        await downloadGate.finish("PipeB")
        allowInstallFinish.signal()
        await updateTask.value

        let startedOrder = await downloadGate.startedOrder()
        XCTAssertEqual(startedOrder, ["PipeA", "PipeB"])
        XCTAssertNil(viewModel.backgroundDownloadText)
        XCTAssertNil(viewModel.updateQueueSummary)
    }

    @MainActor
    func testCancelAllUpdatesCancelsInFlightBackgroundPrefetch() async throws {
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let appA = makeQueuedApp("PipeA")
        let appB = makeQueuedApp("PipeB")
        let downloadGate = DownloadGate()
        let installEntered = DispatchSemaphore(value: 0)
        let allowInstallFinish = DispatchSemaphore(value: 0)

        let installer = StubDownloadedAppInstaller(result: .requiresManualInstallation) { _, app in
            if app.name == "PipeA" {
                installEntered.signal()
                allowInstallFinish.wait()
            }
        }
        let viewModel = AppListViewModel(
            downloadedAppInstaller: installer,
            fileManager: .default,
            downloadsDirectory: temporaryDirectory,
            downloadData: { url, _ in
                let name = url.deletingPathExtension().lastPathComponent
                await downloadGate.markStarted(name)
                try await downloadGate.waitForFinish(name)
                return Data("package".utf8)
            },
            openDownloadedPackage: { _ in }
        )
        viewModel.replaceAppsForTesting([appA, appB])

        let updateTask = Task { await viewModel.updateAll { _ in } }
        await downloadGate.waitForStart("PipeA")
        await downloadGate.finish("PipeA")
        await Task.detached { installEntered.wait() }.value
        await downloadGate.waitForStart("PipeB")

        viewModel.cancelAllUpdates()
        allowInstallFinish.signal()
        await updateTask.value

        XCTAssertNil(viewModel.backgroundDownloadText)
        XCTAssertNil(viewModel.updateQueueSummary)
    }

    @MainActor
    func testLaunchRefreshChecksUpdatesWhenIntervalElapsed() async throws {
        let (viewModel, checker, store, cleanup) = try makeLaunchRefreshViewModel(
            preferences: AppPreferences(
                autoScanIntervalDays: 7,
                lastFullScanAt: Date().addingTimeInterval(-8 * 86_400)
            )
        )
        defer { cleanup() }

        await viewModel.runLaunchRefreshIfNeeded()

        XCTAssertEqual(checker.batchSizes.count, 1)
        let saved = try store.load()
        XCTAssertNotNil(saved.lastFullScanAt)
        XCTAssertGreaterThan(saved.lastFullScanAt ?? .distantPast, Date().addingTimeInterval(-60))
    }

    @MainActor
    func testLaunchRefreshSkipsWhenIntervalNotElapsed() async throws {
        let lastScan = Date().addingTimeInterval(-2 * 86_400)
        let (viewModel, checker, store, cleanup) = try makeLaunchRefreshViewModel(
            preferences: AppPreferences(autoScanIntervalDays: 7, lastFullScanAt: lastScan),
            seedCache: true
        )
        defer { cleanup() }

        await viewModel.runLaunchRefreshIfNeeded()

        XCTAssertTrue(checker.batchSizes.isEmpty)
        XCTAssertEqual(try store.load().lastFullScanAt, lastScan)
    }

    @MainActor
    func testLaunchRefreshSkipsWhenIntervalIsZero() async throws {
        let (viewModel, checker, _, cleanup) = try makeLaunchRefreshViewModel(
            preferences: AppPreferences(autoScanIntervalDays: 0, lastFullScanAt: nil),
            seedCache: true
        )
        defer { cleanup() }

        await viewModel.runLaunchRefreshIfNeeded()

        XCTAssertTrue(checker.batchSizes.isEmpty)
    }

    @MainActor
    func testLaunchRefreshWithoutCacheScansAndChecksEvenWhenNotDue() async throws {
        let (viewModel, checker, _, cleanup) = try makeLaunchRefreshViewModel(
            preferences: AppPreferences(
                autoScanIntervalDays: 7,
                lastFullScanAt: Date().addingTimeInterval(-86_400)
            )
        )
        defer { cleanup() }
        XCTAssertFalse(viewModel.hasCachedApps)

        await viewModel.runLaunchRefreshIfNeeded()

        XCTAssertEqual(viewModel.apps.count, 1)
        XCTAssertEqual(checker.batchSizes.count, 1)
    }

    @MainActor
    func testLaunchRefreshWithoutCacheOnlyScansWhenAutoCheckDisabled() async throws {
        let (viewModel, checker, _, cleanup) = try makeLaunchRefreshViewModel(
            preferences: AppPreferences(autoScanIntervalDays: 0, lastFullScanAt: nil)
        )
        defer { cleanup() }

        await viewModel.runLaunchRefreshIfNeeded()

        XCTAssertEqual(viewModel.apps.count, 1)
        XCTAssertTrue(checker.batchSizes.isEmpty)
    }

    @MainActor
    func testSettingIntervalPersistsAndClampsNegativeValues() async throws {
        let (viewModel, _, store, cleanup) = try makeLaunchRefreshViewModel(
            preferences: AppPreferences(autoScanIntervalDays: 7, lastFullScanAt: nil)
        )
        defer { cleanup() }

        viewModel.setAutoScanIntervalDays(14)
        XCTAssertEqual(try store.load().autoScanIntervalDays, 14)

        viewModel.setAutoScanIntervalDays(-3)
        XCTAssertEqual(viewModel.autoScanIntervalDays, 0)
        XCTAssertEqual(try store.load().autoScanIntervalDays, 0)
    }

    @MainActor
    private func makeLaunchRefreshViewModel(
        preferences: AppPreferences,
        seedCache: Bool = false
    ) throws -> (AppListViewModel, BatchRecordingUpdateChecker, AppPreferencesStore, () -> Void) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let scanRoot = root.appendingPathComponent("Applications", isDirectory: true)
        let appURL = scanRoot.appendingPathComponent("Sample.app", isDirectory: true)
        let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": "com.example.sample",
            "CFBundleName": "Sample",
            "CFBundleShortVersionString": "1.0"
        ]
        try (plist as NSDictionary).write(to: contents.appendingPathComponent("Info.plist"))

        let store = AppPreferencesStore(storeURL: root.appendingPathComponent("preferences.json"))
        try store.save(preferences)
        let cache = AppRecordCache(cacheURL: root.appendingPathComponent("apps-cache.json"))
        if seedCache {
            try cache.save([makeRecord(path: appURL.path)])
        }
        let checker = BatchRecordingUpdateChecker()
        let viewModel = AppListViewModel(
            scanner: AppScanner(scanRoots: [scanRoot]),
            installSourceResolver: InstallSourceResolver(
                homebrewDetector: NoHomebrewDetector(),
                macAppStoreDetector: NoAppStoreDetector(),
                sparkleFeedDetector: NoSparkleDetector()
            ),
            updateChecker: checker,
            appCache: cache,
            ignoreListStore: UpdateIgnoreListStore(storeURL: root.appendingPathComponent("ignored.json")),
            preferencesStore: store
        )
        return (viewModel, checker, store, { try? FileManager.default.removeItem(at: root) })
    }

    private func makeQueuedApp(_ name: String) -> AppRecord {
        makeRecord(
            path: "/Applications/\(name).app",
            updateStatus: .updateAvailable(installedVersion: "1.0", latestVersion: "2.0"),
            updateURL: URL(string: "https://example.com/\(name).zip")!,
            updateURLIsDirectDownload: true
        )
    }

    @MainActor
    private func makeQueueViewModel() throws -> (AppListViewModel, DownloadGate, () -> Void) {
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let gate = DownloadGate()
        let viewModel = AppListViewModel(
            downloadedAppInstaller: StubDownloadedAppInstaller(result: .requiresManualInstallation),
            fileManager: .default,
            downloadsDirectory: temporaryDirectory,
            downloadData: { url, _ in
                let name = url.deletingPathExtension().lastPathComponent
                await gate.markStarted(name)
                try await gate.waitForFinish(name)
                if name == "QueueFail" {
                    throw URLError(.timedOut)
                }
                return Data("package".utf8)
            },
            openDownloadedPackage: { _ in }
        )
        return (viewModel, gate, {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        })
    }

    private func makeRecord(
        path: String,
        updateStatus: AppUpdateStatus = .notChecked,
        updateURL: URL? = nil,
        updateURLIsDirectDownload: Bool = false,
        updatePackageSHA256: String? = nil
    ) -> AppRecord {
        AppRecord(
            id: path,
            name: URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent,
            bundleIdentifier: nil,
            shortVersion: "1.0",
            buildVersion: "1",
            path: URL(fileURLWithPath: path),
            sizeBytes: 0,
            updateStatus: updateStatus,
            updateURL: updateURL,
            updateURLIsDirectDownload: updateURLIsDirectDownload,
            updatePackageSHA256: updatePackageSHA256
        )
    }

    @MainActor
    func testCheckAllUpdatesShowsCompletedProgress() async throws {
        let (apps, cleanup) = try makeExistingManualApps(ids: ["one", "two", "three"])
        defer { cleanup() }
        let checker = StepwiseUpdateChecker()
        let viewModel = AppListViewModel(
            updateChecker: checker,
            appCache: AppRecordCache(cacheURL: temporaryCacheURL(), fileManager: .default)
        )
        viewModel.replaceAppsForTesting(apps)

        let checkTask = Task {
            await viewModel.checkUpdates()
        }

        await checker.waitUntilStarted(count: 1)
        checker.finishNext()
        await waitUntil {
            viewModel.updateProgressText == "正在检查更新... (1/3)"
        }
        XCTAssertEqual(viewModel.updateProgressText, "正在检查更新... (1/3)")

        checker.finishNext()
        await waitUntil {
            viewModel.updateProgressText == "正在检查更新... (2/3)"
        }
        XCTAssertEqual(viewModel.updateProgressText, "正在检查更新... (2/3)")

        checker.finishNext()
        await checkTask.value

        XCTAssertNil(viewModel.updateProgressText)
        XCTAssertFalse(viewModel.isCheckingUpdates)
    }

    @MainActor
    func testCheckAllUpdatesUsesInjectedCheckerInOneBatch() async throws {
        let (apps, cleanup) = try makeExistingManualApps(ids: ["one", "two", "three"])
        defer { cleanup() }
        let checker = BatchRecordingUpdateChecker()
        let viewModel = AppListViewModel(
            updateChecker: checker,
            appCache: AppRecordCache(cacheURL: temporaryCacheURL(), fileManager: .default)
        )
        viewModel.replaceAppsForTesting(apps)

        await viewModel.checkUpdates()

        XCTAssertEqual(checker.batchSizes, [3])
        XCTAssertEqual(viewModel.apps.map(\.updateStatus), [.upToDate, .upToDate, .upToDate])
    }

    @MainActor
    func testLaunchMaintenanceReportsCorruptAndArchivesStaleUserRecipes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let builtIn = root.appendingPathComponent("builtin", isDirectory: true)
        let user = root.appendingPathComponent("user", isDirectory: true)
        try FileManager.default.createDirectory(at: builtIn, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func recipeJSON(revision: Int, baseRevision: String) -> String {
            """
            {"schemaVersion":2,"id":"com.example.A","name":"A","revision":\(revision),"baseRevision":\(baseRevision),
             "notes":null,"match":{"bundleIdentifier":"com.example.A","appName":null,"teamIdentifier":null},
             "installedVersion":null,"source":{"type":"none","reason":"noPublicChannel"},
             "packageURL":null,"updatePageURL":null}
            """
        }
        try recipeJSON(revision: 3, baseRevision: "null").write(to: builtIn.appendingPathComponent("a.json"), atomically: true, encoding: .utf8)
        try recipeJSON(revision: 1, baseRevision: "2").write(to: user.appendingPathComponent("a.json"), atomically: true, encoding: .utf8)
        try "{ not json".write(to: user.appendingPathComponent("broken.json"), atomically: true, encoding: .utf8)

        let store = FileUpdateRecipeStore(builtInDirectoryURLs: [builtIn], userDirectoryURL: user)
        let legacy = LegacySelfUpdateSourceMigrator(legacyFileURL: root.appendingPathComponent("none.json"))
        let viewModel = AppListViewModel(
            appCache: AppRecordCache(cacheURL: temporaryCacheURL(), fileManager: .default),
            recipeStore: store,
            recipeMaintenance: RecipeMaintenance(legacyMigrator: legacy)
        )

        XCTAssertNil(viewModel.recipeLoadNotice, "视图出现之前不能发布提示，否则 alert 不会弹出")
        viewModel.presentPendingRecipeLoadNotice()
        let notice = try XCTUnwrap(viewModel.recipeLoadNotice)
        XCTAssertTrue(notice.contains("broken.json"))
        XCTAssertTrue(notice.contains("com.example.A"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: user.appendingPathComponent("a.json.stale").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: user.appendingPathComponent("a.json").path))
        XCTAssertEqual(try store.loadReport().staleOverrides, [])
    }

    @MainActor
    func testCheckFailurePreservesLastSuccessfulUpdateResult() async throws {
        let appURL = temporaryAppBundleURL(name: "Cached")
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: appURL.deletingLastPathComponent()) }
        var app = makeManualApp(id: "cached", path: appURL)
        app.updateStatus = .updateAvailable(installedVersion: "1.0", latestVersion: "2.0")
        app.updateURL = URL(string: "https://example.com/App-2.0-arm64.dmg")
        app.updateURLIsDirectDownload = true
        let viewModel = AppListViewModel(
            updateChecker: FailingResultUpdateChecker(),
            appCache: AppRecordCache(cacheURL: temporaryCacheURL(), fileManager: .default)
        )
        viewModel.replaceAppsForTesting([app])

        await viewModel.checkUpdates()

        XCTAssertEqual(viewModel.apps, [app])
    }

    @MainActor
    func testLaunchDropsCachedAppsThatNoLongerExist() throws {
        let existingAppURL = temporaryAppBundleURL(name: "Existing")
        let removedAppURL = temporaryAppBundleURL(name: "Removed")
        try FileManager.default.createDirectory(
            at: existingAppURL.appendingPathComponent("Contents", isDirectory: true),
            withIntermediateDirectories: true
        )
        let existingApp = makeManualApp(id: "existing", path: existingAppURL)
        let removedApp = makeManualApp(id: "removed", path: removedAppURL)
        let cache = AppRecordCache(cacheURL: temporaryCacheURL(), fileManager: .default)
        try cache.save([existingApp, removedApp])

        let viewModel = AppListViewModel(appCache: cache)

        XCTAssertEqual(viewModel.apps.map(\.path), [existingAppURL])
        XCTAssertEqual(try cache.load().map(\.path), [existingAppURL])
    }

    @MainActor
    func testLaunchDropsCachedAppsWithDuplicateBundleIdentifier() throws {
        let firstAppURL = temporaryAppBundleURL(name: "First")
        let secondAppURL = temporaryAppBundleURL(name: "Second")
        defer {
            try? FileManager.default.removeItem(at: firstAppURL.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: secondAppURL.deletingLastPathComponent())
        }
        try FileManager.default.createDirectory(
            at: firstAppURL.appendingPathComponent("Contents", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: secondAppURL.appendingPathComponent("Contents", isDirectory: true),
            withIntermediateDirectories: true
        )
        let firstApp = makeManualApp(id: "duplicate", path: firstAppURL)
        let secondApp = makeManualApp(id: "duplicate", path: secondAppURL)
        let cache = AppRecordCache(cacheURL: temporaryCacheURL(), fileManager: .default)
        try cache.save([firstApp, secondApp])

        let viewModel = AppListViewModel(appCache: cache)

        XCTAssertEqual(viewModel.apps.map(\.path), [firstAppURL])
        XCTAssertEqual(try cache.load().map(\.path), [firstAppURL])
    }

    @MainActor
    func testCheckAllUpdatesDropsCachedAppsThatNoLongerExist() async {
        let existingAppURL = temporaryAppBundleURL(name: "Existing")
        let removedAppURL = temporaryAppBundleURL(name: "Removed")
        try? FileManager.default.createDirectory(
            at: existingAppURL.appendingPathComponent("Contents", isDirectory: true),
            withIntermediateDirectories: true
        )
        let existingApp = makeManualApp(id: "existing", path: existingAppURL)
        let removedApp = makeManualApp(id: "removed", path: removedAppURL)
        let checker = BatchRecordingUpdateChecker()
        let cache = AppRecordCache(cacheURL: temporaryCacheURL(), fileManager: .default)
        let viewModel = AppListViewModel(updateChecker: checker, appCache: cache)
        viewModel.replaceAppsForTesting([existingApp, removedApp])

        await viewModel.checkUpdates()

        XCTAssertEqual(checker.batchSizes, [1])
        XCTAssertEqual(viewModel.apps.map(\.path), [existingAppURL])
        XCTAssertEqual((try? cache.load().map(\.path)), [existingAppURL])
    }

    @MainActor
    func testUninstallSucceedsWhenAppIsTrashedButRelatedItemFails() async throws {
        let appURL = temporaryAppBundleURL(name: "Clash Mi")
        let relatedURL = appURL.deletingLastPathComponent().appendingPathComponent("group.com.nebula.clashmi")
        let app = makeManualApp(id: "clash-mi", path: appURL)
        let cache = AppRecordCache(cacheURL: temporaryCacheURL(), fileManager: .default)
        try cache.save([app])
        let viewModel = AppListViewModel(
            appCache: cache,
            recycleItems: { urls in
                urls.filter { $0 == relatedURL }
            }
        )
        viewModel.replaceAppsForTesting([app])
        let candidates = [
            UninstallCandidate(url: appURL, name: "Clash Mi", kind: .application, sizeBytes: 1, isRequired: true),
            UninstallCandidate(url: relatedURL, name: relatedURL.lastPathComponent, kind: .groupContainer, sizeBytes: 1),
        ]

        let didUninstall = await viewModel.uninstall(app, candidates: candidates)

        XCTAssertTrue(didUninstall)
        XCTAssertTrue(viewModel.apps.isEmpty)
        XCTAssertEqual(try cache.load(), [])
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertEqual(
            viewModel.uninstallWarningMessage,
            "主程序已卸载，但以下关联项未能移到废纸篓：\n\n\(relatedURL.path)\n\n这些目录可能受到 macOS 隐私保护。请为 AppMan 授予“完全磁盘访问权限”后再清理。"
        )
    }

    @MainActor
    func testUninstallFailsWhenAppCannotBeTrashed() async {
        let appURL = temporaryAppBundleURL(name: "Clash Mi")
        let app = makeManualApp(id: "clash-mi", path: appURL)
        let viewModel = AppListViewModel(
            recycleItems: { urls in
                urls
            }
        )
        viewModel.replaceAppsForTesting([app])
        let candidate = UninstallCandidate(
            url: appURL,
            name: "Clash Mi",
            kind: .application,
            sizeBytes: 1,
            isRequired: true
        )

        let didUninstall = await viewModel.uninstall(app, candidates: [candidate])

        XCTAssertFalse(didUninstall)
        XCTAssertEqual(viewModel.apps, [app])
        XCTAssertNotNil(viewModel.errorMessage)
    }

    func testAppInfoDetailsExposeWebsiteAndDirectLatestVersionLink() {
        let app = AppRecord(
            id: "com.example.direct",
            name: "Direct",
            bundleIdentifier: "com.example.direct",
            shortVersion: "1.0",
            buildVersion: "100",
            path: URL(fileURLWithPath: "/Applications/Direct.app"),
            sizeBytes: 1,
            installSource: .manual(reason: "self"),
            updateStatus: .updateAvailable(installedVersion: "1.0", latestVersion: "2.0"),
            updateURL: URL(string: "https://updates.example.com/downloads/Direct-2.0.dmg")!,
            updateURLIsDirectDownload: true
        )

        let details = AppInfoDetails(app: app)

        XCTAssertEqual(details.latestVersion, "2.0")
        XCTAssertEqual(details.websiteTitle, "updates.example.com")
        XCTAssertEqual(details.websiteURL, URL(string: "https://updates.example.com"))
        XCTAssertEqual(details.latestVersionLinkTitle, "下载链接")
        XCTAssertEqual(details.latestVersionURL, URL(string: "https://updates.example.com/downloads/Direct-2.0.dmg"))
    }

    func testAppInfoDetailsUsesGitHubProjectPageAsWebsite() {
        let app = AppRecord(
            id: "2dust.v2rayN",
            name: "v2rayN",
            bundleIdentifier: "2dust.v2rayN",
            shortVersion: "7.20.4",
            buildVersion: nil,
            path: URL(fileURLWithPath: "/Applications/v2rayN.app"),
            sizeBytes: 1,
            installSource: .manual(reason: "self"),
            updateStatus: .updateAvailable(installedVersion: "7.20.4", latestVersion: "7.22.7"),
            updateURL: URL(string: "https://github.com/2dust/v2rayN/releases/download/7.22.7/v2rayN-macos-arm64.dmg")!,
            updateURLIsDirectDownload: true
        )

        let details = AppInfoDetails(app: app)

        XCTAssertEqual(details.websiteTitle, "github.com/2dust/v2rayN")
        XCTAssertEqual(details.websiteURL, URL(string: "https://github.com/2dust/v2rayN"))
        XCTAssertEqual(details.latestVersionLinkTitle, "下载链接")
        XCTAssertEqual(details.latestVersionURL, URL(string: "https://github.com/2dust/v2rayN/releases/download/7.22.7/v2rayN-macos-arm64.dmg"))
    }

    func testAppInfoDetailsExposePendingWebsiteCandidate() {
        let candidateURL = URL(string: "https://example.com/app/download")!
        let app = AppRecord(
            id: "com.example.pending",
            name: "Pending",
            bundleIdentifier: "com.example.pending",
            shortVersion: "1.0",
            buildVersion: nil,
            path: URL(fileURLWithPath: "/Applications/Pending.app"),
            sizeBytes: 1,
            installSource: .manual(reason: "self"),
            updateStatus: .needsOfficialWebsiteConfirmation(candidateURL: candidateURL)
        )

        let details = AppInfoDetails(app: app)

        XCTAssertEqual(details.websiteTitle, "example.com")
        XCTAssertEqual(details.websiteURL, URL(string: "https://example.com"))
        XCTAssertEqual(details.latestVersion, "待确认")
        XCTAssertEqual(details.latestVersionLinkTitle, "候选官网")
        XCTAssertEqual(details.latestVersionURL, candidateURL)
    }

    func testDirectDownloadUpdateURLDoesNotRequirePackageExtension() {
        let app = AppRecord(
            id: "com.microsoft.VSCode",
            name: "Visual Studio Code",
            bundleIdentifier: "com.microsoft.VSCode",
            shortVersion: "1.0",
            buildVersion: nil,
            path: URL(fileURLWithPath: "/Applications/Visual Studio Code.app"),
            sizeBytes: 1,
            installSource: .manual(reason: "self"),
            updateStatus: .updateAvailable(installedVersion: "1.0", latestVersion: "2.0"),
            updateURL: URL(string: "https://update.code.visualstudio.com/latest/darwin-arm64/stable")!,
            updateURLIsDirectDownload: true
        )

        XCTAssertTrue(AppListViewModel.shouldDownloadPackage(for: app))
    }

    func testDownloadedXarPackageAddsPkgExtensionToExtensionlessURL() throws {
        let sourceURL = URL(string: "https://example.com/download/4")!

        let packageURL = try AppListViewModel.validatedPackageURL(
            data: Data("xar!package".utf8),
            sourceURL: sourceURL
        )

        XCTAssertEqual(packageURL, URL(string: "https://example.com/download/4.pkg"))
    }

    func testDownloadedHTMLIsRejectedAsPackage() {
        let sourceURL = URL(string: "https://example.com/gw_mac")!

        XCTAssertThrowsError(try AppListViewModel.validatedPackageURL(
            data: Data("\n<!DOCTYPE html><html></html>".utf8),
            sourceURL: sourceURL
        ))
    }

    func testDownloadedZipFromExtensionlessURLGetsUsableFilename() throws {
        let sourceURL = URL(string: "https://example.com/stable")!
        let packageURL = try AppListViewModel.validatedPackageURL(
            data: Data([0x50, 0x4B, 0x03, 0x04]),
            sourceURL: sourceURL
        )

        XCTAssertEqual(packageURL.lastPathComponent, "stable.zip")
    }

    func testWebUpdateURLFallsBackToOpeningURL() {
        let app = AppRecord(
            id: "net.freemacsoft.AppCleaner",
            name: "AppCleaner",
            bundleIdentifier: "net.freemacsoft.AppCleaner",
            shortVersion: "1.0",
            buildVersion: nil,
            path: URL(fileURLWithPath: "/Applications/AppCleaner.app"),
            sizeBytes: 1,
            installSource: .manual(reason: "self"),
            updateStatus: .updateAvailable(installedVersion: "1.0", latestVersion: "2.0"),
            updateURL: URL(string: "https://freemacsoft.net/appcleaner/")!,
            updateURLIsDirectDownload: false
        )

        XCTAssertFalse(AppListViewModel.shouldDownloadPackage(for: app))
    }

    @MainActor
    func testDownloadUpdateShowsByteProgress() async {
        let app = AppRecord(
            id: "com.example.direct",
            name: "Direct",
            bundleIdentifier: "com.example.direct",
            shortVersion: "1.0",
            buildVersion: nil,
            path: URL(fileURLWithPath: "/Applications/Direct.app"),
            sizeBytes: 1,
            installSource: .manual(reason: "self"),
            updateStatus: .updateAvailable(installedVersion: "1.0", latestVersion: "2.0"),
            updateURL: URL(string: "https://example.com/Direct.zip")!,
            updateURLIsDirectDownload: true
        )
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let viewModelBox = ViewModelBox()
        let viewModel = AppListViewModel(
            fileManager: FileManager.default,
            downloadsDirectory: temporaryDirectory,
            downloadData: { _, reportProgress in
                await reportProgress(DownloadProgress(
                    bytesReceived: 1_572_864,
                    totalBytes: 10_485_760
                ))
                await MainActor.run {
                    XCTAssertEqual(
                        viewModelBox.viewModel?.updateProgressText,
                        "正在下载安装包...\n总大小 10.5 MB，已下载 1.6 MB (15%)"
                    )
                }
                return Data("package".utf8)
            },
            revealDownloadedPackage: { _ in }
        )
        viewModelBox.viewModel = viewModel

        await viewModel.update(app) { _ in
            XCTFail("Direct download should not open the update URL")
        }

        XCTAssertFalse(viewModel.isUpdatingApp)
        XCTAssertNil(viewModel.updateProgressText)
    }

    @MainActor
    func testDownloadUpdateRevealsExistingPackageWithoutDownloadingAgain() async throws {
        let app = AppRecord(
            id: "com.example.existing",
            name: "Existing",
            bundleIdentifier: "com.example.existing",
            shortVersion: "1.0",
            buildVersion: nil,
            path: URL(fileURLWithPath: "/Applications/Existing.app"),
            sizeBytes: 1,
            installSource: .manual(reason: "self"),
            updateStatus: .updateAvailable(installedVersion: "1.0", latestVersion: "2.0"),
            updateURL: URL(string: "https://example.com/Existing.zip")!,
            updateURLIsDirectDownload: true
        )
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let appManDownloadsDirectory = temporaryDirectory.appendingPathComponent("AppMan", isDirectory: true)
        let existingPackageURL = appManDownloadsDirectory.appendingPathComponent("Existing.zip")
        try FileManager.default.createDirectory(at: appManDownloadsDirectory, withIntermediateDirectories: true)
        try Data("existing-package".utf8).write(to: existingPackageURL)
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        var revealedURL: URL?
        let viewModel = AppListViewModel(
            fileManager: FileManager.default,
            downloadsDirectory: temporaryDirectory,
            downloadData: { _, _ in
                XCTFail("Existing package should be reused without downloading again")
                return Data()
            },
            revealDownloadedPackage: { url in
                revealedURL = url
            }
        )

        await viewModel.update(app) { _ in
            XCTFail("Direct download should not open the update URL")
        }

        XCTAssertEqual(revealedURL, existingPackageURL)
        XCTAssertNil(viewModel.updateProgressText)
    }

    @MainActor
    func testDownloadUpdateOpensNewPackageAfterSaving() async throws {
        let app = AppRecord(
            id: "com.example.new-package",
            name: "NewPackage",
            bundleIdentifier: "com.example.new-package",
            shortVersion: "1.0",
            buildVersion: nil,
            path: URL(fileURLWithPath: "/Applications/NewPackage.app"),
            sizeBytes: 1,
            installSource: .manual(reason: "self"),
            updateStatus: .updateAvailable(installedVersion: "1.0", latestVersion: "2.0"),
            updateURL: URL(string: "https://example.com/NewPackage.dmg")!,
            updateURLIsDirectDownload: true
        )
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        var revealedURL: URL?
        var openedPackageURL: URL?
        let viewModel = AppListViewModel(
            downloadedAppInstaller: StubDownloadedAppInstaller(result: .requiresManualInstallation),
            fileManager: FileManager.default,
            downloadsDirectory: temporaryDirectory,
            downloadData: { _, _ in
                Data("new-package".utf8)
            },
            revealDownloadedPackage: { url in
                revealedURL = url
            },
            openDownloadedPackage: { url in
                openedPackageURL = url
            },
            recycleItems: { _ in
                XCTFail("Packages requiring manual installation must be kept")
                return []
            }
        )

        await viewModel.update(app) { _ in
            XCTFail("Direct download should not open the update URL")
        }

        let expectedPackageURL = temporaryDirectory
            .appendingPathComponent("AppMan", isDirectory: true)
            .appendingPathComponent("NewPackage.dmg")
        XCTAssertNil(revealedURL)
        XCTAssertEqual(openedPackageURL, expectedPackageURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedPackageURL.path))
        XCTAssertNil(viewModel.updateProgressText)
    }

    @MainActor
    func testDownloadUpdateAutomaticallyInstallsAppFromArchive() async throws {
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let appURL = temporaryDirectory.appendingPathComponent("Applications/Direct.app", isDirectory: true)
        try makeTestAppBundle(at: appURL, version: "1.0")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        var app = makeManualApp(id: "direct", path: appURL)
        app.updateStatus = .updateAvailable(installedVersion: "1.0", latestVersion: "2.0")
        app.updateURL = URL(string: "https://example.com/Direct.zip")!
        app.updateURLIsDirectDownload = true
        let installer = StubDownloadedAppInstaller(result: .installed(appURL)) { _, _ in
            try makeTestAppBundle(at: appURL, version: "2.0", replaceExisting: true)
        }
        let cache = AppRecordCache(cacheURL: temporaryCacheURL(), fileManager: .default)
        var recycledURLs: [URL] = []
        let viewModel = AppListViewModel(
            appCache: cache,
            downloadedAppInstaller: installer,
            fileManager: .default,
            downloadsDirectory: temporaryDirectory,
            downloadData: { _, _ in Data("archive".utf8) },
            openDownloadedPackage: { _ in
                XCTFail("Archive containing an App should be installed automatically")
            },
            recycleItems: { urls in
                recycledURLs = urls
                return []
            }
        )
        viewModel.replaceAppsForTesting([app])

        await viewModel.update(app) { _ in
            XCTFail("Direct download should not open the update URL")
        }

        XCTAssertEqual(viewModel.apps.first?.shortVersion, "2.0")
        XCTAssertEqual(viewModel.apps.first?.updateStatus, .upToDate)
        XCTAssertEqual(viewModel.statusMessage, "direct 已更新")
        XCTAssertEqual(try cache.load().first?.shortVersion, "2.0")
        XCTAssertEqual(
            recycledURLs,
            [
                temporaryDirectory
                    .appendingPathComponent("AppMan", isDirectory: true)
                    .appendingPathComponent("Direct.zip"),
            ]
        )
    }

    @MainActor
    func testInstalledPackageIsRecycledWhenUpdatedAppCannotReopen() async throws {
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let appURL = temporaryDirectory.appendingPathComponent("Applications/Direct.app", isDirectory: true)
        try makeTestAppBundle(at: appURL, version: "1.0")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        var app = makeManualApp(id: "direct", path: appURL)
        app.updateStatus = .updateAvailable(installedVersion: "1.0", latestVersion: "2.0")
        app.updateURL = URL(string: "https://example.com/Direct.zip")!
        app.updateURLIsDirectDownload = true
        let installer = StubDownloadedAppInstaller(result: .installed(appURL)) { _, _ in
            try makeTestAppBundle(at: appURL, version: "2.0", replaceExisting: true)
            throw DownloadedAppInstallerError.unableToReopenApplication("direct")
        }
        var recycledURLs: [URL] = []
        let viewModel = AppListViewModel(
            downloadedAppInstaller: installer,
            fileManager: .default,
            downloadsDirectory: temporaryDirectory,
            downloadData: { _, _ in Data("archive".utf8) },
            recycleItems: { urls in
                recycledURLs = urls
                return []
            }
        )
        viewModel.replaceAppsForTesting([app])

        await viewModel.update(app) { _ in
            XCTFail("Direct download should not open the update URL")
        }

        XCTAssertEqual(viewModel.apps.first?.shortVersion, "2.0")
        XCTAssertEqual(viewModel.errorMessage, "direct 已完成更新，但无法自动重新打开")
        XCTAssertEqual(
            recycledURLs,
            [
                temporaryDirectory
                    .appendingPathComponent("AppMan", isDirectory: true)
                    .appendingPathComponent("Direct.zip"),
            ]
        )
    }

    @MainActor
    func testCancelUpdateShowsCancelledHintWithoutFailureAlert() async throws {
        let app = AppRecord(
            id: "com.example.cancel",
            name: "Cancel",
            bundleIdentifier: "com.example.cancel",
            shortVersion: "1.0",
            buildVersion: nil,
            path: URL(fileURLWithPath: "/Applications/Cancel.app"),
            sizeBytes: 1,
            installSource: .manual(reason: "self"),
            updateStatus: .updateAvailable(installedVersion: "1.0", latestVersion: "2.0"),
            updateURL: URL(string: "https://example.com/Cancel.zip")!,
            updateURLIsDirectDownload: true
        )
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let started = AsyncSignal()
        let viewModel = AppListViewModel(
            fileManager: FileManager.default,
            downloadsDirectory: temporaryDirectory,
            downloadData: { _, reportProgress in
                await reportProgress(DownloadProgress(bytesReceived: 1, totalBytes: 10))
                await started.signal()
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                throw URLError(.cancelled)
            },
            revealDownloadedPackage: { _ in
                XCTFail("Cancelled downloads should not reveal a file")
            }
        )

        let updateTask = Task {
            await viewModel.update(app) { _ in
                XCTFail("Direct download should not open the update URL")
            }
        }
        await started.wait()

        viewModel.cancelUpdate()
        await updateTask.value

        XCTAssertFalse(viewModel.isUpdatingApp)
        XCTAssertNil(viewModel.updateProgressText)
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertEqual(viewModel.statusMessage, "已取消下载")
    }

    @MainActor
    func testDownloadFailureOffersRecipeWebsiteForManualDownload() async throws {
        let app = AppRecord(
            id: "com.colliderli.iina",
            name: "IINA",
            bundleIdentifier: "com.colliderli.iina",
            shortVersion: "1.4.3",
            buildVersion: nil,
            path: URL(fileURLWithPath: "/Applications/IINA.app"),
            sizeBytes: 1,
            installSource: .manual(reason: "self"),
            updateStatus: .updateAvailable(installedVersion: "1.4.3", latestVersion: "1.4.4"),
            updateURL: URL(string: "https://dl-portal.iina.io/IINA.v1.4.4.dmg")!,
            updateURLIsDirectDownload: true
        )
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let viewModel = AppListViewModel(
            fileManager: .default,
            downloadsDirectory: temporaryDirectory,
            downloadData: { _, _ in
                throw URLError(.timedOut)
            }
        )

        await viewModel.update(app) { _ in
            XCTFail("Direct download should not open the update URL")
        }

        XCTAssertNil(viewModel.errorMessage)
        XCTAssertEqual(viewModel.downloadFailurePrompt?.appName, "IINA")
        XCTAssertEqual(viewModel.downloadFailurePrompt?.websiteURL, URL(string: "https://iina.io/"))
        XCTAssertTrue(viewModel.downloadFailurePrompt?.message.hasPrefix("下载失败：") == true)
    }

    @MainActor
    func testOpeningDownloadFailureWebsiteClearsPrompt() async throws {
        let app = AppRecord(
            id: "com.colliderli.iina",
            name: "IINA",
            bundleIdentifier: "com.colliderli.iina",
            shortVersion: "1.4.3",
            buildVersion: nil,
            path: URL(fileURLWithPath: "/Applications/IINA.app"),
            sizeBytes: 1,
            installSource: .manual(reason: "self"),
            updateStatus: .updateAvailable(installedVersion: "1.4.3", latestVersion: "1.4.4"),
            updateURL: URL(string: "https://dl-portal.iina.io/IINA.v1.4.4.dmg")!,
            updateURLIsDirectDownload: true
        )
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let viewModel = AppListViewModel(
            fileManager: .default,
            downloadsDirectory: temporaryDirectory,
            downloadData: { _, _ in
                throw URLError(.cannotConnectToHost)
            }
        )
        await viewModel.update(app) { _ in }
        var openedURL: URL?

        viewModel.openDownloadFailureWebsite { url in
            openedURL = url
        }

        XCTAssertEqual(openedURL, URL(string: "https://iina.io/"))
        XCTAssertNil(viewModel.downloadFailurePrompt)
    }

    @MainActor
    func testWebUpdateOpensURLWithoutDownloadProgressStep() async {
        let updateURL = URL(string: "https://example.com/download")!
        let app = AppRecord(
            id: "com.example.web",
            name: "Web",
            bundleIdentifier: "com.example.web",
            shortVersion: "1.0",
            buildVersion: nil,
            path: URL(fileURLWithPath: "/Applications/Web.app"),
            sizeBytes: 1,
            installSource: .manual(reason: "self"),
            updateStatus: .updateAvailable(installedVersion: "1.0", latestVersion: "2.0"),
            updateURL: updateURL,
            updateURLIsDirectDownload: false
        )
        let viewModel = AppListViewModel(downloadData: { _, _ in
            XCTFail("Web update URLs should be opened, not downloaded")
            return Data()
        })
        var openedURL: URL?

        await viewModel.update(app) { url in
            openedURL = url
        }

        XCTAssertEqual(openedURL, updateURL)
        XCTAssertNil(viewModel.updateProgressText)
    }

    @MainActor
    func testHomebrewUpdateOnlyRefreshesHomebrewApps() async {
        var brewApp = makeManualApp(id: "brew")
        brewApp.installSource = .homebrewCask(token: "brew")
        brewApp.updateStatus = .updateAvailable(installedVersion: "1.0", latestVersion: "2.0")
        var manualApp = makeManualApp(id: "manual")
        manualApp.updateStatus = .updateAvailable(installedVersion: "3.0", latestVersion: "4.0")
        manualApp.updateURL = URL(string: "https://example.com/manual.zip")
        manualApp.updateURLIsDirectDownload = true
        let checker = HomebrewOnlyRecordingUpdateChecker()
        let updater = HomebrewCaskUpdater(commandRunner: SuccessfulCommandRunner())
        let viewModel = AppListViewModel(
            updateChecker: checker,
            appCache: AppRecordCache(cacheURL: temporaryCacheURL(), fileManager: .default),
            homebrewUpdater: updater
        )
        viewModel.replaceAppsForTesting([brewApp, manualApp])

        await viewModel.update(brewApp) { _ in }

        XCTAssertEqual(checker.checkedAppIDs, [brewApp.id])
        XCTAssertEqual(viewModel.apps[0].updateStatus, AppUpdateStatus.upToDate)
        XCTAssertEqual(viewModel.apps[1], manualApp)
        XCTAssertEqual(viewModel.statusMessage, "brew 已更新")
    }
}

@MainActor
private final class ViewModelBox {
    var viewModel: AppListViewModel?
}

private final class StepwiseUpdateChecker: AppUpdateChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var startedContinuations: [(Int, CheckedContinuation<Void, Never>)] = []
    private var startedCount = 0
    private var pendingFinishes = 0

    func checkUpdates(for apps: [AppRecord]) throws -> [AppRecord] {
        try checkUpdates(for: apps, onProgress: { _ in })
    }

    func checkUpdates(
        for apps: [AppRecord],
        onProgress: @escaping @Sendable (AppRecord) -> Void
    ) throws -> [AppRecord] {
        lock.lock()
        startedCount += apps.count
        let readyContinuations = startedContinuations.filter { startedCount >= $0.0 }.map(\.1)
        startedContinuations.removeAll { startedCount >= $0.0 }
        lock.unlock()

        for continuation in readyContinuations {
            continuation.resume()
        }

        return apps.map { app in
            waitForFinishSignal()
            var updatedApp = app
            updatedApp.updateStatus = .upToDate
            onProgress(updatedApp)
            return updatedApp
        }
    }

    func waitUntilStarted(count: Int) async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if startedCount >= count {
                lock.unlock()
                continuation.resume()
            } else {
                startedContinuations.append((count, continuation))
                lock.unlock()
            }
        }
    }

    func finishNext() {
        let continuation: CheckedContinuation<Void, Never>?
        lock.lock()
        if continuations.isEmpty {
            pendingFinishes += 1
            continuation = nil
        } else {
            continuation = continuations.removeFirst()
        }
        lock.unlock()
        continuation?.resume()
    }

    private func waitForFinishSignal() {
        lock.lock()
        if pendingFinishes > 0 {
            pendingFinishes -= 1
            lock.unlock()
            return
        }
        lock.unlock()

        let semaphore = DispatchSemaphore(value: 0)
        Task {
            await withCheckedContinuation { continuation in
                lock.lock()
                if pendingFinishes > 0 {
                    pendingFinishes -= 1
                    lock.unlock()
                    continuation.resume()
                } else {
                    continuations.append(continuation)
                    lock.unlock()
                }
            }
            semaphore.signal()
        }
        semaphore.wait()
    }
}

private final class BatchRecordingUpdateChecker: AppUpdateChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedBatchSizes: [Int] = []

    var batchSizes: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return recordedBatchSizes
    }

    func checkUpdates(for apps: [AppRecord]) throws -> [AppRecord] {
        try checkUpdates(for: apps, onProgress: { _ in })
    }

    func checkUpdates(
        for apps: [AppRecord],
        onProgress: @escaping @Sendable (AppRecord) -> Void
    ) throws -> [AppRecord] {
        lock.lock()
        recordedBatchSizes.append(apps.count)
        lock.unlock()

        return apps.map { app in
            var updatedApp = app
            updatedApp.updateStatus = .upToDate
            onProgress(updatedApp)
            return updatedApp
        }
    }
}

private struct FailingResultUpdateChecker: AppUpdateChecking {
    func checkUpdates(for apps: [AppRecord]) throws -> [AppRecord] {
        try checkUpdates(for: apps, onProgress: { _ in })
    }

    func checkUpdates(
        for apps: [AppRecord],
        onProgress: @escaping @Sendable (AppRecord) -> Void
    ) throws -> [AppRecord] {
        apps.map { app in
            var failedApp = app
            failedApp.updateStatus = .checkFailed(message: "The request timed out.")
            failedApp.updateURL = URL(string: "https://example.com/check")
            failedApp.updateURLIsDirectDownload = false
            onProgress(failedApp)
            return failedApp
        }
    }
}

private final class HomebrewOnlyRecordingUpdateChecker: AppUpdateChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedAppIDs: [AppRecord.ID] = []

    var checkedAppIDs: [AppRecord.ID] {
        lock.lock()
        defer { lock.unlock() }
        return recordedAppIDs
    }

    func checkUpdates(for apps: [AppRecord]) throws -> [AppRecord] {
        lock.lock()
        recordedAppIDs.append(contentsOf: apps.map(\.id))
        lock.unlock()
        return apps.map { app in
            var checkedApp = app
            checkedApp.updateStatus = .upToDate
            return checkedApp
        }
    }
}

private struct SuccessfulCommandRunner: CommandRunning {
    func run(_ executable: String, arguments: [String]) throws -> String {
        ""
    }
}

private actor AsyncSignal {
    private var didSignal = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func signal() {
        didSignal = true
        let continuations = continuations
        self.continuations.removeAll()
        for continuation in continuations {
            continuation.resume()
        }
    }

    func wait() async {
        if didSignal {
            return
        }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }
}

private final class InstallRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var checksums: [String?] = []

    func record(_ checksum: String?) {
        lock.lock()
        checksums.append(checksum)
        lock.unlock()
    }

    var recordedChecksums: [String?] {
        lock.lock()
        defer { lock.unlock() }
        return checksums
    }
}

private struct StubDownloadedAppInstaller: DownloadedAppInstalling {
    let result: DownloadedAppInstallResult
    let beforeReturning: @Sendable (URL, AppRecord) throws -> Void
    let recorder: InstallRequestRecorder

    init(
        result: DownloadedAppInstallResult,
        recorder: InstallRequestRecorder = InstallRequestRecorder(),
        beforeReturning: @escaping @Sendable (URL, AppRecord) throws -> Void = { _, _ in }
    ) {
        self.result = result
        self.recorder = recorder
        self.beforeReturning = beforeReturning
    }

    func install(
        packageURL: URL,
        replacing app: AppRecord,
        expectedSHA256: String?,
        progress: @escaping @Sendable (DownloadedAppInstallProgress) -> Void
    ) throws -> DownloadedAppInstallResult {
        recorder.record(expectedSHA256)
        try beforeReturning(packageURL, app)
        return result
    }
}

private func makeTestAppBundle(
    at url: URL,
    version: String,
    replaceExisting: Bool = false
) throws {
    if replaceExisting, FileManager.default.fileExists(atPath: url.path) {
        try FileManager.default.removeItem(at: url)
    }
    let contentsURL = url.appendingPathComponent("Contents", isDirectory: true)
    try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)
    let plist: [String: Any] = [
        "CFBundleName": "direct",
        "CFBundleIdentifier": "com.example.direct",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": version,
    ]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: contentsURL.appendingPathComponent("Info.plist"))
}

private func makeManualApp(
    id: String,
    path: URL? = nil
) -> AppRecord {
    AppRecord(
        id: "com.example.\(id)",
        name: id,
        bundleIdentifier: "com.example.\(id)",
        shortVersion: "1.0",
        buildVersion: nil,
        path: path ?? URL(fileURLWithPath: "/Applications/\(id).app"),
        sizeBytes: 1,
        installSource: .manual(reason: "self")
    )
}

/// `checkUpdates` 会丢弃磁盘上不存在的 App，所以需要真实存在的目录。
private func makeExistingManualApps(ids: [String]) throws -> (apps: [AppRecord], cleanup: () -> Void) {
    var directories: [URL] = []
    var apps: [AppRecord] = []
    for id in ids {
        let appURL = temporaryAppBundleURL(name: id)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        directories.append(appURL.deletingLastPathComponent())
        apps.append(makeManualApp(id: id, path: appURL))
    }
    return (apps, { directories.forEach { try? FileManager.default.removeItem(at: $0) } })
}

private func temporaryAppBundleURL(name: String) -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
        .appendingPathComponent("\(name).app", isDirectory: true)
}

private func temporaryCacheURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
        .appendingPathExtension("json")
}

private actor DownloadGate {
    private var started: [String] = []
    private var finished: Set<String> = []
    private var startWaiters: [(String, CheckedContinuation<Void, Never>)] = []
    private var finishWaiters: [String: (UUID, CheckedContinuation<Void, Never>)] = [:]
    private var cancelledIDs: Set<UUID> = []

    func markStarted(_ name: String) {
        started.append(name)
        let matching = startWaiters.filter { $0.0 == name }
        startWaiters.removeAll { $0.0 == name }
        for (_, continuation) in matching {
            continuation.resume()
        }
    }

    func waitForStart(_ name: String) async {
        guard !started.contains(name) else {
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            startWaiters.append((name, continuation))
        }
    }

    /// 与真实下载一致：任务被取消时立即以 URLError.cancelled 结束。
    func waitForFinish(_ name: String) async throws {
        guard !finished.contains(name) else {
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if finished.contains(name) || cancelledIDs.contains(id) {
                    continuation.resume()
                } else {
                    finishWaiters[name] = (id, continuation)
                }
            }
            if cancelledIDs.contains(id) {
                throw URLError(.cancelled)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id, name: name) }
        }
    }

    private func cancelWaiter(id: UUID, name: String) {
        cancelledIDs.insert(id)
        if let waiter = finishWaiters[name], waiter.0 == id {
            finishWaiters.removeValue(forKey: name)
            waiter.1.resume()
        }
    }

    func finish(_ name: String) {
        finished.insert(name)
        finishWaiters.removeValue(forKey: name)?.1.resume()
    }

    func startedOrder() -> [String] {
        started
    }
}

@MainActor
private func waitUntil(
    timeout: TimeInterval = 1,
    condition: @escaping () -> Bool
) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline {
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}

private struct NoHomebrewDetector: HomebrewDetecting {
    func detectInstallSource(for app: AppRecord) throws -> InstallSource? { nil }
}

private struct NoAppStoreDetector: MacAppStoreDetecting {
    func isAppStoreApp(_ app: AppRecord) -> Bool { false }
}

private struct NoSparkleDetector: SparkleFeedDetecting {
    func detectFeedURL(for app: AppRecord) throws -> URL? { nil }
}
