import AppManCore
import Foundation

// 用与 App 相同的 Runner 验证 Recipe：
//   swift run AppManRecipeProbe                 检查全部 Recipe
//   swift run AppManRecipeProbe claude lark     只检查 id 或名称包含这些片段的 Recipe
//   swift run AppManRecipeProbe --no-download   跳过安装包地址探测
// 已安装的 App 取自 App 的扫描缓存；没有缓存时只报告最新版本和安装包地址。

let arguments = Array(CommandLine.arguments.dropFirst())
let probeDownloads = !arguments.contains("--no-download")
let filters = arguments.filter { !$0.hasPrefix("--") }.map { $0.lowercased() }

let store = FileUpdateRecipeStore()
let report: RecipeLoadReport
do {
    report = try store.loadReport()
} catch {
    FileHandle.standardError.write(Data("Recipe 读取失败：\(error.localizedDescription)\n".utf8))
    exit(2)
}

for failure in report.failures {
    print("[无法读取] \(failure.fileURL.lastPathComponent): \(failure.message)")
}
for id in report.staleOverrides {
    print("[过期覆盖] \(id)")
}

let cachedApps = (try? AppRecordCache().load()) ?? []
let service = UpdateRecipeValidationService(recipeStore: store)

let recipes = report.recipes.filter { recipe in
    filters.isEmpty || filters.contains { recipe.id.lowercased().contains($0) || recipe.name.lowercased().contains($0) }
}

var failedCount = 0
for recipe in recipes {
    let app = cachedApps.first { (try? service.matchingRecipe(for: $0))?.id == recipe.id }
        ?? AppRecord(
            id: recipe.id,
            name: recipe.name,
            bundleIdentifier: recipe.match.bundleIdentifier,
            shortVersion: nil,
            buildVersion: nil,
            path: URL(fileURLWithPath: "/Applications/\(recipe.name).app"),
            sizeBytes: 0,
            installSource: .manual(reason: "probe")
        )

    if recipe.source.isNone {
        print("[无来源] \(recipe.id)")
        continue
    }

    do {
        let result = try service.validate(app: app, recipe: recipe, probeDownload: probeDownloads)
        let installed = recipe.installedVersion == .buildVersion ? app.buildVersion : app.shortVersion
        var verdict = "已取到版本"
        if let latest = result.latestVersion, let installed {
            verdict = AppVersionComparator.isLatestVersion(latest, newerThan: installed) ? "有更新" : "最新"
        } else if result.latestVersion == nil {
            verdict = "失败"
            failedCount += 1
        }
        print("[\(verdict)] \(recipe.id): 已装=\(installed ?? "-") 最新=\(result.latestVersion ?? "-")")
        if let packageURL = result.packageURL {
            print("    包: \(packageURL.absoluteString)")
        }
        if let sha = result.packageSHA256 {
            print("    sha256: \(sha)")
        }
        if result.latestVersion == nil || (probeDownloads && !result.downloadIsValid) {
            print("    - \(result.downloadValidationMessage)")
            if result.latestVersion != nil, result.packageURL != nil {
                failedCount += 1
            }
        }
    } catch {
        failedCount += 1
        print("[失败] \(recipe.id): \(error.localizedDescription)")
    }
}

print("共 \(recipes.count) 个 Recipe，\(failedCount) 个异常")
exit(failedCount == 0 ? 0 : 1)
