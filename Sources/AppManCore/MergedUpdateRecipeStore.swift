import Foundation

/// 三层 Recipe 合并存储（User → Official(Synced + Built-in 按 revision 取高，先过滤 disabled tombstone)）。
/// 复用 `FileUpdateRecipeStore` 的磁盘目录与用户规则写入/归档逻辑，同时叠合 `RemoteUpdateRecipeStore` 的已验签远程目录。
public struct MergedUpdateRecipeStore: UpdateRecipeStoring {
    private let builtInDirectoryURLs: [URL]
    private let userDirectoryURL: URL
    private let remoteStore: RemoteUpdateRecipeStore
    private let fileStore: FileUpdateRecipeStore
    private let fileManager: FileManager

    public init(
        builtInDirectoryURLs: [URL] = FileUpdateRecipeStore.defaultBuiltInDirectoryURLs(),
        userDirectoryURL: URL = FileUpdateRecipeStore.defaultUserDirectoryURL(),
        remoteStore: RemoteUpdateRecipeStore = RemoteUpdateRecipeStore(),
        fileManager: FileManager = .default
    ) {
        self.builtInDirectoryURLs = builtInDirectoryURLs
        self.userDirectoryURL = userDirectoryURL
        self.remoteStore = remoteStore
        self.fileStore = FileUpdateRecipeStore(
            builtInDirectoryURLs: builtInDirectoryURLs,
            userDirectoryURL: userDirectoryURL,
            fileManager: fileManager
        )
        self.fileManager = fileManager
    }

    public func loadReport() throws -> RecipeLoadReport {
        var failures: [RecipeLoadFailure] = []

        // 1. 读取已验签远程目录（含 disabled tombstone）
        let syncedSnapshot = remoteStore.loadSnapshot()
        let disabledIDs = syncedSnapshot.disabledIDs
        failures.append(contentsOf: syncedSnapshot.failures)

        // 2. 读取 Built-in 规则并先剔除 disabled tombstone
        var officialByID: [String: UpdateRecipe] = [:]
        for (recipe, _) in try loadRecipeFiles(from: builtInDirectoryURLs, failures: &failures) {
            guard !disabledIDs.contains(recipe.id) else {
                continue
            }
            officialByID[recipe.id] = recipe
        }

        // 3. 合并 Synced 与 Built-in：同 ID 按 revision 取高（相等时优先 Synced），并确保不复活 disabled
        for syncedRecipe in syncedSnapshot.recipes {
            guard !disabledIDs.contains(syncedRecipe.id) else {
                continue
            }
            if let existing = officialByID[syncedRecipe.id] {
                if syncedRecipe.revision >= existing.revision {
                    officialByID[syncedRecipe.id] = syncedRecipe
                }
            } else {
                officialByID[syncedRecipe.id] = syncedRecipe
            }
        }

        // 4. 读取 User 规则（不受官方 disabled tombstone 影响；仅在 baseRevision < 官方 revision 时判定过期）
        var userByID: [String: UpdateRecipe] = [:]
        var userFilesByID: [String: URL] = [:]
        for (recipe, fileURL) in try loadRecipeFiles(from: [userDirectoryURL], failures: &failures) {
            userByID[recipe.id] = recipe
            userFilesByID[recipe.id] = fileURL
        }

        var staleOverrides: [String] = []
        var staleFileURLs: [URL] = []
        for (id, userRecipe) in userByID {
            if let official = officialByID[id],
               let baseRevision = userRecipe.baseRevision,
               baseRevision < official.revision {
                staleOverrides.append(id)
                userFilesByID[id].map { staleFileURLs.append($0) }
                userByID[id] = nil
            }
        }

        for id in userByID.keys {
            officialByID[id] = nil
        }

        return RecipeLoadReport(
            recipes: Self.sorted(Array(userByID.values)) + Self.sorted(Array(officialByID.values)),
            userRecipeIDs: Set(userByID.keys),
            failures: failures,
            staleOverrides: staleOverrides.sorted(),
            staleOverrideFileURLs: staleFileURLs.sorted { $0.path < $1.path }
        )
    }

    public func saveUserRecipe(_ recipe: UpdateRecipe) throws {
        try fileStore.saveUserRecipe(recipe)
    }

    public func archiveStaleOverrides(_ report: RecipeLoadReport) throws {
        try fileStore.archiveStaleOverrides(report)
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
                    failures.append(RecipeLoadFailure(fileURL: fileURL, message: error.localizedDescription))
                }
            }
        }
        return recipes
    }
}

extension MergedUpdateRecipeStore: @unchecked Sendable {}
