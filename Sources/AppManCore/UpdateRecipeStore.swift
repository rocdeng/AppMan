import Foundation

public struct RecipeLoadFailure: Equatable, Sendable {
    public let fileURL: URL
    public let message: String

    public init(fileURL: URL, message: String) {
        self.fileURL = fileURL
        self.message = message
    }
}

public struct RecipeLoadReport: Equatable, Sendable {
    /// 生效的 Recipe：用户规则在前，内置规则在后；各自按名称排序。
    public var recipes: [UpdateRecipe]
    /// 用户目录中生效的 Recipe `id`。
    public var userRecipeIDs: Set<String>
    /// 解析失败被跳过的文件。
    public var failures: [RecipeLoadFailure]
    /// 因内置规则 `revision` 更新而被忽略的用户规则 `id`。
    public var staleOverrides: [String]
    /// `staleOverrides` 对应的用户文件，供 `archiveStaleOverrides` 使用。
    public var staleOverrideFileURLs: [URL]

    public init(
        recipes: [UpdateRecipe] = [],
        userRecipeIDs: Set<String> = [],
        failures: [RecipeLoadFailure] = [],
        staleOverrides: [String] = [],
        staleOverrideFileURLs: [URL] = []
    ) {
        self.recipes = recipes
        self.userRecipeIDs = userRecipeIDs
        self.failures = failures
        self.staleOverrides = staleOverrides
        self.staleOverrideFileURLs = staleOverrideFileURLs
    }
}

public protocol UpdateRecipeStoring: Sendable {
    func loadReport() throws -> RecipeLoadReport
    /// 写入用户目录；同 `id` 的文件被原子替换。
    func saveUserRecipe(_ recipe: UpdateRecipe) throws
    /// 把过期的用户规则文件改名为 `<文件名>.stale`（可恢复），之后不再被加载或重复提示。
    func archiveStaleOverrides(_ report: RecipeLoadReport) throws
}

public extension UpdateRecipeStoring {
    func load() throws -> [UpdateRecipe] {
        try loadReport().recipes
    }

    func archiveStaleOverrides(_ report: RecipeLoadReport) throws {}
}

public struct FileUpdateRecipeStore: UpdateRecipeStoring {
    private let builtInDirectoryURLs: [URL]
    private let userDirectoryURL: URL
    private let fileManager: FileManager

    public init(
        builtInDirectoryURLs: [URL] = FileUpdateRecipeStore.defaultBuiltInDirectoryURLs(),
        userDirectoryURL: URL = FileUpdateRecipeStore.defaultUserDirectoryURL(),
        fileManager: FileManager = .default
    ) {
        self.builtInDirectoryURLs = builtInDirectoryURLs
        self.userDirectoryURL = userDirectoryURL
        self.fileManager = fileManager
    }

    public func loadReport() throws -> RecipeLoadReport {
        var failures: [RecipeLoadFailure] = []
        var builtInByID: [String: UpdateRecipe] = [:]
        for (recipe, _) in try loadRecipeFiles(from: builtInDirectoryURLs, failures: &failures) {
            builtInByID[recipe.id] = recipe
        }

        var userByID: [String: UpdateRecipe] = [:]
        var userFilesByID: [String: URL] = [:]
        for (recipe, fileURL) in try loadRecipeFiles(from: [userDirectoryURL], failures: &failures) {
            userByID[recipe.id] = recipe
            userFilesByID[recipe.id] = fileURL
        }

        var staleOverrides: [String] = []
        var staleFileURLs: [URL] = []
        for (id, userRecipe) in userByID {
            if let builtIn = builtInByID[id],
               let baseRevision = userRecipe.baseRevision,
               baseRevision < builtIn.revision {
                staleOverrides.append(id)
                userFilesByID[id].map { staleFileURLs.append($0) }
                userByID[id] = nil
            }
        }

        for id in userByID.keys {
            builtInByID[id] = nil
        }

        return RecipeLoadReport(
            recipes: Self.sorted(Array(userByID.values)) + Self.sorted(Array(builtInByID.values)),
            userRecipeIDs: Set(userByID.keys),
            failures: failures,
            staleOverrides: staleOverrides.sorted(),
            staleOverrideFileURLs: staleFileURLs.sorted { $0.path < $1.path }
        )
    }

    public func archiveStaleOverrides(_ report: RecipeLoadReport) throws {
        for fileURL in report.staleOverrideFileURLs {
            let archivedURL = fileURL.appendingPathExtension("stale")
            if fileManager.fileExists(atPath: archivedURL.path) {
                try fileManager.removeItem(at: archivedURL)
            }
            try fileManager.moveItem(at: fileURL, to: archivedURL)
        }
    }

    public func saveUserRecipe(_ recipe: UpdateRecipe) throws {
        try fileManager.createDirectory(at: userDirectoryURL, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(recipe)
        try data.write(
            to: userDirectoryURL.appendingPathComponent(Self.fileName(forRecipeID: recipe.id)),
            options: [.atomic]
        )
    }

    public static func fileName(forRecipeID id: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let sanitized = String(id.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
        return "\(sanitized).json"
    }

    public static func defaultBuiltInDirectoryURLs() -> [URL] {
        var urls: [URL] = []
        if let resourceURL = Bundle.main.resourceURL {
            urls.append(resourceURL.appendingPathComponent("UpdateRecipes", isDirectory: true))
        }
        urls.append(
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
                .appendingPathComponent("Resources/UpdateRecipes", isDirectory: true)
        )
        return urls
    }

    public static func defaultUserDirectoryURL() -> URL {
        AppManSupportDirectory.url()
            .appendingPathComponent("update-recipes", isDirectory: true)
    }

    private static func sorted(_ recipes: [UpdateRecipe]) -> [UpdateRecipe] {
        recipes.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private func loadRecipeFiles(
        from directories: [URL],
        failures: inout [RecipeLoadFailure]
    ) throws -> [(UpdateRecipe, URL)] {
        var recipes: [(UpdateRecipe, URL)] = []
        for directoryURL in directories where fileManager.fileExists(atPath: directoryURL.path) {
            let fileURLs = try fileManager.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: nil
            )
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

            for fileURL in fileURLs {
                do {
                    let data = try Data(contentsOf: fileURL)
                    recipes.append((try JSONDecoder().decode(UpdateRecipe.self, from: data), fileURL))
                } catch {
                    failures.append(RecipeLoadFailure(fileURL: fileURL, message: Self.describe(error)))
                }
            }
        }
        return recipes
    }

    private static func describe(_ error: Error) -> String {
        if let decodingError = error as? DecodingError {
            switch decodingError {
            case let .dataCorrupted(context),
                 let .keyNotFound(_, context),
                 let .typeMismatch(_, context),
                 let .valueNotFound(_, context):
                return context.debugDescription
            @unknown default:
                break
            }
        }
        return error.localizedDescription
    }
}

extension FileUpdateRecipeStore: @unchecked Sendable {}
