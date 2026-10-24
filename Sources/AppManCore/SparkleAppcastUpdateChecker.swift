import Foundation

public struct SparkleAppcastUpdateChecker: AppUpdateChecking {
    private let fetchData: @Sendable (URL) throws -> Data
    private let recipeStore: any UpdateRecipeStoring

    public init(
        fetchData: @escaping @Sendable (URL) throws -> Data = { url in
            try SparkleAppcastUpdateChecker.defaultFetchData(url)
        },
        recipeStore: any UpdateRecipeStoring = CachedUpdateRecipeStore()
    ) {
        self.fetchData = fetchData
        self.recipeStore = recipeStore
    }

    public static func defaultFetchData(_ url: URL) throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("AppMan", forHTTPHeaderField: "User-Agent")
        return try URLSession.shared.synchronousData(for: request)
    }

    public func checkUpdates(for apps: [AppRecord]) throws -> [AppRecord] {
        try checkUpdates(for: apps, onProgress: { _ in })
    }

    public func checkUpdates(
        for apps: [AppRecord],
        onProgress: @escaping @Sendable (AppRecord) -> Void
    ) throws -> [AppRecord] {
        let recipes = try recipeStore.loadReport().recipes
        let evaluator = RecipeUpdateEvaluator(runner: UpdateRecipeRunner(fetchData: fetchData))
        return try LimitedConcurrentMap.map(apps, limit: 3, onResult: onProgress) { app in
            guard case let .sparkle(feedURL) = app.installSource else {
                var updatedApp = app
                updatedApp.updateStatus = .unsupported(reason: "暂不支持此安装渠道")
                return updatedApp
            }

            return checkUpdate(for: app, feedURL: feedURL, recipes: recipes, evaluator: evaluator)
        }
    }

    private func checkUpdate(
        for app: AppRecord,
        feedURL: URL,
        recipes: [UpdateRecipe],
        evaluator: RecipeUpdateEvaluator
    ) -> AppRecord {
        // 内置规则可以修正 Sparkle feed 的问题（预发布通道、需要查询参数等）；
        // `none` 规则表示没有更可靠的来源，仍然使用 App 自带的 feed。
        if let recipe = UpdateRecipeMatcher.bestRecipe(for: app, in: recipes),
           !recipe.source.isNone,
           let checkedApp = evaluator.evaluate(recipe, for: app) {
            return checkedApp
        }

        var updatedApp = app
        updatedApp.updateURL = feedURL
        updatedApp.updateURLIsDirectDownload = false
        updatedApp.updatePackageSHA256 = nil

        do {
            let data = try fetchData(feedURL)
            guard let release = SparkleReleaseParser.parseLatestRelease(from: data, baseURL: feedURL) else {
                updatedApp.updateStatus = .checkFailed(message: "Sparkle appcast 中没有版本信息")
                return updatedApp
            }

            if AppVersionComparator.isLatestVersion(release.latestVersion, newerThan: app.shortVersion) {
                if let packageURL = release.packageURL {
                    updatedApp.updateURL = packageURL
                    updatedApp.updateURLIsDirectDownload = true
                }
                updatedApp.updateStatus = .updateAvailable(
                    installedVersion: app.shortVersion,
                    latestVersion: release.latestVersion
                )
            } else {
                updatedApp.updateStatus = .upToDate
            }
        } catch {
            updatedApp.updateStatus = .checkFailed(message: error.localizedDescription)
        }

        return updatedApp
    }
}
