import AppManCore
import Foundation

// 用与 App 相同的 Runner 验证 Recipe：
//   swift run AppManRecipeProbe                                        检查全部 Recipe（默认当前架构）
//   swift run AppManRecipeProbe --architecture arm64 [filter ...]      指定 arm64 架构验证
//   swift run AppManRecipeProbe --architecture x86_64 [filter ...]     指定 x86_64 架构验证
//   swift run AppManRecipeProbe --architecture arm64 --recipe-file path/to/recipe.json
//   swift run AppManRecipeProbe --no-download                          跳过安装包地址探测
// 已安装的 App 取自 App 的扫描缓存；没有缓存时只报告最新版本和安装包地址。

struct ProbeCLIOptions {
    var architecture: PackageTargetArchitecture = .current
    var probeDownloads: Bool = true
    var recipeFiles: [URL] = []
    var filters: [String] = []
}

struct ProbeCLIError: Error {
    let message: String
}

private func printUsage() {
    let usage = """
    用法:
      AppManRecipeProbe [--architecture arm64|x86_64] [--no-download] [filter ...]
      AppManRecipeProbe [--architecture arm64|x86_64] [--no-download] --recipe-file <path> [--recipe-file <path> ...]
    """
    FileHandle.standardError.write(Data((usage + "\n").utf8))
}

private func parseArguments(_ rawArgs: [String]) -> Result<ProbeCLIOptions, ProbeCLIError> {
    var options = ProbeCLIOptions()
    var index = 0

    while index < rawArgs.count {
        let arg = rawArgs[index]
        switch arg {
        case "-h", "--help":
            printUsage()
            exit(0)
        case "--no-download":
            options.probeDownloads = false
        case "--architecture":
            index += 1
            guard index < rawArgs.count else {
                return .failure(ProbeCLIError(message: "--architecture 缺少参数值（支持 arm64 或 x86_64）"))
            }
            guard let arch = PackageTargetArchitecture(recipeKey: rawArgs[index]) else {
                return .failure(ProbeCLIError(message: "不支持的架构：\(rawArgs[index])（仅支持 arm64 或 x86_64）"))
            }
            options.architecture = arch
        case "--recipe-file":
            index += 1
            guard index < rawArgs.count else {
                return .failure(ProbeCLIError(message: "--recipe-file 缺少文件路径"))
            }
            options.recipeFiles.append(URL(fileURLWithPath: rawArgs[index]))
        default:
            if let value = arg.dropPrefix("--architecture=") {
                guard let arch = PackageTargetArchitecture(recipeKey: value) else {
                    return .failure(ProbeCLIError(message: "不支持的架构：\(value)（仅支持 arm64 或 x86_64）"))
                }
                options.architecture = arch
            } else if let value = arg.dropPrefix("--recipe-file=") {
                guard !value.isEmpty else {
                    return .failure(ProbeCLIError(message: "--recipe-file 缺少文件路径"))
                }
                options.recipeFiles.append(URL(fileURLWithPath: value))
            } else if arg.hasPrefix("--") {
                return .failure(ProbeCLIError(message: "未知参数：\(arg)"))
            } else {
                options.filters.append(arg.lowercased())
            }
        }
        index += 1
    }

    return .success(options)
}

private extension String {
    func dropPrefix(_ prefix: String) -> String? {
        guard hasPrefix(prefix) else { return nil }
        return String(dropFirst(prefix.count))
    }
}

let parsedOptions: ProbeCLIOptions
switch parseArguments(Array(CommandLine.arguments.dropFirst())) {
case let .success(options):
    parsedOptions = options
case let .failure(error):
    FileHandle.standardError.write(Data("参数错误：\(error.message)\n".utf8))
    printUsage()
    exit(2)
}

let store = FileUpdateRecipeStore()
var recipes: [UpdateRecipe] = []
var failedCount = 0

if !parsedOptions.recipeFiles.isEmpty {
    let decoder = JSONDecoder()
    for fileURL in parsedOptions.recipeFiles {
        do {
            let data = try Data(contentsOf: fileURL)
            let recipe = try decoder.decode(UpdateRecipe.self, from: data)
            recipes.append(recipe)
        } catch {
            failedCount += 1
            print("[无法读取] \(fileURL.path): \(error.localizedDescription)")
        }
    }
} else {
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

    recipes = report.recipes.filter { recipe in
        parsedOptions.filters.isEmpty || parsedOptions.filters.contains {
            recipe.id.lowercased().contains($0) || recipe.name.lowercased().contains($0)
        }
    }
}

let cachedApps = (try? AppRecordCache().load()) ?? []
let service = UpdateRecipeValidationService(
    recipeStore: store,
    architecture: parsedOptions.architecture
)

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
        let result = try service.validate(
            app: app,
            recipe: recipe,
            architecture: parsedOptions.architecture,
            probeDownload: parsedOptions.probeDownloads
        )
        let installed = recipe.installedVersion == .buildVersion ? app.buildVersion : app.shortVersion
        var verdict = "已取到版本"
        if let latest = result.latestVersion, let installed {
            verdict = AppVersionComparator.isLatestVersion(latest, newerThan: installed) ? "有更新" : "最新"
        } else if result.latestVersion == nil {
            verdict = "失败"
            failedCount += 1
        }
        print("[\(verdict)][\(parsedOptions.architecture.recipeKey)] \(recipe.id): 已装=\(installed ?? "-") 最新=\(result.latestVersion ?? "-")")
        if let packageURL = result.packageURL {
            print("    包: \(packageURL.absoluteString)")
        }
        if let sha = result.packageSHA256 {
            print("    sha256: \(sha)")
        }
        if result.latestVersion == nil || (parsedOptions.probeDownloads && !result.downloadIsValid) {
            print("    - \(result.downloadValidationMessage)")
            if result.latestVersion != nil, result.packageURL != nil {
                failedCount += 1
            }
        }
    } catch {
        failedCount += 1
        print("[失败][\(parsedOptions.architecture.recipeKey)] \(recipe.id): \(error.localizedDescription)")
    }
}

print("[\(parsedOptions.architecture.recipeKey)] 共 \(recipes.count) 个 Recipe，\(failedCount) 个异常")
exit(failedCount == 0 ? 0 : 1)
