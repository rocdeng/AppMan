import Foundation

public struct RecipeCatalogState: Codable, Equatable, Sendable {
    public var highestCatalogRevision: Int
    public var lastManifestSHA256: String?
    public var etag: String?
    public var lastSyncedAt: Date?
    public var lastAttemptedAt: Date?
    public var lastError: String?

    public init(
        highestCatalogRevision: Int = 0,
        lastManifestSHA256: String? = nil,
        etag: String? = nil,
        lastSyncedAt: Date? = nil,
        lastAttemptedAt: Date? = nil,
        lastError: String? = nil
    ) {
        self.highestCatalogRevision = highestCatalogRevision
        self.lastManifestSHA256 = lastManifestSHA256
        self.etag = etag
        self.lastSyncedAt = lastSyncedAt
        self.lastAttemptedAt = lastAttemptedAt
        self.lastError = lastError
    }
}

public struct SyncedRecipeSnapshot: Equatable, Sendable {
    public let manifest: RecipeCatalogManifest?
    public let recipes: [UpdateRecipe]
    public let disabledIDs: Set<String>
    public let failures: [RecipeLoadFailure]

    public init(
        manifest: RecipeCatalogManifest? = nil,
        recipes: [UpdateRecipe] = [],
        disabledIDs: Set<String> = [],
        failures: [RecipeLoadFailure] = []
    ) {
        self.manifest = manifest
        self.recipes = recipes
        self.disabledIDs = disabledIDs
        self.failures = failures
    }
}

public struct CatalogApplyResult: Equatable, Sendable {
    public enum Change: Equatable, Sendable {
        case updated
        case unchanged
    }

    public let change: Change
    public let catalogRevision: Int
    public let activeRecipeCount: Int
    public let disabledRecipeCount: Int
    public let skippedDiagnostics: [String]

    public init(
        change: Change,
        catalogRevision: Int,
        activeRecipeCount: Int,
        disabledRecipeCount: Int,
        skippedDiagnostics: [String]
    ) {
        self.change = change
        self.catalogRevision = catalogRevision
        self.activeRecipeCount = activeRecipeCount
        self.disabledRecipeCount = disabledRecipeCount
        self.skippedDiagnostics = skippedDiagnostics
    }
}

/// 负责远端 Recipe Catalog 的验签校验、防回滚、SHA-256 校验、staging 原子替换及本地 `synced-recipes/` 读写。
public struct RemoteUpdateRecipeStore {
    public static let defaultMaxBundleBytes = 5 * 1024 * 1024
    public static let defaultMaxRecipeBytes = 64 * 1024

    public let syncedDirectoryURL: URL
    public let stateFileURL: URL
    public let maxBundleBytes: Int
    public let maxRecipeBytes: Int
    private let fileManager: FileManager

    public init(
        syncedDirectoryURL: URL = RemoteUpdateRecipeStore.defaultSyncedDirectoryURL(),
        stateFileURL: URL = RemoteUpdateRecipeStore.defaultStateFileURL(),
        maxBundleBytes: Int = RemoteUpdateRecipeStore.defaultMaxBundleBytes,
        maxRecipeBytes: Int = RemoteUpdateRecipeStore.defaultMaxRecipeBytes,
        fileManager: FileManager = .default
    ) {
        self.syncedDirectoryURL = syncedDirectoryURL
        self.stateFileURL = stateFileURL
        self.maxBundleBytes = maxBundleBytes
        self.maxRecipeBytes = maxRecipeBytes
        self.fileManager = fileManager
    }

    public static func defaultSyncedDirectoryURL() -> URL {
        AppManSupportDirectory.url()
            .appendingPathComponent("synced-recipes", isDirectory: true)
    }

    public static func defaultStateFileURL() -> URL {
        AppManSupportDirectory.url()
            .appendingPathComponent("recipe-catalog-state.json")
    }

    // MARK: - State

    public func loadState() -> RecipeCatalogState {
        guard fileManager.fileExists(atPath: stateFileURL.path),
              let data = try? Data(contentsOf: stateFileURL) else {
            return RecipeCatalogState()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(RecipeCatalogState.self, from: data)) ?? RecipeCatalogState()
    }

    public func saveState(_ state: RecipeCatalogState) throws {
        try fileManager.createDirectory(
            at: stateFileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(state)
        try data.write(to: stateFileURL, options: [.atomic])
    }

    public func recordNotModified(etag: String?, at now: Date = Date()) throws {
        var state = loadState()
        if let etag, !etag.isEmpty {
            state.etag = etag
        }
        state.lastSyncedAt = now
        state.lastAttemptedAt = now
        state.lastError = nil
        try saveState(state)
    }

    public func recordSyncFailure(_ message: String, at now: Date = Date()) {
        var state = loadState()
        state.lastAttemptedAt = now
        state.lastError = message
        try? saveState(state)
    }

    /// 显式重置规则缓存与防回滚状态（仅用于用户主动触发“重置规则缓存”）。
    public func resetCache() throws {
        if fileManager.fileExists(atPath: syncedDirectoryURL.path) {
            try fileManager.removeItem(at: syncedDirectoryURL)
        }
        if fileManager.fileExists(atPath: stateFileURL.path) {
            try fileManager.removeItem(at: stateFileURL)
        }
    }

    // MARK: - Manifest Verification & Rollback Check

    /// 验签 + schema + 防回滚 + 同 revision 摘要校验；在下载 bundle 之前即可提前拦截非法或未变更目录。
    public func verifyManifest(
        manifestData: Data,
        signatureBase64: String,
        publicKeyBase64: String
    ) throws -> (manifest: RecipeCatalogManifest, sha256: String, isUnchanged: Bool) {
        try RecipeCatalogCrypto.verifyEd25519Signature(
            manifestData: manifestData,
            signatureBase64: signatureBase64,
            publicKeyBase64: publicKeyBase64
        )

        let manifest = try JSONDecoder().decode(RecipeCatalogManifest.self, from: manifestData)
        guard manifest.catalogSchemaVersion == RecipeCatalogManifest.supportedCatalogSchemaVersion else {
            throw RecipeCatalogError.unsupportedCatalogSchemaVersion(manifest.catalogSchemaVersion)
        }
        guard manifest.catalogRevision >= 1 else {
            throw RecipeCatalogError.invalidCatalogRevision(manifest.catalogRevision)
        }

        _ = try RecipeCatalogPathValidator.validateRelativePath(manifest.bundle.path)

        var seenIDs: Set<String> = []
        for entry in manifest.recipes {
            guard seenIDs.insert(entry.id).inserted else {
                throw RecipeCatalogError.duplicateManifestEntryID(entry.id)
            }
            if let path = entry.path {
                _ = try RecipeCatalogPathValidator.validateRelativePath(path)
            }
        }

        let manifestSHA256 = RecipeCatalogCrypto.sha256Hex(of: manifestData)
        let state = loadState()
        let localManifest = loadSyncedManifest()
        let effectiveLocalRevision = max(state.highestCatalogRevision, localManifest?.catalogRevision ?? 0)

        if manifest.catalogRevision < effectiveLocalRevision {
            throw RecipeCatalogError.rollbackDetected(
                remoteRevision: manifest.catalogRevision,
                localRevision: effectiveLocalRevision
            )
        }

        if manifest.catalogRevision == effectiveLocalRevision && effectiveLocalRevision > 0 {
            let localDigest = state.lastManifestSHA256 ?? loadSyncedManifestDigest()
            if localDigest == manifestSHA256 {
                return (manifest, manifestSHA256, true)
            }
            throw RecipeCatalogError.catalogRevisionConflict(revision: manifest.catalogRevision)
        }

        return (manifest, manifestSHA256, false)
    }

    // MARK: - Staging & Atomic Apply

    public func applyVerifiedCatalog(
        manifestData: Data,
        signatureBase64: String,
        bundleData: Data,
        publicKeyBase64: String,
        etag: String? = nil,
        now: Date = Date()
    ) throws -> CatalogApplyResult {
        let verified = try verifyManifest(
            manifestData: manifestData,
            signatureBase64: signatureBase64,
            publicKeyBase64: publicKeyBase64
        )

        if verified.isUnchanged {
            try recordNotModified(etag: etag, at: now)
            return CatalogApplyResult(
                change: .unchanged,
                catalogRevision: verified.manifest.catalogRevision,
                activeRecipeCount: verified.manifest.recipes.filter { $0.status == .active }.count,
                disabledRecipeCount: verified.manifest.disabledIDs.count,
                skippedDiagnostics: []
            )
        }

        let manifest = verified.manifest

        guard bundleData.count <= maxBundleBytes else {
            throw RecipeCatalogError.bundleSizeLimitExceeded(actual: bundleData.count, limit: maxBundleBytes)
        }
        guard bundleData.count == manifest.bundle.size else {
            throw RecipeCatalogError.bundleSizeMismatch(expected: manifest.bundle.size, actual: bundleData.count)
        }
        let actualBundleSHA = RecipeCatalogCrypto.sha256Hex(of: bundleData)
        guard actualBundleSHA == manifest.bundle.sha256.lowercased() else {
            throw RecipeCatalogError.bundleChecksumMismatch(
                expected: manifest.bundle.sha256.lowercased(),
                actual: actualBundleSHA
            )
        }

        let decodedBundle = try RecipeCatalogBundleDecoder.decode(data: bundleData)
        let entriesByID = manifest.entriesByID
        var skippedDiagnostics: [String] = []

        // 检测 bundle 内部重复 ID：冲突条目全部作废，不由“最后出现者覆盖”。
        var idCounts: [String: Int] = [:]
        for item in decodedBundle.items {
            if case let .decoded(recipe) = item.outcome {
                idCounts[recipe.id, default: 0] += 1
            }
        }
        let duplicateBundleIDs = Set(idCounts.filter { $0.value > 1 }.keys)
        for duplicateID in duplicateBundleIDs.sorted() {
            skippedDiagnostics.append("bundle 包含重复 ID \(duplicateID)，已全部跳过")
        }

        var acceptedRecipes: [UpdateRecipe] = []
        for item in decodedBundle.items {
            switch item.outcome {
            case let .failed(message):
                skippedDiagnostics.append(message)
            case let .decoded(recipe):
                if duplicateBundleIDs.contains(recipe.id) {
                    continue
                }
                guard let entry = entriesByID[recipe.id] else {
                    skippedDiagnostics.append("bundle 条目 \(recipe.id) 未在 manifest 中声明，已跳过")
                    continue
                }
                if entry.status == .disabled {
                    skippedDiagnostics.append("bundle 条目 \(recipe.id) 在 manifest 中已标记 disabled，已忽略")
                    continue
                }
                if entry.minClientSchema > UpdateRecipe.currentSchemaVersion {
                    skippedDiagnostics.append("规则 \(recipe.id) 需要更高客户端 schema (\(entry.minClientSchema))，已跳过")
                    continue
                }
                if entry.schemaVersion != UpdateRecipe.currentSchemaVersion {
                    skippedDiagnostics.append("规则 \(recipe.id) manifest schemaVersion (\(entry.schemaVersion)) 不受支持，已跳过")
                    continue
                }
                if recipe.revision != entry.revision {
                    skippedDiagnostics.append("规则 \(recipe.id) revision (\(recipe.revision)) 与 manifest (\(entry.revision)) 不一致，已跳过")
                    continue
                }
                if let securityError = RemoteRecipeSecurityValidator.validate(recipe) {
                    skippedDiagnostics.append("规则 \(recipe.id) 未通过安全校验：\(securityError)")
                    continue
                }
                acceptedRecipes.append(recipe)
            }
        }

        try writeAtomicallyToSyncedDirectory(
            manifestData: manifestData,
            recipes: acceptedRecipes,
            skippedDiagnostics: &skippedDiagnostics
        )

        var nextState = loadState()
        nextState.highestCatalogRevision = max(nextState.highestCatalogRevision, manifest.catalogRevision)
        nextState.lastManifestSHA256 = verified.sha256
        if let etag, !etag.isEmpty {
            nextState.etag = etag
        }
        nextState.lastSyncedAt = now
        nextState.lastAttemptedAt = now
        nextState.lastError = nil
        try saveState(nextState)

        return CatalogApplyResult(
            change: .updated,
            catalogRevision: manifest.catalogRevision,
            activeRecipeCount: acceptedRecipes.count,
            disabledRecipeCount: manifest.disabledIDs.count,
            skippedDiagnostics: skippedDiagnostics
        )
    }

    // MARK: - Reading Local Synced Cache

    public func loadSnapshot() -> SyncedRecipeSnapshot {
        let manifestURL = syncedDirectoryURL.appendingPathComponent("manifest.json")
        guard fileManager.fileExists(atPath: manifestURL.path) else {
            return SyncedRecipeSnapshot()
        }

        let manifest: RecipeCatalogManifest
        do {
            let manifestData = try Data(contentsOf: manifestURL)
            manifest = try JSONDecoder().decode(RecipeCatalogManifest.self, from: manifestData)
        } catch {
            return SyncedRecipeSnapshot(
                failures: [RecipeLoadFailure(fileURL: manifestURL, message: error.localizedDescription)]
            )
        }

        let disabledIDs = manifest.disabledIDs
        let recipesDirectory = syncedDirectoryURL.appendingPathComponent("recipes", isDirectory: true)
        guard fileManager.fileExists(atPath: recipesDirectory.path) else {
            return SyncedRecipeSnapshot(manifest: manifest, recipes: [], disabledIDs: disabledIDs, failures: [])
        }

        var recipes: [UpdateRecipe] = []
        var failures: [RecipeLoadFailure] = []

        let fileURLs: [URL]
        do {
            fileURLs = try fileManager.contentsOfDirectory(
                at: recipesDirectory,
                includingPropertiesForKeys: nil
            )
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        } catch {
            return SyncedRecipeSnapshot(
                manifest: manifest,
                recipes: [],
                disabledIDs: disabledIDs,
                failures: [RecipeLoadFailure(fileURL: recipesDirectory, message: error.localizedDescription)]
            )
        }

        let decoder = JSONDecoder()
        for fileURL in fileURLs {
            do {
                let data = try Data(contentsOf: fileURL)
                let recipe = try decoder.decode(UpdateRecipe.self, from: data)
                if disabledIDs.contains(recipe.id) {
                    continue
                }
                if let securityError = RemoteRecipeSecurityValidator.validate(recipe) {
                    failures.append(RecipeLoadFailure(fileURL: fileURL, message: securityError))
                    continue
                }
                recipes.append(recipe)
            } catch {
                failures.append(RecipeLoadFailure(fileURL: fileURL, message: error.localizedDescription))
            }
        }

        return SyncedRecipeSnapshot(
            manifest: manifest,
            recipes: recipes,
            disabledIDs: disabledIDs,
            failures: failures
        )
    }

    // MARK: - Private Helpers

    private func loadSyncedManifest() -> RecipeCatalogManifest? {
        let manifestURL = syncedDirectoryURL.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL) else {
            return nil
        }
        return try? JSONDecoder().decode(RecipeCatalogManifest.self, from: data)
    }

    private func loadSyncedManifestDigest() -> String? {
        let manifestURL = syncedDirectoryURL.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL) else {
            return nil
        }
        return RecipeCatalogCrypto.sha256Hex(of: data)
    }

    private func writeAtomicallyToSyncedDirectory(
        manifestData: Data,
        recipes: [UpdateRecipe],
        skippedDiagnostics: inout [String]
    ) throws {
        let parentDir = syncedDirectoryURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let stagingURL = parentDir.appendingPathComponent(
            ".synced-recipes-staging-\(UUID().uuidString)",
            isDirectory: true
        )
        let stagingRecipesURL = stagingURL.appendingPathComponent("recipes", isDirectory: true)
        try fileManager.createDirectory(at: stagingRecipesURL, withIntermediateDirectories: true)

        do {
            try manifestData.write(to: stagingURL.appendingPathComponent("manifest.json"), options: [.atomic])

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            for recipe in recipes {
                let recipeData = try encoder.encode(recipe)
                if recipeData.count > maxRecipeBytes {
                    skippedDiagnostics.append("规则 \(recipe.id) 体积 \(recipeData.count) 字节超过上限 \(maxRecipeBytes)，已跳过")
                    continue
                }
                let fileName = FileUpdateRecipeStore.fileName(forRecipeID: recipe.id)
                try recipeData.write(
                    to: stagingRecipesURL.appendingPathComponent(fileName),
                    options: [.atomic]
                )
            }

            if fileManager.fileExists(atPath: syncedDirectoryURL.path) {
                _ = try fileManager.replaceItemAt(
                    syncedDirectoryURL,
                    withItemAt: stagingURL,
                    backupItemName: nil,
                    options: []
                )
            } else {
                try fileManager.moveItem(at: stagingURL, to: syncedDirectoryURL)
            }
        } catch {
            try? fileManager.removeItem(at: stagingURL)
            throw error
        }
    }
}

extension RemoteUpdateRecipeStore: @unchecked Sendable {}
