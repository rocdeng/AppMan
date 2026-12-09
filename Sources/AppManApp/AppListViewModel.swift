import AppManCore
import AppKit
import CryptoKit
import Foundation

struct DownloadProgress: Equatable, Sendable {
    let bytesReceived: Int64
    let totalBytes: Int64?
}

struct UpdateQueueSummary: Equatable, Sendable {
    let position: Int
    let total: Int
}

struct AppInfoDetails: Equatable {
    let currentVersion: String
    let latestVersion: String
    let websiteTitle: String
    let websiteURL: URL?
    let latestVersionLinkTitle: String
    let latestVersionURL: URL?

    init(app: AppRecord) {
        currentVersion = app.currentVersionDisplayText
        latestVersion = app.latestVersionDisplayText

        let updateURL = Self.updateURL(for: app)
        let websiteLink = updateURL.flatMap(Self.websiteLink(for:))
        websiteURL = websiteLink?.url
        websiteTitle = websiteLink?.title ?? "暂无"
        latestVersionURL = updateURL
        latestVersionLinkTitle = Self.latestVersionLinkTitle(for: app, hasURL: updateURL != nil)
    }

    private static func updateURL(for app: AppRecord) -> URL? {
        switch app.updateStatus {
        case let .needsOfficialWebsiteConfirmation(candidateURL):
            return candidateURL
        default:
            return app.updateURL
        }
    }

    private static func websiteLink(for url: URL) -> WebsiteLink? {
        guard let scheme = url.scheme,
              let host = url.host(percentEncoded: false) else {
            return nil
        }

        let pathComponents = url.pathComponents.filter { $0 != "/" }
        if host == "github.com", pathComponents.count >= 2 {
            let projectPath = "\(pathComponents[0])/\(pathComponents[1])"
            guard let projectURL = URL(string: "\(scheme)://\(host)/\(projectPath)") else {
                return nil
            }
            return WebsiteLink(title: "\(host)/\(projectPath)", url: projectURL)
        }

        guard let rootURL = URL(string: "\(scheme)://\(host)") else {
            return nil
        }
        return WebsiteLink(title: host, url: rootURL)
    }

    private static func latestVersionLinkTitle(for app: AppRecord, hasURL: Bool) -> String {
        guard hasURL else {
            return "暂无"
        }

        switch app.updateStatus {
        case .needsOfficialWebsiteConfirmation:
            return "候选官网"
        case .needsManualUpdateURL:
            return "需手动输入"
        default:
            return app.updateURLIsDirectDownload ? "下载链接" : "打开链接"
        }
    }
}

private struct WebsiteLink: Equatable {
    let title: String
    let url: URL
}

/// 启动时对用户 Recipe 目录做的一次性维护：迁移旧版手动网址、停用过期覆盖。
/// 只有 App 入口传入；其他构造路径（测试、预览）不会改动用户目录。
struct RecipeMaintenance {
    var legacyMigrator = LegacySelfUpdateSourceMigrator()
}

struct RecipeValidationPresentation: Identifiable, Equatable {
    enum State: Equatable {
        case validating
        case completed(UpdateRecipeValidationResult)
        case failed(String)
    }

    let id: String
    let app: AppRecord
    let recipe: UpdateRecipe
    let recipeJSON: String
    var state: State
}

struct DownloadFailurePrompt: Identifiable, Equatable {
    let appName: String
    let message: String
    let websiteURL: URL

    var id: String {
        "\(appName)|\(websiteURL.absoluteString)"
    }
}

private final class CheckUpdateProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = 0

    func completeOne() -> Int {
        lock.lock()
        defer { lock.unlock() }
        completed += 1
        return completed
    }
}

@MainActor
final class AppListViewModel: ObservableObject {
    @Published private(set) var apps: [AppRecord] = []
    @Published private(set) var isScanning = false
    @Published private(set) var isCheckingUpdates = false
    @Published private(set) var isUpdatingApp = false
    @Published private(set) var isUninstalling = false
    @Published private(set) var updateProgressText: String?
    @Published private(set) var statusMessage: String?
    @Published var uninstallWarningMessage: String?
    @Published private(set) var ignoredApps: [IgnoredAppRecord] = []
    @Published private(set) var autoScanIntervalDays = AppPreferences.defaultAutoScanIntervalDays
    private var lastFullScanAt: Date?
    @Published var tinyFishAPIKey = ""
    @Published var errorMessage: String?
    @Published var recipeValidationNotice: String?
    /// 启动时发现的 Recipe 问题（文件损坏、用户规则已过期）；用户关闭后清空。
    @Published var recipeLoadNotice: String?
    /// init 时就生成的提示。SwiftUI 的 alert 在首次渲染时绑定已为 true 就不会弹出，
    /// 所以要等视图出现后再通过 `presentPendingRecipeLoadNotice` 发布。
    private var pendingRecipeLoadNotice: String?
    @Published private(set) var recipeValidationPresentation: RecipeValidationPresentation?
    @Published private(set) var downloadFailurePrompt: DownloadFailurePrompt?
    @Published private(set) var updateQueueSummary: UpdateQueueSummary?
    @Published private(set) var updatingAppName: String?
    @Published private(set) var updatingAppPath: URL?
    @Published private(set) var queuedApps: [AppRecord] = []
    @Published private(set) var backgroundDownloadText: String?

    var hasCachedApps: Bool {
        !apps.isEmpty
    }

    private let scanner: AppScanner
    private let installSourceResolver: InstallSourceResolver
    private let injectedUpdateChecker: (any AppUpdateChecking)?
    private let appCache: AppRecordCache
    private let ignoreListStore: UpdateIgnoreListStore
    private let preferencesStore: AppPreferencesStore
    private let recipeStore: any UpdateRecipeStoring
    private let userRecipeFactory: UserUpdateRecipeFactory
    private let recipeValidationService: UpdateRecipeValidationService
    private let homebrewUpdater: HomebrewCaskUpdater
    private let downloadedAppInstaller: any DownloadedAppInstalling
    private let appBundleReader: AppBundleReader
    private let fileManager: FileManager
    private let downloadsDirectory: URL?
    private let customDownloadData: (@Sendable (URL, @escaping @MainActor (DownloadProgress) async -> Void) async throws -> Data)?
    private let revealDownloadedPackage: @MainActor (URL) -> Void
    private let openDownloadedPackage: @MainActor (URL) -> Void
    private let recycleItems: @MainActor @Sendable ([URL]) async -> [URL]
    private struct PendingUpdate {
        let app: AppRecord
        let openURL: @MainActor (URL) -> Void
    }

    private enum PreparedPackage: Sendable {
        case existingPackage(URL)
        case downloadedPackage(URL)
    }

    private final class PrefetchedDownload {
        let app: AppRecord
        let task: Task<PreparedPackage, Error>
        var latestProgress: DownloadProgress?
        var isForeground = false
        var isCompleted = false

        init(app: AppRecord, task: Task<PreparedPackage, Error>) {
            self.app = app
            self.task = task
        }
    }

    private static let maxPrefetchedReadyCount = 2
    private var pendingUpdates: [PendingUpdate] = []
    private var activeUpdateApp: AppRecord?
    private var updateWorkerTask: Task<Void, Never>?
    private var currentUpdateItemTask: Task<Bool, Never>?
    private var prefetchedDownloads: [String: PrefetchedDownload] = [:]
    private var activePrefetchPath: String?
    private var isCurrentItemInstalling = false
    private var isCancellingAllUpdates = false
    private var updateBatchCompleted = 0
    private var updateBatchTotal = 0
    private var updateFailures: [String] = []

    init(
        scanner: AppScanner = AppScanner(),
        installSourceResolver: InstallSourceResolver = InstallSourceResolver(),
        updateChecker: (any AppUpdateChecking)? = nil,
        appCache: AppRecordCache = AppRecordCache(),
        ignoreListStore: UpdateIgnoreListStore = UpdateIgnoreListStore(),
        preferencesStore: AppPreferencesStore = AppPreferencesStore(),
        recipeStore: any UpdateRecipeStoring = CachedUpdateRecipeStore(),
        userRecipeFactory: UserUpdateRecipeFactory = UserUpdateRecipeFactory(),
        recipeMaintenance: RecipeMaintenance? = nil,
        recipeValidationService: UpdateRecipeValidationService? = nil,
        homebrewUpdater: HomebrewCaskUpdater = HomebrewCaskUpdater(),
        downloadedAppInstaller: any DownloadedAppInstalling = DownloadedAppInstaller(),
        appBundleReader: AppBundleReader = AppBundleReader(),
        fileManager: FileManager = .default,
        downloadsDirectory: URL? = nil,
        downloadData: (@Sendable (
            URL,
            @escaping @MainActor (DownloadProgress) async -> Void
        ) async throws -> Data)? = nil,
        revealDownloadedPackage: @escaping @MainActor (URL) -> Void = { url in
            NSWorkspace.shared.activateFileViewerSelecting([url])
        },
        openDownloadedPackage: @escaping @MainActor (URL) -> Void = { url in
            NSWorkspace.shared.open(url)
        },
        recycleItems: @escaping @MainActor @Sendable ([URL]) async -> [URL] = { urls in
            await withCheckedContinuation { continuation in
                NSWorkspace.shared.recycle(urls) { recycledURLs, _ in
                    let recycledPaths = Set(recycledURLs.keys.map { $0.standardizedFileURL.path })
                    continuation.resume(returning: urls.filter {
                        !recycledPaths.contains($0.standardizedFileURL.path)
                    })
                }
            }
        }
    ) {
        self.scanner = scanner
        self.installSourceResolver = installSourceResolver
        self.injectedUpdateChecker = updateChecker
        self.appCache = appCache
        self.ignoreListStore = ignoreListStore
        self.preferencesStore = preferencesStore
        self.recipeStore = recipeStore
        self.userRecipeFactory = userRecipeFactory
        self.recipeValidationService = recipeValidationService ?? UpdateRecipeValidationService(recipeStore: recipeStore)
        self.homebrewUpdater = homebrewUpdater
        self.downloadedAppInstaller = downloadedAppInstaller
        self.appBundleReader = appBundleReader
        self.fileManager = fileManager
        self.downloadsDirectory = downloadsDirectory
        self.customDownloadData = downloadData
        self.revealDownloadedPackage = revealDownloadedPackage
        self.openDownloadedPackage = openDownloadedPackage
        self.recycleItems = recycleItems
        pendingRecipeLoadNotice = Self.prepareRecipes(store: recipeStore, maintenance: recipeMaintenance)
        ignoredApps = (try? ignoreListStore.load()) ?? []
        let preferences = (try? preferencesStore.load()) ?? AppPreferences()
        autoScanIntervalDays = preferences.autoScanIntervalDays
        lastFullScanAt = preferences.lastFullScanAt
        tinyFishAPIKey = preferences.tinyFishAPIKey
        let loadedCachedApps = (try? appCache.load()) ?? []
        let cachedApps = Self.pruneExistingApps(loadedCachedApps, fileManager: fileManager)
        let reconciledApps = Self.reconcileCachedUpdateStatuses(cachedApps)
        if reconciledApps != loadedCachedApps {
            try? appCache.save(reconciledApps)
        }
        apps = Self.markIgnored(reconciledApps, ignoredApps: ignoredApps)
        AppDiagnostics.log(
            "init cache: loaded=\(loadedCachedApps.count) pruned=\(cachedApps.count) reconciled=\(reconciledApps.count) apps=\(apps.count)"
        )
    }

    /// 迁移旧版手动网址，并汇总 Recipe 加载问题。迁移失败不阻止启动，但要告诉用户。
    private static func prepareRecipes(
        store: any UpdateRecipeStoring,
        maintenance: RecipeMaintenance?
    ) -> String? {
        var lines: [String] = []
        if let maintenance {
            do {
                try maintenance.legacyMigrator.migrate(into: store)
            } catch {
                lines.append("旧版手动更新网址迁移失败：\(error.localizedDescription)")
            }
        }

        do {
            let report = try store.loadReport()
            for failure in report.failures.prefix(5) {
                lines.append("已跳过无法读取的 Recipe：\(failure.fileURL.lastPathComponent)（\(failure.message)）")
            }
            if report.failures.count > 5 {
                lines.append("另有 \(report.failures.count - 5) 个 Recipe 文件无法读取")
            }
            if !report.staleOverrides.isEmpty {
                // 过期规则只提示一次：改名为 .stale 保留原文件，之后不再加载。
                // 只在 App 启动时做（maintenance != nil），避免测试或预览改动用户目录。
                if maintenance != nil {
                    try store.archiveStaleOverrides(report)
                }
                let preview = report.staleOverrides.prefix(5).joined(separator: "、")
                let suffix = report.staleOverrides.count > 5 ? " 等" : ""
                lines.append("内置规则已更新，已停用 \(report.staleOverrides.count) 个过期的自定义规则（原文件改名为 .stale 保留）：\(preview)\(suffix)")
            }
        } catch {
            lines.append("Recipe 读取失败：\(error.localizedDescription)")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    func presentPendingRecipeLoadNotice() {
        guard let notice = pendingRecipeLoadNotice else {
            return
        }
        pendingRecipeLoadNotice = nil
        recipeLoadNotice = notice
    }

    func dismissRecipeLoadNotice() {
        recipeLoadNotice = nil
    }

    func scan() async {
        guard !isScanning else {
            return
        }

        isScanning = true
        errorMessage = nil

        do {
            let scanner = self.scanner
            let installSourceResolver = self.installSourceResolver
            let appCache = self.appCache
            let ignoreListStore = self.ignoreListStore
            let cachedApps = apps.isEmpty ? ((try? appCache.load()) ?? []) : apps
            AppDiagnostics.log("scan start: apps=\(apps.count) mergeBase=\(cachedApps.count)")
            let resolvedApps = try await Task.detached(priority: .userInitiated) {
                let apps = try scanner.scanInstalledApps()
                let ignoredApps = try ignoreListStore.load()
                let mergedApps = Self.reconcileCachedUpdateStatuses(
                    Self.markIgnored(
                        Self.mergingCachedUpdateInfo(
                            try installSourceResolver.resolveInstallSources(for: apps),
                            with: cachedApps
                        ),
                        ignoredApps: ignoredApps
                    )
                )
                try appCache.save(mergedApps)
                AppDiagnostics.log("scan save: merged=\(mergedApps.count)")
                return mergedApps
            }.value

            apps = resolvedApps
        } catch {
            errorMessage = error.localizedDescription
        }

        isScanning = false
    }

    func checkUpdates() async {
        await checkUpdates(appsToCheck: nil)
    }

    func checkUpdates(for app: AppRecord) async {
        await checkUpdates(appsToCheck: [app.path])
    }

    func validateRecipe(for app: AppRecord) async {
        do {
            guard let recipe = try recipeValidationService.matchingRecipe(for: app) else {
                recipeValidationNotice = "“\(app.name)”没有匹配的 Recipe。"
                return
            }

            let recipeJSON = try Self.formattedRecipeJSON(recipe)
            recipeValidationPresentation = RecipeValidationPresentation(
                id: app.path.standardizedFileURL.path,
                app: app,
                recipe: recipe,
                recipeJSON: recipeJSON,
                state: .validating
            )

            let service = recipeValidationService
            let result = try await Task.detached(priority: .userInitiated) {
                try service.validate(app: app, recipe: recipe)
            }.value

            guard recipeValidationPresentation?.id == app.path.standardizedFileURL.path else {
                return
            }
            recipeValidationPresentation?.state = .completed(result)
        } catch {
            if recipeValidationPresentation?.id == app.path.standardizedFileURL.path {
                recipeValidationPresentation?.state = .failed(error.localizedDescription)
            } else {
                recipeValidationNotice = "Recipe 读取失败：\(error.localizedDescription)"
            }
        }
    }

    func dismissRecipeValidation() {
        recipeValidationPresentation = nil
    }

    private func checkUpdates(appsToCheck appPaths: Set<URL>?) async {
        guard !isCheckingUpdates else {
            return
        }

        isCheckingUpdates = true
        errorMessage = nil
        updateProgressText = nil

        do {
            let updateChecker = makeUpdateChecker()
            let appCache = self.appCache
            let appBundleReader = self.appBundleReader
            let ignoredAppPaths = Set(ignoredApps.map(\.path))
            let currentApps = Self.pruneExistingApps(apps, fileManager: fileManager)
            let updatedApps = try await Task.detached(priority: .userInitiated) {
                let refreshedApps = currentApps.map { app in
                    (try? appBundleReader.refreshMetadata(for: app)) ?? app
                }
                let checkableApps = refreshedApps.filter { app in
                    !ignoredAppPaths.contains(app.path) && (appPaths == nil || appPaths?.contains(app.path) == true)
                }
                let totalCount = checkableApps.count
                if totalCount > 0 {
                    await MainActor.run {
                        self.updateProgressText = Self.checkUpdateProgressText(completed: 0, total: totalCount)
                    }
                }

                let progress = CheckUpdateProgress()
                let checkedApps = try updateChecker.checkUpdates(for: checkableApps) { _ in
                    let completed = progress.completeOne()
                    Task { @MainActor in
                        self.updateProgressText = Self.checkUpdateProgressText(
                            completed: completed,
                            total: totalCount
                        )
                    }
                }

                var checkedAppsByPath: [URL: AppRecord] = [:]
                for checkedApp in checkedApps {
                    checkedAppsByPath[checkedApp.path] = checkedApp
                }

                let updatedApps = refreshedApps.map { app in
                    if ignoredAppPaths.contains(app.path) {
                        var ignoredApp = app
                        ignoredApp.updateStatus = .ignored
                        return ignoredApp
                    }

                    guard appPaths == nil || appPaths?.contains(app.path) == true else {
                        return app
                    }

                    guard let checkedApp = checkedAppsByPath[app.path] else {
                        return app
                    }
                    return Self.preservingLastSuccessfulUpdateIfNeeded(
                        previous: app,
                        checked: checkedApp
                    )
                }
                try appCache.save(updatedApps)
                return updatedApps
            }.value

            apps = updatedApps
            if appPaths == nil {
                recordFullScanCompleted()
            }
        } catch {
            errorMessage = error.localizedDescription
        }

        updateProgressText = nil
        isCheckingUpdates = false
    }

    private static func formattedRecipeJSON(_ recipe: UpdateRecipe) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(recipe), as: UTF8.self)
    }

    func ignoreUpdates(for app: AppRecord) {
        do {
            var records = try ignoreListStore.load()
            let ignoredApp = IgnoredAppRecord(app: app)
            records.removeAll { $0.path == ignoredApp.path }
            records.append(ignoredApp)
            records.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            try ignoreListStore.save(records)

            ignoredApps = records
            apps = Self.markIgnored(apps, ignoredApps: records)
            try appCache.save(apps)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeIgnoredApp(path: URL) {
        do {
            ignoredApps = try ignoreListStore.remove(path: path)
            apps = apps.map { app in
                guard app.path == path else {
                    return app
                }
                var restoredApp = app
                restoredApp.updateStatus = .notChecked
                return restoredApp
            }
            try appCache.save(apps)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func setAutoScanIntervalDays(_ value: Int) {
        autoScanIntervalDays = max(0, value)
        savePreferences()
    }

    /// 启动时调用：到期则重新扫描软件列表并检查全部更新；没有缓存时先扫描，
    /// 并且（在没有关闭自动检查的前提下）立即检查，避免列表全是「未检查」。
    func runLaunchRefreshIfNeeded(now: Date = Date()) async {
        let preferences = currentPreferences
        guard hasCachedApps else {
            await scan()
            if preferences.autoScanIntervalDays > 0 {
                await checkUpdates()
            }
            return
        }
        guard preferences.isAutoScanDue(now: now) else {
            return
        }
        await scan()
        await checkUpdates()
    }

    func setTinyFishAPIKey(_ value: String) {
        tinyFishAPIKey = value.trimmingCharacters(in: .whitespacesAndNewlines)
        savePreferences()
    }

    private var currentPreferences: AppPreferences {
        AppPreferences(
            autoScanIntervalDays: autoScanIntervalDays,
            lastFullScanAt: lastFullScanAt,
            tinyFishAPIKey: tinyFishAPIKey
        )
    }

    private func recordFullScanCompleted(at date: Date = Date()) {
        lastFullScanAt = date
        savePreferences()
    }

    private func savePreferences() {
        do {
            try preferencesStore.save(currentPreferences)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func makeUpdateChecker() -> any AppUpdateChecking {
        if let injectedUpdateChecker {
            return injectedUpdateChecker
        }

        return CompositeAppUpdateChecker(
            sparkleChecker: SparkleAppcastUpdateChecker(recipeStore: recipeStore),
            selfHostedChecker: SelfHostedUpdateChecker(
                googleSearcher: PreferredSelfUpdateSearcher(tinyFishAPIKey: tinyFishAPIKey),
                recipeStore: recipeStore
            )
        )
    }

    func saveSelfUpdateURL(_ updateURL: URL, for app: AppRecord) async {
        guard !isCheckingUpdates else {
            return
        }

        isCheckingUpdates = true
        errorMessage = nil

        do {
            let recipeStore = self.recipeStore
            let recipeService = recipeValidationService
            let factory = userRecipeFactory
            let appCache = self.appCache
            let currentApps = apps
            let updatedApps = try await Task.detached(priority: .userInitiated) {
                let report = try recipeStore.loadReport()
                let existing = try recipeService.matchingRecipe(for: app)
                let recipe = factory.makeRecipe(
                    for: app,
                    confirmedURL: updateURL,
                    replacing: existing,
                    existingIsUserRecipe: existing.map { report.userRecipeIDs.contains($0.id) } ?? false
                )
                try recipeStore.saveUserRecipe(recipe)
                let checker = SelfHostedUpdateChecker(recipeStore: recipeStore)
                let checkedApp = try checker.checkUpdates(for: [app]).first ?? app
                let updatedApps = currentApps.map { existingApp in
                    existingApp.path == app.path ? checkedApp : existingApp
                }
                try appCache.save(updatedApps)
                return updatedApps
            }.value

            apps = updatedApps
        } catch {
            errorMessage = error.localizedDescription
        }

        isCheckingUpdates = false
    }

    func uninstall(_ app: AppRecord, candidates: [UninstallCandidate]) async -> Bool {
        guard !isScanning, !isCheckingUpdates, !isUpdatingApp, !isUninstalling else {
            return false
        }

        isUninstalling = true
        errorMessage = nil
        uninstallWarningMessage = nil

        do {
            let appCache = self.appCache
            let currentApps = apps
            let updatedApps = currentApps.filter { $0.id != app.id }
            let appPath = app.path.standardizedFileURL.path
            let appURL = candidates.first { $0.url.standardizedFileURL.path == appPath }?.url ?? app.path
            let failedAppItems = await recycleItems([appURL])
            guard failedAppItems.isEmpty else {
                errorMessage = "“\(app.name)”无法移到废纸篓。"
                isUninstalling = false
                return false
            }

            let relatedURLs = candidates
                .filter { $0.url.standardizedFileURL.path != appPath }
                .map(\.url)
            let failedRelatedItems = await recycleItems(relatedURLs)
            try await Task.detached(priority: .userInitiated) {
                try appCache.save(updatedApps)
            }.value

            apps = updatedApps
            if !failedRelatedItems.isEmpty {
                let paths = failedRelatedItems
                    .map { Self.displayPath($0) }
                    .joined(separator: "\n")
                uninstallWarningMessage = "主程序已卸载，但以下关联项未能移到废纸篓：\n\n\(paths)\n\n这些目录可能受到 macOS 隐私保护。请为 AppMan 授予“完全磁盘访问权限”后再清理。"
            }
            isUninstalling = false
            return true
        } catch {
            errorMessage = error.localizedDescription
        }

        isUninstalling = false
        return false
    }

    func update(_ app: AppRecord, openURL: @MainActor @escaping (URL) -> Void) async {
        guard !isScanning, !isCheckingUpdates, !isUninstalling else {
            return
        }
        guard let worker = enqueueUpdate(app, openURL: openURL) else {
            return
        }
        await worker.value
    }

    func updateAll(openURL: @MainActor @escaping (URL) -> Void) async {
        guard !isScanning, !isCheckingUpdates, !isUninstalling else {
            return
        }

        let appsToUpdate = apps.filter { app in
            switch app.updateStatus {
            case .updateAvailable:
                return true
            default:
                return false
            }
        }

        guard !appsToUpdate.isEmpty else {
            return
        }

        var worker: Task<Void, Never>?
        for app in appsToUpdate {
            worker = enqueueUpdate(app, openURL: openURL) ?? worker
        }
        await worker?.value
    }

    /// 只取消当前正在处理的任务，队列里的其余任务继续执行。
    func cancelUpdate() {
        currentUpdateItemTask?.cancel()
    }

    /// 取消当前任务并清空排队中的全部任务。
    func cancelAllUpdates() {
        pendingUpdates.removeAll()
        queuedApps = []
        cancelAllPrefetches()
        isCancellingAllUpdates = true
        currentUpdateItemTask?.cancel()
        updateWorkerTask?.cancel()
        if updateWorkerTask == nil {
            isCancellingAllUpdates = false
            updateQueueSummary = nil
        }
    }

    private func cancelAllPrefetches() {
        for entry in prefetchedDownloads.values {
            entry.task.cancel()
        }
        prefetchedDownloads.removeAll()
        activePrefetchPath = nil
        isCurrentItemInstalling = false
        backgroundDownloadText = nil
    }

    private func isQueuedOrActive(_ app: AppRecord) -> Bool {
        let path = app.path.standardizedFileURL.path
        if activeUpdateApp?.path.standardizedFileURL.path == path {
            return true
        }
        return pendingUpdates.contains { $0.app.path.standardizedFileURL.path == path }
    }

    @discardableResult
    private func enqueueUpdate(
        _ app: AppRecord,
        openURL: @MainActor @escaping (URL) -> Void
    ) -> Task<Void, Never>? {
        guard !isQueuedOrActive(app) else {
            return nil
        }

        if updateWorkerTask == nil {
            updateBatchCompleted = 0
            updateBatchTotal = 0
            updateFailures = []
        }
        pendingUpdates.append(PendingUpdate(app: app, openURL: openURL))
        queuedApps = pendingUpdates.map(\.app)
        updateBatchTotal += 1
        updateQueueSummary = UpdateQueueSummary(
            position: updateBatchCompleted + 1,
            total: updateBatchTotal
        )

        if isCurrentItemInstalling {
            startNextPrefetchIfNeeded()
        }

        if let updateWorkerTask {
            return updateWorkerTask
        }
        let worker = Task {
            await self.drainUpdateQueue()
        }
        updateWorkerTask = worker
        return worker
    }

    private func drainUpdateQueue() async {
        var lastUpdatedHomebrewApp: AppRecord?

        while !Task.isCancelled {
            if pendingUpdates.isEmpty {
                guard let homebrewApp = lastUpdatedHomebrewApp else {
                    break
                }
                // 刷新期间可能有新任务入队，循环会重新检查 pendingUpdates。
                lastUpdatedHomebrewApp = nil
                await refreshHomebrewUpdateStatuses(preferredApp: homebrewApp)
                continue
            }

            let item = pendingUpdates.removeFirst()
            queuedApps = pendingUpdates.map(\.app)
            activeUpdateApp = item.app
            updatingAppName = item.app.name
            updatingAppPath = item.app.path
            updateQueueSummary = UpdateQueueSummary(
                position: updateBatchCompleted + 1,
                total: updateBatchTotal
            )

            errorMessage = nil
            downloadFailurePrompt = nil
            let itemTask = Task { @MainActor in
                await self.updateApp(
                    item.app,
                    openURL: item.openURL,
                    refreshAfterHomebrewUpdate: false
                )
            }
            currentUpdateItemTask = itemTask
            let didUpdate = await itemTask.value
            let wasCancelled = itemTask.isCancelled
            currentUpdateItemTask = nil

            if Task.isCancelled || isCancellingAllUpdates {
                break
            }

            if wasCancelled {
                // 只取消了当前任务：不计入失败，继续下一个。
                updateBatchCompleted += 1
                activeUpdateApp = nil
                updatingAppName = nil
                updatingAppPath = nil
                continue
            }

            if case .homebrewCask = item.app.installSource, didUpdate {
                lastUpdatedHomebrewApp = item.app
            }

            if let message = errorMessage ?? downloadFailurePrompt?.message {
                if updateBatchTotal > 1 {
                    updateFailures.append("\(item.app.name)：\(message)")
                    errorMessage = nil
                    downloadFailurePrompt = nil
                }
            }

            updateBatchCompleted += 1
            activeUpdateApp = nil
            updatingAppName = nil
            updatingAppPath = nil
        }

        if Task.isCancelled || isCancellingAllUpdates {
            pendingUpdates.removeAll()
        }

        if !Task.isCancelled, !isCancellingAllUpdates, !updateFailures.isEmpty {
            let failures = updateFailures
            errorMessage = "\(failures.count) 个应用未能完成更新：\n" + failures.joined(separator: "\n")
        }

        cancelAllPrefetches()
        updateQueueSummary = nil
        updatingAppName = nil
        updatingAppPath = nil
        queuedApps = []
        activeUpdateApp = nil
        updateWorkerTask = nil
        currentUpdateItemTask = nil
        isCancellingAllUpdates = false
        updateBatchCompleted = 0
        updateBatchTotal = 0
        updateFailures = []
    }

    func clearStatusMessage() {
        statusMessage = nil
    }

    func dismissDownloadFailurePrompt() {
        downloadFailurePrompt = nil
    }

    func openDownloadFailureWebsite(openURL: @MainActor (URL) -> Void) {
        guard let prompt = downloadFailurePrompt else {
            return
        }
        downloadFailurePrompt = nil
        openURL(prompt.websiteURL)
    }

    nonisolated private static func displayPath(_ url: URL) -> String {
        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        let path = url.path
        guard path.hasPrefix(homePath) else {
            return path
        }
        return "~" + path.dropFirst(homePath.count)
    }

    #if DEBUG
    func replaceAppsForTesting(_ apps: [AppRecord]) {
        self.apps = apps
    }
    #endif

    @discardableResult
    private func updateApp(
        _ app: AppRecord,
        openURL: @MainActor @escaping (URL) -> Void,
        refreshAfterHomebrewUpdate: Bool
    ) async -> Bool {
        switch app.installSource {
        case let .homebrewCask(token):
            return await updateHomebrewCask(
                app: app,
                token: token,
                refreshAfterUpdate: refreshAfterHomebrewUpdate
            )
        case .macAppStore:
            guard let updateURL = app.updateURL else {
                errorMessage = "缺少更新地址"
                return false
            }
            openURL(updateURL)
            return false
        case .manual, .sparkle:
            guard let updateURL = app.updateURL else {
                errorMessage = "缺少下载地址"
                return false
            }

            if Self.shouldDownloadPackage(for: app) {
                return await downloadPackage(from: updateURL, for: app)
            }

            openURL(updateURL)
            return false
        }
    }

    private static func canPrefetchPackage(for app: AppRecord) -> Bool {
        switch app.installSource {
        case .manual, .sparkle:
            return shouldDownloadPackage(for: app)
        case .homebrewCask, .macAppStore:
            return false
        }
    }

    private func startNextPrefetchIfNeeded() {
        guard isCurrentItemInstalling,
              !isCancellingAllUpdates,
              activePrefetchPath == nil else {
            return
        }

        let readyCount = prefetchedDownloads.values.filter(\.isCompleted).count
        guard readyCount < Self.maxPrefetchedReadyCount else {
            return
        }

        guard let nextItem = pendingUpdates.first(where: { pending in
            let path = pending.app.path.standardizedFileURL.path
            return Self.canPrefetchPackage(for: pending.app) && prefetchedDownloads[path] == nil
        }), let nextURL = nextItem.app.updateURL else {
            return
        }

        let nextApp = nextItem.app
        let appPath = nextApp.path.standardizedFileURL.path
        activePrefetchPath = appPath
        backgroundDownloadText = "正在后台下载：\(nextApp.name)..."

        let fileManager = self.fileManager
        let downloadsDirectory = self.downloadsDirectory
        let customDownloadData = self.customDownloadData
        var entryRef: PrefetchedDownload?
        let task = Task<PreparedPackage, Error> { [weak self] in
            try await Self.preparePackage(
                from: nextURL,
                fileManager: fileManager,
                downloadsDirectory: downloadsDirectory,
                customDownloadData: customDownloadData
            ) { [weak self] progress in
                guard let self else { return }
                if let entry = entryRef {
                    entry.latestProgress = progress
                    if entry.isForeground {
                        self.updateProgressText = Self.downloadProgressText(for: progress)
                        return
                    }
                }
                if self.activePrefetchPath == appPath {
                    self.backgroundDownloadText = Self.backgroundDownloadProgressText(
                        appName: nextApp.name,
                        progress: progress
                    )
                }
            }
        }
        let entry = PrefetchedDownload(app: nextApp, task: task)
        entryRef = entry
        prefetchedDownloads[appPath] = entry

        Task { @MainActor [weak self] in
            do {
                _ = try await task.value
                guard let self else { return }
                entry.isCompleted = true
                if self.activePrefetchPath == appPath {
                    self.activePrefetchPath = nil
                    if self.isCurrentItemInstalling {
                        self.backgroundDownloadText = "后台已就绪：\(nextApp.name)"
                        self.startNextPrefetchIfNeeded()
                    } else {
                        self.backgroundDownloadText = nil
                    }
                }
            } catch {
                guard let self else { return }
                if self.prefetchedDownloads[appPath] === entry {
                    self.prefetchedDownloads.removeValue(forKey: appPath)
                }
                if self.activePrefetchPath == appPath {
                    self.activePrefetchPath = nil
                    self.backgroundDownloadText = nil
                    if self.isCurrentItemInstalling && !Self.isCancellation(error) {
                        self.startNextPrefetchIfNeeded()
                    }
                }
            }
        }
    }

    private nonisolated static func preparePackage(
        from url: URL,
        fileManager: FileManager,
        downloadsDirectory: URL?,
        customDownloadData: (@Sendable (URL, @escaping @MainActor (DownloadProgress) async -> Void) async throws -> Data)?,
        onDownloaded: (@MainActor () -> Void)? = nil,
        reportProgress: @escaping @MainActor (DownloadProgress) async -> Void
    ) async throws -> PreparedPackage {
        let downloadsURL = try await Task.detached(priority: .userInitiated) {
            try Self.appManDownloadsDirectory(fileManager: fileManager, downloadsDirectory: downloadsDirectory)
        }.value
        if let existingPackageURL = Self.existingDestinationURL(
            for: url,
            in: downloadsURL,
            fileManager: fileManager
        ) {
            return .existingPackage(existingPackageURL)
        }

        if let customDownloadData {
            let data = try await customDownloadData(url, reportProgress)
            if let onDownloaded {
                await onDownloaded()
            }
            let destinationURL = try await Task.detached(priority: .userInitiated) {
                let packageURL = try Self.validatedPackageURL(data: data, sourceURL: url)
                let destinationURL = Self.uniqueDestinationURL(
                    for: packageURL,
                    in: downloadsURL,
                    fileManager: fileManager
                )
                try data.write(to: destinationURL, options: [.atomic])
                return destinationURL
            }.value
            return .downloadedPackage(destinationURL)
        }

        let destinationURL = try await streamDownloadToFile(
            from: url,
            into: downloadsURL,
            fileManager: fileManager,
            reportProgress: reportProgress
        )
        if let onDownloaded {
            await onDownloaded()
        }
        return .downloadedPackage(destinationURL)
    }

    private func downloadPackage(from url: URL, for app: AppRecord) async -> Bool {
        isUpdatingApp = true
        updateProgressText = "正在准备下载..."
        errorMessage = nil
        downloadFailurePrompt = nil
        var didDownload = false
        var downloadedPackageURL: URL?
        let appPath = app.path.standardizedFileURL.path
        defer {
            isCurrentItemInstalling = false
            if activePrefetchPath == nil {
                backgroundDownloadText = nil
            }
        }

        do {
            let prepared: PreparedPackage
            if let prefetched = prefetchedDownloads.removeValue(forKey: appPath) {
                prefetched.isForeground = true
                if activePrefetchPath == appPath {
                    activePrefetchPath = nil
                    backgroundDownloadText = nil
                }
                if let latestProgress = prefetched.latestProgress {
                    updateProgressText = Self.downloadProgressText(for: latestProgress)
                } else if !prefetched.isCompleted {
                    updateProgressText = "正在下载安装包..."
                }
                prepared = try await withTaskCancellationHandler {
                    try await prefetched.task.value
                } onCancel: {
                    prefetched.task.cancel()
                }
                isCurrentItemInstalling = true
                startNextPrefetchIfNeeded()
            } else {
                let fileManager = self.fileManager
                let downloadsDirectory = self.downloadsDirectory
                let customDownloadData = self.customDownloadData
                updateProgressText = "正在下载安装包..."
                prepared = try await Self.preparePackage(
                    from: url,
                    fileManager: fileManager,
                    downloadsDirectory: downloadsDirectory,
                    customDownloadData: customDownloadData,
                    onDownloaded: { [weak self] in
                        guard let self else { return }
                        self.updateProgressText = "正在保存安装包..."
                        self.isCurrentItemInstalling = true
                        self.startNextPrefetchIfNeeded()
                    },
                    reportProgress: { [weak self] progress in
                        self?.updateProgressText = Self.downloadProgressText(for: progress)
                    }
                )
            }

            let destinationURL: URL
            switch prepared {
            case let .existingPackage(existingPackageURL):
                updateProgressText = "正在打开下载位置..."
                revealDownloadedPackage(existingPackageURL)
                didDownload = true
                updateProgressText = nil
                isUpdatingApp = false
                return didDownload
            case let .downloadedPackage(url):
                destinationURL = url
            }
            downloadedPackageURL = destinationURL
            if !isCurrentItemInstalling {
                isCurrentItemInstalling = true
                startNextPrefetchIfNeeded()
            }

            if Self.canAutomaticallyInstall(destinationURL) {
                updateProgressText = destinationURL.pathExtension.lowercased() == "dmg"
                    ? "正在挂载磁盘镜像并安装 App..."
                    : "正在解压缩并安装 App..."
                let installer = downloadedAppInstaller
                let result = try await Task.detached(priority: .userInitiated) {
                    try installer.install(
                        packageURL: destinationURL,
                        replacing: app,
                        expectedSHA256: app.updatePackageSHA256
                    ) { [weak self] progress in
                        Task { @MainActor [weak self] in
                            switch progress {
                            case .requestingQuit:
                                self?.updateProgressText = "正在请求 \(app.name) 退出..."
                            case .waitingForQuit:
                                self?.updateProgressText = "正在等待 \(app.name) 完全退出..."
                            case .replacingApplication:
                                self?.updateProgressText = "正在替换 App..."
                            case .reopeningApplication:
                                self?.updateProgressText = "正在重新打开 \(app.name)..."
                            }
                        }
                    }
                }.value

                switch result {
                case .installed:
                    updateProgressText = "正在刷新 App 信息..."
                    try refreshInstalledApp(app)
                    updateProgressText = "正在将安装包移到废纸篓..."
                    let failedPackages = await recycleItems([destinationURL])
                    statusMessage = failedPackages.isEmpty
                        ? "\(app.name) 已更新"
                        : "\(app.name) 已更新，但安装包未能移到废纸篓"
                case .requiresManualInstallation:
                    updateProgressText = "正在打开安装包..."
                    openDownloadedPackage(destinationURL)
                }
            } else {
                updateProgressText = "正在打开安装包..."
                openDownloadedPackage(destinationURL)
            }
            didDownload = true
        } catch where Self.isCancellation(error) {
            statusMessage = "已取消下载"
            didDownload = false
        } catch DownloadedAppInstallerError.unableToQuitApplication(let name) {
            errorMessage = "\(name) 未能完全退出，已取消更新；旧版本未被替换"
            didDownload = false
        } catch DownloadedAppInstallerError.unableToReopenApplication(let name) {
            try? refreshInstalledApp(app)
            let failedPackages = if let downloadedPackageURL {
                await recycleItems([downloadedPackageURL])
            } else {
                []
            }
            errorMessage = failedPackages.isEmpty
                ? "\(name) 已完成更新，但无法自动重新打开"
                : "\(name) 已完成更新，但无法自动重新打开；安装包未能移到废纸篓"
            didDownload = true
        } catch let error as DownloadedAppInstallerError {
            errorMessage = "更新失败：\(error.localizedDescription)"
        } catch {
            let message = "下载失败：\(error.localizedDescription)"
            if let websiteURL = manualDownloadPage(for: app) {
                downloadFailurePrompt = DownloadFailurePrompt(
                    appName: app.name,
                    message: message,
                    websiteURL: websiteURL
                )
            } else {
                errorMessage = message
            }
        }

        updateProgressText = nil
        isUpdatingApp = false
        return didDownload
    }

    private func manualDownloadPage(for app: AppRecord) -> URL? {
        if let recipe = try? recipeValidationService.matchingRecipe(for: app),
           let updatePageURL = recipe.updatePageURL {
            return updatePageURL
        }

        guard let updateURL = app.updateURL,
              let scheme = updateURL.scheme,
              let host = updateURL.host(percentEncoded: false) else {
            return nil
        }

        let pathComponents = updateURL.pathComponents.filter { $0 != "/" }
        if host.localizedCaseInsensitiveCompare("github.com") == .orderedSame,
           pathComponents.count >= 2 {
            return URL(string: "\(scheme)://\(host)/\(pathComponents[0])/\(pathComponents[1])/releases/latest")
        }

        return URL(string: "\(scheme)://\(host)")
    }

    private func updateHomebrewCask(
        app: AppRecord,
        token: String,
        refreshAfterUpdate: Bool
    ) async -> Bool {
        isUpdatingApp = true
        updateProgressText = "正在通过 Homebrew 更新 \(token)..."
        errorMessage = nil
        var didUpdate = false

        do {
            let updater = homebrewUpdater
            try await Task.detached(priority: .userInitiated) {
                try updater.update(token: token)
            }.value
            didUpdate = true
            if refreshAfterUpdate {
                await refreshHomebrewUpdateStatuses(preferredApp: app)
            }
        } catch CommandError.executableNotFound("brew") {
            errorMessage = "Homebrew 不可用"
        } catch {
            errorMessage = HomebrewErrorFormatter.userFacingMessage(from: error)
        }

        updateProgressText = nil
        isUpdatingApp = false
        return didUpdate
    }

    private func refreshHomebrewUpdateStatuses(preferredApp: AppRecord? = nil) async {
        updateProgressText = "正在刷新 Homebrew App 状态..."

        do {
            let checker = makeUpdateChecker()
            let appBundleReader = self.appBundleReader
            let appCache = self.appCache
            let currentApps = apps
            let homebrewApps = currentApps.filter { app in
                if case .homebrewCask = app.installSource {
                    return app.updateStatus != .ignored
                }
                return false
            }
            guard !homebrewApps.isEmpty else {
                return
            }

            let checkedApps = try await Task.detached(priority: .userInitiated) {
                let refreshedApps = homebrewApps.map { app in
                    (try? appBundleReader.refreshMetadata(for: app)) ?? app
                }
                return try checker.checkUpdates(for: refreshedApps)
            }.value

            let checkedByPath = Dictionary(checkedApps.map { ($0.path, $0) }) { _, latest in latest }
            apps = currentApps.map { existingApp in
                guard case .homebrewCask = existingApp.installSource,
                      let checkedApp = checkedByPath[existingApp.path] else {
                    return existingApp
                }
                return Self.preservingLastSuccessfulUpdateIfNeeded(
                    previous: existingApp,
                    checked: checkedApp
                )
            }
            try appCache.save(apps)

            if let preferredApp,
               apps.contains(where: { $0.path == preferredApp.path }) {
                statusMessage = "\(preferredApp.name) 已更新"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    nonisolated private static func markIgnored(_ apps: [AppRecord], ignoredApps: [IgnoredAppRecord]) -> [AppRecord] {
        let ignoredAppPaths = Set(ignoredApps.map(\.path))
        return apps.map { app in
            guard ignoredAppPaths.contains(app.path) else {
                return app
            }

            var ignoredApp = app
            ignoredApp.updateStatus = .ignored
            return ignoredApp
        }
    }

    /// 重新扫描只刷新应用元数据，保留上次检查得到的更新信息。
    nonisolated static func mergingCachedUpdateInfo(
        _ scannedApps: [AppRecord],
        with cachedApps: [AppRecord]
    ) -> [AppRecord] {
        let cachedByPath = Dictionary(
            cachedApps.map { ($0.path.standardizedFileURL.path, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return scannedApps.map { app in
            guard let cached = cachedByPath[app.path.standardizedFileURL.path] else {
                return app
            }
            var merged = app
            merged.updateStatus = cached.updateStatus
            merged.updateURL = cached.updateURL
            merged.updateURLIsDirectDownload = cached.updateURLIsDirectDownload
            merged.updatePackageSHA256 = cached.updatePackageSHA256
            return merged
        }
    }

    nonisolated private static func pruneExistingApps(
        _ apps: [AppRecord],
        fileManager: FileManager
    ) -> [AppRecord] {
        AppScanner.deduplicated(
            apps.filter { fileManager.fileExists(atPath: $0.path.path) }
        )
    }

    nonisolated private static func reconcileCachedUpdateStatuses(_ apps: [AppRecord]) -> [AppRecord] {
        apps.map { app in
            guard case let .updateAvailable(installedVersion, latestVersion) = app.updateStatus,
                  let currentVersion = app.shortVersion,
                  installedVersion != currentVersion else {
                return app
            }

            var reconciledApp = app
            if AppVersionComparator.isLatestVersion(latestVersion, newerThan: currentVersion) {
                reconciledApp.updateStatus = .updateAvailable(
                    installedVersion: currentVersion,
                    latestVersion: latestVersion
                )
            } else {
                reconciledApp.updateStatus = .upToDate
            }
            return reconciledApp
        }
    }

    nonisolated private static func preservingLastSuccessfulUpdateIfNeeded(
        previous: AppRecord,
        checked: AppRecord
    ) -> AppRecord {
        guard case .checkFailed = checked.updateStatus else {
            return checked
        }

        switch previous.updateStatus {
        case .upToDate, .updateAvailable:
            return previous
        default:
            return checked
        }
    }

    nonisolated static func shouldDownloadPackage(for app: AppRecord) -> Bool {
        guard let updateURL = app.updateURL else {
            return false
        }
        return app.updateURLIsDirectDownload || isPackageURL(updateURL)
    }

    nonisolated private static func isPackageURL(_ url: URL) -> Bool {
        ["dmg", "pkg", "zip"].contains(url.pathExtension.lowercased())
    }

    nonisolated private static func canAutomaticallyInstall(_ url: URL) -> Bool {
        ["dmg", "zip"].contains(url.pathExtension.lowercased())
    }

    nonisolated static func validatedPackageURL(data: Data, sourceURL: URL) throws -> URL {
        let extensionName: String
        if data.starts(with: Data([0x50, 0x4B])) {
            extensionName = "zip"
        } else if data.starts(with: Data("xar!".utf8)) {
            extensionName = "pkg"
        } else if let preview = String(data: data.prefix(512), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
                  preview.hasPrefix("<!doctype html") || preview.hasPrefix("<html") {
            throw DownloadedPackageError.invalidContentType
        } else {
            return sourceURL
        }

        guard sourceURL.pathExtension.isEmpty else {
            return sourceURL
        }
        return sourceURL.appendingPathExtension(extensionName)
    }

    nonisolated static func validatedPackageURL(at fileURL: URL, sourceURL: URL) throws -> URL {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let headerData = try handle.read(upToCount: 512) ?? Data()
        return try validatedPackageURL(data: headerData, sourceURL: sourceURL)
    }

    private func refreshInstalledApp(_ app: AppRecord) throws {
        guard let index = apps.firstIndex(where: { $0.id == app.id && $0.path == app.path }) else {
            return
        }

        var refreshedApp = try appBundleReader.refreshMetadata(for: app)
        refreshedApp.updateStatus = .upToDate
        apps[index] = refreshedApp
        try appCache.save(apps)
    }

    nonisolated private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }

        guard let urlError = error as? URLError else {
            return false
        }
        return urlError.code == .cancelled
    }

    nonisolated private static func appManDownloadsDirectory(
        fileManager: FileManager,
        downloadsDirectory: URL?
    ) throws -> URL {
        let downloadsURL = downloadsDirectory
            ?? fileManager.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads", isDirectory: true)
        let appManURL = downloadsURL.appendingPathComponent("AppMan", isDirectory: true)
        try fileManager.createDirectory(at: appManURL, withIntermediateDirectories: true)
        return appManURL
    }

    nonisolated static func downloadProgressText(for progress: DownloadProgress) -> String {
        guard let totalBytes = progress.totalBytes, totalBytes > 0 else {
            return "正在下载安装包...\n已下载 \(formatByteCount(progress.bytesReceived))"
        }

        let percentage = max(0, min(100, Int((Double(progress.bytesReceived) / Double(totalBytes) * 100).rounded())))
        return "正在下载安装包...\n总大小 \(formatByteCount(totalBytes))，已下载 \(formatByteCount(progress.bytesReceived)) (\(percentage)%)"
    }

    nonisolated static func backgroundDownloadProgressText(appName: String, progress: DownloadProgress) -> String {
        guard let totalBytes = progress.totalBytes, totalBytes > 0 else {
            return "正在后台下载：\(appName)（已下载 \(formatByteCount(progress.bytesReceived))）"
        }

        let percentage = max(0, min(100, Int((Double(progress.bytesReceived) / Double(totalBytes) * 100).rounded())))
        return "正在后台下载：\(appName)（\(percentage)%）"
    }

    nonisolated static func checkUpdateProgressText(completed: Int, total: Int) -> String {
        "正在检查更新... (\(completed)/\(total))"
    }

    nonisolated private static func formatByteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    nonisolated static func uniqueDestinationURL(
        for sourceURL: URL,
        in directoryURL: URL,
        fileManager: FileManager
    ) -> URL {
        let filename = destinationFilename(for: sourceURL)
        let baseURL = destinationURL(for: sourceURL, in: directoryURL)
        guard fileManager.fileExists(atPath: baseURL.path) else {
            return baseURL
        }

        let extensionName = baseURL.pathExtension
        let stem = extensionName.isEmpty
            ? baseURL.lastPathComponent
            : baseURL.deletingPathExtension().lastPathComponent

        for index in 2...999 {
            let candidateName = extensionName.isEmpty
                ? "\(stem)-\(index)"
                : "\(stem)-\(index).\(extensionName)"
            let candidateURL = directoryURL.appendingPathComponent(candidateName)
            if !fileManager.fileExists(atPath: candidateURL.path) {
                return candidateURL
            }
        }

        return directoryURL.appendingPathComponent("\(UUID().uuidString)-\(filename)")
    }

    nonisolated private static func existingDestinationURL(
        for sourceURL: URL,
        in directoryURL: URL,
        fileManager: FileManager
    ) -> URL? {
        // Redirect-style download URLs such as VS Code's /stable have no
        // reliable filename. Validate and name those responses after download
        // instead of reusing an extensionless file with an unknown format.
        guard !sourceURL.pathExtension.isEmpty else {
            return nil
        }
        let destinationURL = destinationURL(for: sourceURL, in: directoryURL)
        return fileManager.fileExists(atPath: destinationURL.path) ? destinationURL : nil
    }

    nonisolated private static func destinationURL(for sourceURL: URL, in directoryURL: URL) -> URL {
        let filename = destinationFilename(for: sourceURL)
        return directoryURL.appendingPathComponent(filename)
    }

    nonisolated private static func destinationFilename(for sourceURL: URL) -> String {
        sourceURL.lastPathComponent.isEmpty ? "AppManDownload" : sourceURL.lastPathComponent
    }
}

private let downloadRetryLimit = 3
private let downloadRetryDelaysNanoseconds: [UInt64] = [
    300_000_000,
    1_000_000_000,
    2_000_000_000,
]

func recommendedMultipartPartCount(for totalBytes: Int64) -> Int {
    if totalBytes < 512 * 1024 {
        return 1
    }
    if totalBytes < 16 * 1024 * 1024 {
        return 5
    }
    return 8
}

func streamDownloadData(
    from url: URL,
    partialBaseDirectory: URL = partialDownloadsBaseDirectory,
    reportProgress: @escaping @MainActor (DownloadProgress) async -> Void
) async throws -> Data {
    var effectiveURL = url
    do {
        if let info = try await downloadRangeInfo(for: url) {
            effectiveURL = info.resolvedURL
            let partCount = recommendedMultipartPartCount(for: info.totalBytes)
            if info.totalBytes > 0, info.acceptsRanges, partCount > 1 {
                do {
                    return try await multipartDownloadData(
                        from: url,
                        info: info,
                        partialBaseDirectory: partialBaseDirectory,
                        partCount: partCount,
                        reportProgress: reportProgress
                    )
                } catch where isDownloadCancellation(error) {
                    throw error
                } catch where isRangeRejection(error) {
                    // 服务器实际不支持 Range 时清理临时分片，改用单线程。
                } catch {
                    // 网络错误保留已下载分片，重试或重启 App 后按偏移续传。
                    throw error
                }
            }
        }
    } catch where isDownloadCancellation(error) {
        throw error
    } catch {
        // HEAD 探测失败时直接使用兼容性更好的单线程下载。
    }

    return try await singleDownloadData(from: effectiveURL, reportProgress: reportProgress)
}

func streamDownloadToFile(
    from url: URL,
    into directoryURL: URL,
    partialBaseDirectory: URL = partialDownloadsBaseDirectory,
    fileManager: FileManager = .default,
    reportProgress: @escaping @MainActor (DownloadProgress) async -> Void
) async throws -> URL {
    let tempFileURL = directoryURL.appendingPathComponent(
        ".AppMan-\(UUID().uuidString).download",
        isDirectory: false
    )
    do {
        var effectiveURL = url
        var downloadedToTempFile = false
        do {
            if let info = try await downloadRangeInfo(for: url) {
                effectiveURL = info.resolvedURL
                let partCount = recommendedMultipartPartCount(for: info.totalBytes)
                if info.totalBytes > 0, info.acceptsRanges, partCount > 1 {
                    do {
                        try await multipartDownloadToFile(
                            from: url,
                            info: info,
                            partialBaseDirectory: partialBaseDirectory,
                            partCount: partCount,
                            destinationURL: tempFileURL,
                            fileManager: fileManager,
                            reportProgress: reportProgress
                        )
                        downloadedToTempFile = true
                    } catch where isDownloadCancellation(error) {
                        throw error
                    } catch where isRangeRejection(error) {
                        // 服务器实际不支持 Range 时清理临时分片，改用单线程。
                    } catch {
                        // 网络错误保留已下载分片，重试或重启 App 后按偏移续传。
                        throw error
                    }
                }
            }
        } catch where isDownloadCancellation(error) {
            throw error
        } catch {
            // HEAD 探测失败时直接使用兼容性更好的单线程下载。
        }

        if !downloadedToTempFile {
            try await singleDownloadToFile(
                from: effectiveURL,
                destinationURL: tempFileURL,
                fileManager: fileManager,
                reportProgress: reportProgress
            )
        }

        let packageURL = try AppListViewModel.validatedPackageURL(at: tempFileURL, sourceURL: url)
        let destinationURL = AppListViewModel.uniqueDestinationURL(
            for: packageURL,
            in: directoryURL,
            fileManager: fileManager
        )
        try fileManager.moveItem(at: tempFileURL, to: destinationURL)
        return destinationURL
    } catch {
        try? fileManager.removeItem(at: tempFileURL)
        throw error
    }
}

private func isRangeRejection(_ error: Error) -> Bool {
    guard let error = error as? MultipartDownloadError else {
        return false
    }
    switch error {
    case .rangeNotSupported, .incorrectContentRange:
        return true
    default:
        return false
    }
}

private enum DownloadedPackageError: LocalizedError {
    case invalidContentType

    var errorDescription: String? {
        "下载地址返回的不是安装包"
    }
}

struct DownloadByteRange: Equatable, Sendable {
    let lowerBound: Int64
    let upperBound: Int64

    var length: Int64 {
        upperBound - lowerBound + 1
    }

    var headerValue: String {
        "bytes=\(lowerBound)-\(upperBound)"
    }
}

extension DownloadByteRange {
    /// 已下载部分之后的剩余区间；nil 表示该分片已经完整。
    func remaining(afterDownloaded downloadedBytes: Int64) -> DownloadByteRange? {
        guard downloadedBytes > 0 else {
            return self
        }
        guard downloadedBytes < length else {
            return downloadedBytes == length ? nil : self
        }
        return DownloadByteRange(lowerBound: lowerBound + downloadedBytes, upperBound: upperBound)
    }
}

func multipartByteRanges(totalBytes: Int64, partCount: Int) -> [DownloadByteRange] {
    guard totalBytes > 0, partCount > 0 else {
        return []
    }

    let actualPartCount = min(Int64(partCount), totalBytes)
    return (0..<actualPartCount).map { index in
        let lowerBound = totalBytes * index / actualPartCount
        let upperBound = totalBytes * (index + 1) / actualPartCount - 1
        return DownloadByteRange(lowerBound: lowerBound, upperBound: upperBound)
    }
}

private struct DownloadRangeInfo {
    let resolvedURL: URL
    let totalBytes: Int64
    let acceptsRanges: Bool
    let etag: String?
    let lastModified: String?
}

private func downloadRangeInfo(for url: URL) async throws -> DownloadRangeInfo? {
    var request = URLRequest(url: url)
    request.httpMethod = "HEAD"
    request.timeoutInterval = 20
    let (_, response) = try await DownloadSessionRouter.shared.data(for: request)
    guard let httpResponse = response as? HTTPURLResponse,
          (200...299).contains(httpResponse.statusCode) else {
        return nil
    }
    return DownloadRangeInfo(
        resolvedURL: response.url ?? url,
        totalBytes: response.expectedContentLength,
        acceptsRanges: httpResponse.value(forHTTPHeaderField: "Accept-Ranges")?
            .lowercased()
            .contains("bytes") == true,
        etag: httpResponse.value(forHTTPHeaderField: "ETag"),
        lastModified: httpResponse.value(forHTTPHeaderField: "Last-Modified")
    )
}

private struct DownloadPartialMetadata: Codable, Equatable, Sendable {
    let url: String
    let totalBytes: Int64
    let etag: String?
    let lastModified: String?
}

private enum DownloadPartialStoreError: LocalizedError {
    case incompleteParts

    var errorDescription: String? {
        "已下载的分片不完整"
    }
}

/// 每个分片一个独立临时文件，重启后可按文件长度续传。
struct DownloadPartialStore: @unchecked Sendable {
    let directoryURL: URL
    private let partialMetadata: DownloadPartialMetadata
    private let fileManager: FileManager

    init(
        baseDirectory: URL,
        url: URL,
        totalBytes: Int64,
        etag: String?,
        lastModified: String?,
        fileManager: FileManager
    ) {
        let key = Self.directoryKey(for: url)
        directoryURL = baseDirectory.appendingPathComponent(key, isDirectory: true)
        partialMetadata = DownloadPartialMetadata(
            url: url.absoluteString,
            totalBytes: totalBytes,
            etag: etag,
            lastModified: lastModified
        )
        self.fileManager = fileManager
    }

    static func directoryKey(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    func prepare() throws {
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        if loadMetadata() != partialMetadata {
            removeParts()
        }
        try saveMetadata()
    }

    func partURL(index: Int) -> URL {
        directoryURL.appendingPathComponent("part-\(index)", isDirectory: false)
    }

    func partLength(index: Int) -> Int64 {
        let attributes = try? fileManager.attributesOfItem(atPath: partURL(index: index).path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    func existingBytes(partCount: Int) -> Int64 {
        (0..<partCount).reduce(0) { $0 + partLength(index: $1) }
    }

    func append(_ data: Data, toPart index: Int) throws {
        let writer = try makeWriter(index: index)
        do {
            guard writer.append(data) else {
                throw DownloadPartialStoreError.incompleteParts
            }
            try writer.close()
        } catch {
            try? writer.close()
            throw error
        }
    }

    func makeWriter(index: Int) throws -> DownloadPartWriter {
        try DownloadPartWriter(url: partURL(index: index), fileManager: fileManager)
    }

    func mergedData(partCount: Int, expectedTotalBytes: Int64) throws -> Data {
        var data = Data()
        data.reserveCapacity(Int(expectedTotalBytes))
        for index in 0..<partCount {
            let partURL = partURL(index: index)
            guard fileManager.fileExists(atPath: partURL.path) else {
                throw DownloadPartialStoreError.incompleteParts
            }
            data.append(try Data(contentsOf: partURL, options: .mappedIfSafe))
        }
        guard Int64(data.count) == expectedTotalBytes else {
            throw DownloadPartialStoreError.incompleteParts
        }
        return data
    }

    func mergeToFile(partCount: Int, expectedTotalBytes: Int64, destinationURL: URL) throws {
        let parentURL = destinationURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: parentURL, withIntermediateDirectories: true)
        let stagingURL = parentURL.appendingPathComponent(
            ".\(destinationURL.lastPathComponent).\(UUID().uuidString).merge",
            isDirectory: false
        )
        let copyChunkSize = 1_048_576
        var totalWritten: Int64 = 0

        do {
            try Data().write(to: stagingURL)
            let outputHandle = try FileHandle(forWritingTo: stagingURL)
            do {
                for index in 0..<partCount {
                    let partURL = partURL(index: index)
                    guard fileManager.fileExists(atPath: partURL.path) else {
                        throw DownloadPartialStoreError.incompleteParts
                    }
                    let inputHandle = try FileHandle(forReadingFrom: partURL)
                    defer { try? inputHandle.close() }
                    while let chunk = try inputHandle.read(upToCount: copyChunkSize), !chunk.isEmpty {
                        try outputHandle.write(contentsOf: chunk)
                        totalWritten += Int64(chunk.count)
                    }
                }
                try outputHandle.close()
            } catch {
                try? outputHandle.close()
                throw error
            }

            guard totalWritten == expectedTotalBytes else {
                throw DownloadPartialStoreError.incompleteParts
            }
            if fileManager.fileExists(atPath: destinationURL.path) {
                try fileManager.removeItem(at: destinationURL)
            }
            try fileManager.moveItem(at: stagingURL, to: destinationURL)
        } catch {
            try? fileManager.removeItem(at: stagingURL)
            throw error
        }
    }

    func removeAll() {
        try? fileManager.removeItem(at: directoryURL)
    }

    private var metadataURL: URL {
        directoryURL.appendingPathComponent("metadata.json", isDirectory: false)
    }

    private func loadMetadata() -> DownloadPartialMetadata? {
        guard let data = try? Data(contentsOf: metadataURL) else {
            return nil
        }
        return try? JSONDecoder().decode(DownloadPartialMetadata.self, from: data)
    }

    private func saveMetadata() throws {
        try JSONEncoder().encode(partialMetadata).write(to: metadataURL, options: .atomic)
    }

    private func removeParts() {
        for url in (try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil
        )) ?? [] where url.lastPathComponent != metadataURL.lastPathComponent {
            try? fileManager.removeItem(at: url)
        }
    }
}

final class DownloadPartWriter: @unchecked Sendable {
    private static let flushThreshold = 256 * 1024

    private let url: URL
    private let fileManager: FileManager
    private let lock = NSLock()
    private var handle: FileHandle?
    private var buffer = Data()
    private var writeError: Error?
    private var isClosed = false
    private(set) var bytesWritten: Int64 = 0

    init(url: URL, fileManager: FileManager) throws {
        self.url = url
        self.fileManager = fileManager
        if !fileManager.fileExists(atPath: url.path) {
            try Data().write(to: url)
        }
        let handle = try FileHandle(forWritingTo: url)
        bytesWritten = Int64(try handle.seekToEnd())
        self.handle = handle
        buffer.reserveCapacity(Self.flushThreshold)
    }

    @discardableResult
    func append(_ data: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed, writeError == nil, let handle else {
            return false
        }
        buffer.append(data)
        bytesWritten += Int64(data.count)
        guard buffer.count >= Self.flushThreshold else {
            return true
        }
        do {
            try handle.write(contentsOf: buffer)
            buffer.removeAll(keepingCapacity: true)
            return true
        } catch {
            writeError = error
            return false
        }
    }

    func truncate() throws {
        lock.lock()
        defer { lock.unlock() }
        buffer.removeAll(keepingCapacity: true)
        try handle?.truncate(atOffset: 0)
        bytesWritten = 0
    }

    func close() throws {
        lock.lock()
        let handle = self.handle
        let pendingBuffer = self.buffer
        self.buffer.removeAll(keepingCapacity: false)
        self.handle = nil
        isClosed = true
        var finalError = self.writeError
        lock.unlock()

        if finalError == nil, !pendingBuffer.isEmpty, let handle {
            do {
                try handle.write(contentsOf: pendingBuffer)
            } catch {
                finalError = error
            }
        }
        do {
            try handle?.close()
        } catch {
            if finalError == nil {
                finalError = error
            }
        }
        if let finalError {
            throw finalError
        }
    }
}

private var partialDownloadsBaseDirectory: URL {
    let downloadsURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads", isDirectory: true)
    return downloadsURL
        .appendingPathComponent("AppMan", isDirectory: true)
        .appendingPathComponent(".partial", isDirectory: true)
}

private func downloadMultipartParts(
    from url: URL,
    info: DownloadRangeInfo,
    partialBaseDirectory: URL,
    partCount: Int,
    fileManager: FileManager = .default,
    reportProgress: @escaping @MainActor (DownloadProgress) async -> Void
) async throws -> (store: DownloadPartialStore, partCount: Int) {
    let totalBytes = info.totalBytes
    let ranges = multipartByteRanges(totalBytes: totalBytes, partCount: partCount)
    let store = DownloadPartialStore(
        baseDirectory: partialBaseDirectory,
        url: url,
        totalBytes: totalBytes,
        etag: info.etag,
        lastModified: info.lastModified,
        fileManager: fileManager
    )
    try store.prepare()

    let initialBytes = ranges.enumerated().reduce(Int64(0)) { total, entry in
        let downloaded = store.partLength(index: entry.offset)
        return total + (downloaded > entry.element.length ? 0 : downloaded)
    }
    let progress = MultipartDownloadProgress(
        totalBytes: totalBytes,
        initialBytes: initialBytes,
        reportProgress: reportProgress
    )

    do {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, range) in ranges.enumerated() {
                group.addTask {
                    try await downloadPart(
                        index: index,
                        range: range,
                        primaryURL: info.resolvedURL,
                        fallbackURL: url,
                        totalBytes: totalBytes,
                        store: store,
                        progress: progress
                    )
                }
            }

            try await group.waitForAll()
        }
    } catch {
        progress.stop()
        if isRangeRejection(error) {
            store.removeAll()
        }
        throw error
    }

    progress.stop()
    return (store, ranges.count)
}

private func multipartDownloadData(
    from url: URL,
    info: DownloadRangeInfo,
    partialBaseDirectory: URL,
    partCount: Int,
    reportProgress: @escaping @MainActor (DownloadProgress) async -> Void
) async throws -> Data {
    let totalBytes = info.totalBytes
    guard totalBytes <= Int64(Int.max) else {
        throw MultipartDownloadError.fileTooLarge
    }

    let ranges = multipartByteRanges(totalBytes: totalBytes, partCount: partCount)
    guard ranges.count > 1 else {
        return try await singleDownloadData(from: info.resolvedURL, reportProgress: reportProgress)
    }

    let (store, actualPartCount) = try await downloadMultipartParts(
        from: url,
        info: info,
        partialBaseDirectory: partialBaseDirectory,
        partCount: partCount,
        reportProgress: reportProgress
    )
    let data: Data
    do {
        data = try store.mergedData(partCount: actualPartCount, expectedTotalBytes: totalBytes)
    } catch {
        throw MultipartDownloadError.incorrectPartLength
    }
    store.removeAll()
    await reportProgress(DownloadProgress(bytesReceived: totalBytes, totalBytes: totalBytes))
    return data
}

private func multipartDownloadToFile(
    from url: URL,
    info: DownloadRangeInfo,
    partialBaseDirectory: URL,
    partCount: Int,
    destinationURL: URL,
    fileManager: FileManager,
    reportProgress: @escaping @MainActor (DownloadProgress) async -> Void
) async throws {
    let totalBytes = info.totalBytes
    let (store, actualPartCount) = try await downloadMultipartParts(
        from: url,
        info: info,
        partialBaseDirectory: partialBaseDirectory,
        partCount: partCount,
        fileManager: fileManager,
        reportProgress: reportProgress
    )
    do {
        try store.mergeToFile(
            partCount: actualPartCount,
            expectedTotalBytes: totalBytes,
            destinationURL: destinationURL
        )
    } catch {
        throw MultipartDownloadError.incorrectPartLength
    }
    store.removeAll()
    await reportProgress(DownloadProgress(bytesReceived: totalBytes, totalBytes: totalBytes))
}

private func downloadPart(
    index: Int,
    range: DownloadByteRange,
    primaryURL: URL,
    fallbackURL: URL,
    totalBytes: Int64,
    store: DownloadPartialStore,
    progress: MultipartDownloadProgress
) async throws {
    var attempt = 0
    while true {
        try Task.checkCancellation()

        let downloadedBytes = store.partLength(index: index)
        if downloadedBytes > range.length {
            let writer = try store.makeWriter(index: index)
            do {
                try writer.truncate()
                try writer.close()
            } catch {
                try? writer.close()
                throw error
            }
            continue
        }
        guard let remainingRange = range.remaining(afterDownloaded: downloadedBytes) else {
            return
        }

        let requestURL = attempt == 0 ? primaryURL : fallbackURL
        do {
            try await downloadPartAttempt(
                index: index,
                range: remainingRange,
                url: requestURL,
                totalBytes: totalBytes,
                store: store,
                progress: progress
            )
            guard store.partLength(index: index) == range.length else {
                throw MultipartDownloadError.incorrectPartLength
            }
            return
        } catch where isDownloadCancellation(error) {
            throw error
        } catch where isRangeRejection(error) {
            throw error
        } catch {
            attempt += 1
            guard attempt <= downloadRetryLimit else {
                throw error
            }
            let delayIndex = min(attempt - 1, downloadRetryDelaysNanoseconds.count - 1)
            try await Task.sleep(nanoseconds: downloadRetryDelaysNanoseconds[delayIndex])
        }
    }
}

private func downloadPartAttempt(
    index: Int,
    range: DownloadByteRange,
    url: URL,
    totalBytes: Int64,
    store: DownloadPartialStore,
    progress: MultipartDownloadProgress
) async throws {
    var request = URLRequest(url: url)
    request.setValue(range.headerValue, forHTTPHeaderField: "Range")
    request.timeoutInterval = 60

    let writer = try store.makeWriter(index: index)
    let response: CollectedDownloadData
    do {
        response = try await collectDownloadData(
            request: request,
            collectsData: false,
            validateResponse: { response in
                try validateRangeResponseHeader(
                    response,
                    expectedRange: range,
                    totalBytes: totalBytes
                )
            }
        ) { chunk in
            if writer.append(chunk) {
                progress.add(Int64(chunk.count))
            }
        }
        try writer.close()
    } catch {
        try? writer.close()
        throw error
    }
    try validateRangeResponseBody(response, expectedRange: range)
}

private func singleDownloadData(
    from url: URL,
    reportProgress: @escaping @MainActor (DownloadProgress) async -> Void
) async throws -> Data {
    let progress = SingleDownloadProgress(reportProgress: reportProgress)
    let response = try await collectDownloadData(request: URLRequest(url: url)) { chunk in
        progress.add(Int64(chunk.count))
    } onResponse: { totalBytes in
        progress.setTotalBytes(totalBytes)
    }
    progress.stop()
    await reportProgress(DownloadProgress(
        bytesReceived: Int64(response.data.count),
        totalBytes: response.response.expectedContentLength > 0
            ? response.response.expectedContentLength
            : nil
    ))
    return response.data
}

private func singleDownloadToFile(
    from url: URL,
    destinationURL: URL,
    fileManager: FileManager,
    reportProgress: @escaping @MainActor (DownloadProgress) async -> Void
) async throws {
    let progress = SingleDownloadProgress(reportProgress: reportProgress)
    let writer = try DownloadPartWriter(url: destinationURL, fileManager: fileManager)
    let response: CollectedDownloadData
    do {
        response = try await collectDownloadData(
            request: URLRequest(url: url),
            collectsData: false
        ) { chunk in
            if writer.append(chunk) {
                progress.add(Int64(chunk.count))
            }
        } onResponse: { totalBytes in
            progress.setTotalBytes(totalBytes)
        }
        try writer.close()
    } catch {
        progress.stop()
        try? writer.close()
        throw error
    }
    progress.stop()
    await reportProgress(DownloadProgress(
        bytesReceived: response.bytesReceived,
        totalBytes: response.response.expectedContentLength > 0
            ? response.response.expectedContentLength
            : nil
    ))
}

private struct CollectedDownloadData: Sendable {
    let data: Data
    let response: URLResponse
    let bytesReceived: Int64
}

private func collectDownloadData(
    request: URLRequest,
    collectsData: Bool = true,
    validateResponse: @escaping @Sendable (URLResponse) throws -> Void = { _ in },
    onData: @escaping @Sendable (Data) -> Void,
    onResponse: @escaping @Sendable (Int64?) -> Void = { _ in }
) async throws -> CollectedDownloadData {
    let download = StreamingDataDownload(
        collectsData: collectsData,
        validateResponse: validateResponse,
        onData: onData,
        onResponse: onResponse
    )
    return try await withTaskCancellationHandler {
        try await download.start(request: request)
    } onCancel: {
        download.cancel()
    }
}

private func validateRangeResponseHeader(
    _ response: URLResponse,
    expectedRange: DownloadByteRange,
    totalBytes: Int64
) throws {
    guard let httpResponse = response as? HTTPURLResponse,
          httpResponse.statusCode == 206 else {
        throw MultipartDownloadError.rangeNotSupported
    }

    let expectedContentRange = "bytes \(expectedRange.lowerBound)-\(expectedRange.upperBound)/\(totalBytes)"
    guard httpResponse.value(forHTTPHeaderField: "Content-Range")?.lowercased() == expectedContentRange else {
        throw MultipartDownloadError.incorrectContentRange
    }
}

private func validateRangeResponseBody(
    _ response: CollectedDownloadData,
    expectedRange: DownloadByteRange
) throws {
    guard response.bytesReceived == expectedRange.length else {
        throw MultipartDownloadError.incorrectPartLength
    }
}

private final class DownloadSessionRouter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = DownloadSessionRouter()

    private let lock = NSLock()
    private var handlers: [Int: StreamingDataDownload] = [:]
    private let delegateQueue: OperationQueue
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 3600
        configuration.httpMaximumConnectionsPerHost = 12
        configuration.httpShouldUsePipelining = true
        configuration.waitsForConnectivity = true
        return URLSession(
            configuration: configuration,
            delegate: self,
            delegateQueue: delegateQueue
        )
    }()

    override private init() {
        let queue = OperationQueue()
        queue.name = "AppMan.DownloadSessionRouter"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        delegateQueue = queue
        super.init()
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }

    func makeDataTask(
        for request: URLRequest,
        handler: StreamingDataDownload
    ) -> URLSessionDataTask {
        let task = session.dataTask(with: request)
        lock.lock()
        handlers[task.taskIdentifier] = handler
        lock.unlock()
        return task
    }

    private func handler(for task: URLSessionTask) -> StreamingDataDownload? {
        lock.lock()
        defer { lock.unlock() }
        return handlers[task.taskIdentifier]
    }

    private func removeHandler(for task: URLSessionTask) -> StreamingDataDownload? {
        lock.lock()
        defer { lock.unlock() }
        return handlers.removeValue(forKey: task.taskIdentifier)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let handler = handler(for: dataTask) else {
            completionHandler(.cancel)
            return
        }
        handler.handleResponse(response, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        handler(for: dataTask)?.handleData(chunk)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        removeHandler(for: task)?.handleCompletion(error: error)
    }
}

private final class StreamingDataDownload: @unchecked Sendable {
    private let collectsData: Bool
    private let validateResponse: @Sendable (URLResponse) throws -> Void
    private let onData: @Sendable (Data) -> Void
    private let onResponse: @Sendable (Int64?) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<CollectedDownloadData, Error>?
    private var task: URLSessionDataTask?
    private var data = Data()
    private var bytesReceived: Int64 = 0
    private var response: URLResponse?
    private var responseError: Error?
    private var isCancelled = false

    init(
        collectsData: Bool,
        validateResponse: @escaping @Sendable (URLResponse) throws -> Void,
        onData: @escaping @Sendable (Data) -> Void,
        onResponse: @escaping @Sendable (Int64?) -> Void
    ) {
        self.collectsData = collectsData
        self.validateResponse = validateResponse
        self.onData = onData
        self.onResponse = onResponse
    }

    func start(request: URLRequest) async throws -> CollectedDownloadData {
        try await withCheckedThrowingContinuation { continuation in
            let task = DownloadSessionRouter.shared.makeDataTask(for: request, handler: self)

            lock.lock()
            self.continuation = continuation
            self.task = task
            let shouldCancel = isCancelled
            lock.unlock()

            if shouldCancel {
                task.cancel()
            } else {
                task.resume()
            }
        }
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    func handleResponse(
        _ response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        do {
            try validateResponse(response)
        } catch {
            lock.lock()
            responseError = error
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        lock.lock()
        self.response = response
        if collectsData,
           response.expectedContentLength > 0,
           response.expectedContentLength <= 256 * 1024 * 1024 {
            data.reserveCapacity(Int(response.expectedContentLength))
        }
        lock.unlock()
        onResponse(response.expectedContentLength > 0 ? response.expectedContentLength : nil)
        completionHandler(.allow)
    }

    func handleData(_ chunk: Data) {
        lock.lock()
        if collectsData {
            data.append(chunk)
        }
        bytesReceived += Int64(chunk.count)
        lock.unlock()
        onData(chunk)
    }

    func handleCompletion(error: Error?) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        self.task = nil
        let resultData = data
        let response = self.response
        let responseError = self.responseError
        let bytesReceived = self.bytesReceived
        lock.unlock()

        if let responseError {
            continuation?.resume(throwing: responseError)
            return
        }
        if let error {
            continuation?.resume(throwing: error)
            return
        }
        guard let response else {
            continuation?.resume(throwing: MultipartDownloadError.missingResponse)
            return
        }
        continuation?.resume(returning: CollectedDownloadData(
            data: resultData,
            response: response,
            bytesReceived: bytesReceived
        ))
    }
}

private let downloadProgressThrottleInterval: CFAbsoluteTime = 0.08

private final class MultipartDownloadProgress: @unchecked Sendable {
    private let totalBytes: Int64
    private let reportProgress: @MainActor (DownloadProgress) async -> Void
    private let lock = NSLock()
    private var bytesReceived: Int64
    private var hasReported = false
    private var lastReportTime: CFAbsoluteTime = 0
    private var isActive = true

    init(
        totalBytes: Int64,
        initialBytes: Int64 = 0,
        reportProgress: @escaping @MainActor (DownloadProgress) async -> Void
    ) {
        self.totalBytes = totalBytes
        self.reportProgress = reportProgress
        bytesReceived = initialBytes
    }

    func add(_ count: Int64) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        guard isActive else {
            lock.unlock()
            return
        }
        bytesReceived += count
        let progress = DownloadProgress(bytesReceived: bytesReceived, totalBytes: totalBytes)
        let shouldReport = !hasReported
            || (now - lastReportTime) >= downloadProgressThrottleInterval
            || bytesReceived == totalBytes
        if shouldReport {
            hasReported = true
            lastReportTime = now
        }
        lock.unlock()

        if shouldReport {
            Task { @MainActor [weak self] in
                guard let self, self.active else {
                    return
                }
                await self.reportProgress(progress)
            }
        }
    }

    func stop() {
        lock.lock()
        isActive = false
        lock.unlock()
    }

    private var active: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isActive
    }
}

private final class SingleDownloadProgress: @unchecked Sendable {
    private let reportProgress: @MainActor (DownloadProgress) async -> Void
    private let lock = NSLock()
    private var bytesReceived: Int64 = 0
    private var totalBytes: Int64?
    private var hasReported = false
    private var lastReportTime: CFAbsoluteTime = 0
    private var isActive = true

    init(reportProgress: @escaping @MainActor (DownloadProgress) async -> Void) {
        self.reportProgress = reportProgress
    }

    func setTotalBytes(_ totalBytes: Int64?) {
        lock.lock()
        self.totalBytes = totalBytes
        lock.unlock()
    }

    func add(_ count: Int64) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        guard isActive else {
            lock.unlock()
            return
        }
        bytesReceived += count
        let progress = DownloadProgress(bytesReceived: bytesReceived, totalBytes: totalBytes)
        let shouldReport = !hasReported
            || (now - lastReportTime) >= downloadProgressThrottleInterval
            || bytesReceived == totalBytes
        if shouldReport {
            hasReported = true
            lastReportTime = now
        }
        lock.unlock()

        if shouldReport {
            Task { @MainActor [weak self] in
                guard let self, self.active else {
                    return
                }
                await self.reportProgress(progress)
            }
        }
    }

    func stop() {
        lock.lock()
        isActive = false
        lock.unlock()
    }

    private var active: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isActive
    }
}

private enum MultipartDownloadError: LocalizedError {
    case fileTooLarge
    case missingResponse
    case rangeNotSupported
    case incorrectPartLength
    case incorrectContentRange

    var errorDescription: String? {
        switch self {
        case .fileTooLarge:
            return "文件过大"
        case .missingResponse:
            return "没有收到下载响应"
        case .rangeNotSupported:
            return "服务器不支持分块下载"
        case .incorrectPartLength:
            return "分块长度不正确"
        case .incorrectContentRange:
            return "分块范围响应不正确"
        }
    }
}

private func isDownloadCancellation(_ error: Error) -> Bool {
    if error is CancellationError {
        return true
    }
    return (error as? URLError)?.code == .cancelled
}
