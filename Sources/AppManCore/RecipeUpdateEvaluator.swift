import Foundation

extension UpdateRecipe.Source {
    /// 给用户打开的参考页面；Recipe 没有 `updatePageURL` 时使用。
    func referenceURL(for architecture: PackageTargetArchitecture) -> URL? {
        switch self {
        case let .githubRelease(repo, _, _):
            return URL(string: "https://github.com/\(repo)/releases")
        case let .sparkle(feedURL, _):
            return feedURL.resolved(for: architecture).flatMap(URL.init(string:))
        case let .electronUpdater(url, _), let .json(url, _, _, _), let .redirect(url, _):
            return url.resolved(for: architecture).flatMap(URL.init(string:))
        case let .homebrewCask(token):
            return URL(string: "https://formulae.brew.sh/cask/\(token)")
        case let .html(checks, _, _):
            return checks.first?.url.resolved(for: architecture).flatMap(URL.init(string:))
        case let .heuristic(url, _):
            return url
        case .none:
            return nil
        }
    }
}

/// 把 Recipe 的检查结果写回 `AppRecord`。Sparkle 与手动安装两条检查路径共用，
/// 避免两处各写一套比较和状态映射。
struct RecipeUpdateEvaluator: Sendable {
    let runner: UpdateRecipeRunner
    let architecture: PackageTargetArchitecture

    init(runner: UpdateRecipeRunner, architecture: PackageTargetArchitecture = .current) {
        self.runner = runner
        self.architecture = architecture
    }

    /// 没有版本来源（`none`）或来源里取不到版本时返回 nil，由调用方决定退路。
    func evaluate(_ recipe: UpdateRecipe, for app: AppRecord) -> AppRecord? {
        var updatedApp = app
        updatedApp.updateURL = recipe.updatePageURL ?? recipe.source.referenceURL(for: architecture)
        updatedApp.updateURLIsDirectDownload = false
        updatedApp.updatePackageSHA256 = nil

        do {
            guard let release = try runner.latestRelease(using: recipe, for: app) else {
                return nil
            }

            let installedVersion = recipe.installedVersion(for: app)
            guard AppVersionComparator.isLatestVersion(release.latestVersion, newerThan: installedVersion) else {
                updatedApp.updateStatus = .upToDate
                return updatedApp
            }

            if let packageURL = release.packageURL {
                updatedApp.updateURL = packageURL
                updatedApp.updateURLIsDirectDownload = true
                updatedApp.updatePackageSHA256 = release.sha256
            }
            updatedApp.updateStatus = .updateAvailable(
                installedVersion: installedVersion,
                latestVersion: release.latestVersion
            )
        } catch let error as UpdateRecipeError {
            if case .unsupportedArchitecture = error {
                updatedApp.updateStatus = .unsupported(reason: error.localizedDescription)
            } else {
                updatedApp.updateStatus = .checkFailed(message: error.localizedDescription)
            }
        } catch {
            updatedApp.updateStatus = .checkFailed(message: error.localizedDescription)
        }

        return updatedApp
    }

    /// `none` 来源的状态。`noPublicChannel` 仍允许用户手动填写网址。
    func status(for reason: UpdateRecipe.NoneReason, recipe: UpdateRecipe, app: AppRecord) -> AppRecord {
        var updatedApp = app
        updatedApp.updateURL = recipe.updatePageURL
        updatedApp.updateURLIsDirectDownload = false
        updatedApp.updatePackageSHA256 = nil
        switch reason {
        case .bundled:
            updatedApp.updateStatus = .unsupported(reason: "随其他 App 一起更新，无需单独检查")
        case .selfUpdatesOnly:
            updatedApp.updateStatus = .unsupported(reason: "仅支持 App 自带的更新")
        case .noPublicChannel:
            updatedApp.updateStatus = .needsManualUpdateURL
        }
        return updatedApp
    }
}
