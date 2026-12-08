import CryptoKit
import Foundation
import XCTest
@testable import AppManCore

final class RecipeCatalogSyncTests: XCTestCase {
    func testValidSignedCatalogAppliesAtomicallyAndLoadsSnapshot() throws {
        let env = try makeTestEnvironment()
        let appA = makeRecipe(id: "com.example.a", name: "App A", revision: 2)
        let appB = makeRecipe(id: "com.example.b", name: "App B", revision: 1)
        let payload = try signCatalog(catalogRevision: 1, recipes: [appA, appB], signingKey: env.signingKey)

        let result = try env.remoteStore.applyVerifiedCatalog(
            manifestData: payload.manifestData,
            signatureBase64: payload.signatureBase64,
            bundleData: payload.bundleData,
            publicKeyBase64: env.publicKeyBase64,
            etag: "\"rev-1\""
        )

        XCTAssertEqual(result.change, .updated)
        XCTAssertEqual(result.catalogRevision, 1)
        XCTAssertEqual(result.activeRecipeCount, 2)
        XCTAssertEqual(result.disabledRecipeCount, 0)
        XCTAssertEqual(result.skippedDiagnostics, [])

        let snapshot = env.remoteStore.loadSnapshot()
        XCTAssertEqual(snapshot.manifest?.catalogRevision, 1)
        XCTAssertEqual(Set(snapshot.recipes.map(\.id)), ["com.example.a", "com.example.b"])
        XCTAssertEqual(env.remoteStore.loadState().highestCatalogRevision, 1)
        XCTAssertEqual(env.remoteStore.loadState().etag, "\"rev-1\"")
    }

    func testModifiedManifestFailsVerificationAndPreservesPreviousCache() throws {
        let env = try makeTestEnvironment()
        let v1 = try signCatalog(
            catalogRevision: 1,
            recipes: [makeRecipe(id: "com.example.a", name: "App A", revision: 1)],
            signingKey: env.signingKey
        )
        _ = try env.remoteStore.applyVerifiedCatalog(
            manifestData: v1.manifestData,
            signatureBase64: v1.signatureBase64,
            bundleData: v1.bundleData,
            publicKeyBase64: env.publicKeyBase64
        )

        let v2 = try signCatalog(
            catalogRevision: 2,
            recipes: [makeRecipe(id: "com.example.a", name: "App A", revision: 2)],
            signingKey: env.signingKey
        )
        var alteredManifest = v2.manifestData
        alteredManifest.append(Data(" ".utf8))

        XCTAssertThrowsError(
            try env.remoteStore.applyVerifiedCatalog(
                manifestData: alteredManifest,
                signatureBase64: v2.signatureBase64,
                bundleData: v2.bundleData,
                publicKeyBase64: env.publicKeyBase64
            )
        ) { error in
            XCTAssertEqual(error as? RecipeCatalogError, .signatureVerificationFailed)
        }

        let snapshot = env.remoteStore.loadSnapshot()
        XCTAssertEqual(snapshot.manifest?.catalogRevision, 1)
        XCTAssertEqual(snapshot.recipes.first?.revision, 1)
    }

    func testRollbackProtectionRejectsOlderRevisionEvenAfterCacheDeletion() throws {
        let env = try makeTestEnvironment()
        let v2 = try signCatalog(
            catalogRevision: 2,
            recipes: [makeRecipe(id: "com.example.a", name: "App A", revision: 2)],
            signingKey: env.signingKey
        )
        _ = try env.remoteStore.applyVerifiedCatalog(
            manifestData: v2.manifestData,
            signatureBase64: v2.signatureBase64,
            bundleData: v2.bundleData,
            publicKeyBase64: env.publicKeyBase64
        )

        try FileManager.default.removeItem(at: env.remoteStore.syncedDirectoryURL)

        let v1 = try signCatalog(
            catalogRevision: 1,
            recipes: [makeRecipe(id: "com.example.a", name: "App A", revision: 1)],
            signingKey: env.signingKey
        )

        XCTAssertThrowsError(
            try env.remoteStore.applyVerifiedCatalog(
                manifestData: v1.manifestData,
                signatureBase64: v1.signatureBase64,
                bundleData: v1.bundleData,
                publicKeyBase64: env.publicKeyBase64
            )
        ) { error in
            XCTAssertEqual(error as? RecipeCatalogError, .rollbackDetected(remoteRevision: 1, localRevision: 2))
        }
    }

    func testSameCatalogRevisionChecksDigestEquality() throws {
        let env = try makeTestEnvironment()
        let v5 = try signCatalog(
            catalogRevision: 5,
            recipes: [makeRecipe(id: "com.example.a", name: "App A", revision: 1)],
            signingKey: env.signingKey
        )
        _ = try env.remoteStore.applyVerifiedCatalog(
            manifestData: v5.manifestData,
            signatureBase64: v5.signatureBase64,
            bundleData: v5.bundleData,
            publicKeyBase64: env.publicKeyBase64
        )

        let sameResult = try env.remoteStore.applyVerifiedCatalog(
            manifestData: v5.manifestData,
            signatureBase64: v5.signatureBase64,
            bundleData: v5.bundleData,
            publicKeyBase64: env.publicKeyBase64
        )
        XCTAssertEqual(sameResult.change, .unchanged)

        let conflictingV5 = try signCatalog(
            catalogRevision: 5,
            recipes: [makeRecipe(id: "com.example.a", name: "App A Modified", revision: 2)],
            signingKey: env.signingKey
        )
        XCTAssertThrowsError(
            try env.remoteStore.applyVerifiedCatalog(
                manifestData: conflictingV5.manifestData,
                signatureBase64: conflictingV5.signatureBase64,
                bundleData: conflictingV5.bundleData,
                publicKeyBase64: env.publicKeyBase64
            )
        ) { error in
            XCTAssertEqual(error as? RecipeCatalogError, .catalogRevisionConflict(revision: 5))
        }
    }

    func testBundleSHA256MismatchRejectsAndPreservesPreviousCache() throws {
        let env = try makeTestEnvironment()
        let v1 = try signCatalog(
            catalogRevision: 1,
            recipes: [makeRecipe(id: "com.example.a", name: "App A", revision: 1)],
            signingKey: env.signingKey
        )
        _ = try env.remoteStore.applyVerifiedCatalog(
            manifestData: v1.manifestData,
            signatureBase64: v1.signatureBase64,
            bundleData: v1.bundleData,
            publicKeyBase64: env.publicKeyBase64
        )

        let v2 = try signCatalog(
            catalogRevision: 2,
            recipes: [makeRecipe(id: "com.example.a", name: "App A", revision: 2)],
            signingKey: env.signingKey
        )
        var alteredBundle = v2.bundleData
        alteredBundle[0] ^= 0xFF

        XCTAssertThrowsError(
            try env.remoteStore.applyVerifiedCatalog(
                manifestData: v2.manifestData,
                signatureBase64: v2.signatureBase64,
                bundleData: alteredBundle,
                publicKeyBase64: env.publicKeyBase64
            )
        ) { error in
            if case .bundleChecksumMismatch = error as? RecipeCatalogError {
                // expected
            } else {
                XCTFail("期望 bundleChecksumMismatch，实际为 \(error)")
            }
        }
        XCTAssertEqual(env.remoteStore.loadSnapshot().manifest?.catalogRevision, 1)
    }

    func testThreeLayerMergeAndDisabledTombstoneSuppressesBuiltIn() throws {
        let env = try makeTestEnvironment()
        try write(makeRecipe(id: "com.example.a", name: "App A BuiltIn", revision: 1), to: env.builtInDir)
        try write(makeRecipe(id: "com.example.b", name: "App B BuiltIn", revision: 3), to: env.builtInDir)
        try write(makeRecipe(id: "com.example.disabled", name: "Disabled BuiltIn", revision: 2), to: env.builtInDir)
        try write(makeRecipe(id: "com.example.user", name: "User BuiltIn", revision: 1), to: env.builtInDir)
        try write(makeRecipe(id: "com.example.user", name: "User Custom", revision: 1, baseRevision: nil), to: env.userDir)

        let synced = try signCatalog(
            catalogRevision: 10,
            recipes: [
                makeRecipe(id: "com.example.a", name: "App A Synced", revision: 2),
                makeRecipe(id: "com.example.b", name: "App B Synced", revision: 2),
                makeRecipe(id: "com.example.new", name: "App New Synced", revision: 1),
            ],
            disabledIDs: ["com.example.disabled"],
            signingKey: env.signingKey
        )
        _ = try env.remoteStore.applyVerifiedCatalog(
            manifestData: synced.manifestData,
            signatureBase64: synced.signatureBase64,
            bundleData: synced.bundleData,
            publicKeyBase64: env.publicKeyBase64
        )

        let mergedStore = MergedUpdateRecipeStore(
            builtInDirectoryURLs: [env.builtInDir],
            userDirectoryURL: env.userDir,
            remoteStore: env.remoteStore
        )
        let report = try mergedStore.loadReport()
        let byID = Dictionary(uniqueKeysWithValues: report.recipes.map { ($0.id, $0) })

        XCTAssertEqual(byID["com.example.a"]?.name, "App A Synced")
        XCTAssertEqual(byID["com.example.b"]?.name, "App B BuiltIn")
        XCTAssertEqual(byID["com.example.new"]?.name, "App New Synced")
        XCTAssertEqual(byID["com.example.user"]?.name, "User Custom")
        XCTAssertNil(byID["com.example.disabled"])
        XCTAssertEqual(report.userRecipeIDs, ["com.example.user"])
    }

    func testUserRecipeSurvivesOfficialDisabledTombstone() throws {
        let env = try makeTestEnvironment()
        try write(makeRecipe(id: "com.example.pinned", name: "BuiltIn", revision: 1), to: env.builtInDir)
        try write(makeRecipe(id: "com.example.pinned", name: "User Pinned", revision: 1, baseRevision: nil), to: env.userDir)

        let synced = try signCatalog(
            catalogRevision: 1,
            recipes: [],
            disabledIDs: ["com.example.pinned"],
            signingKey: env.signingKey
        )
        _ = try env.remoteStore.applyVerifiedCatalog(
            manifestData: synced.manifestData,
            signatureBase64: synced.signatureBase64,
            bundleData: synced.bundleData,
            publicKeyBase64: env.publicKeyBase64
        )

        let mergedStore = MergedUpdateRecipeStore(
            builtInDirectoryURLs: [env.builtInDir],
            userDirectoryURL: env.userDir,
            remoteStore: env.remoteStore
        )
        XCTAssertEqual(try mergedStore.loadReport().recipes.map(\.name), ["User Pinned"])
    }

    func testBadRecipesInBundleAreIsolatedWithoutAffectingValidOnes() throws {
        let env = try makeTestEnvironment()
        let valid = makeRecipe(id: "com.example.good", name: "Good", revision: 1)
        let heuristic = makeRecipe(
            id: "com.example.heuristic",
            name: "Heuristic",
            revision: 1,
            source: .heuristic(url: URL(string: "https://example.com")!, detector: nil)
        )
        let dup1 = makeRecipe(id: "com.example.dup", name: "Dup1", revision: 1)
        let dup2 = makeRecipe(id: "com.example.dup", name: "Dup2", revision: 1)

        let encoder = JSONEncoder()
        let rawElements: [String] = [
            String(data: try encoder.encode(valid), encoding: .utf8)!,
            String(data: try encoder.encode(heuristic), encoding: .utf8)!,
            String(data: try encoder.encode(dup1), encoding: .utf8)!,
            String(data: try encoder.encode(dup2), encoding: .utf8)!,
            #"{"schemaVersion": 2, "id": "com.example.incomplete"}"#,
        ]
        let bundleData = Data(#"{"schemaVersion": 1, "recipes": [\#(rawElements.joined(separator: ","))]}"#.utf8)
        let entries = [
            makeEntry(id: "com.example.good", revision: 1),
            makeEntry(id: "com.example.heuristic", revision: 1),
            makeEntry(id: "com.example.dup", revision: 1),
            makeEntry(id: "com.example.incomplete", revision: 1),
        ]
        let manifest = RecipeCatalogManifest(
            catalogRevision: 1,
            generatedAt: "2026-11-20T00:00:00Z",
            bundle: .init(
                path: "recipes-bundle.json",
                sha256: RecipeCatalogCrypto.sha256Hex(of: bundleData),
                size: bundleData.count
            ),
            recipes: entries
        )
        let manifestData = try encoder.encode(manifest)
        let sig = try env.signingKey.signature(for: manifestData).base64EncodedString()

        let result = try env.remoteStore.applyVerifiedCatalog(
            manifestData: manifestData,
            signatureBase64: sig,
            bundleData: bundleData,
            publicKeyBase64: env.publicKeyBase64
        )

        XCTAssertEqual(result.activeRecipeCount, 1)
        XCTAssertGreaterThanOrEqual(result.skippedDiagnostics.count, 3)
        XCTAssertEqual(env.remoteStore.loadSnapshot().recipes.map(\.id), ["com.example.good"])
    }

    func testSyncServiceUpdatesCacheInvalidatesStoreAndHonorsETagAndCooldown() async throws {
        let env = try makeTestEnvironment()
        try write(makeRecipe(id: "com.example.a", name: "App A BuiltIn", revision: 1), to: env.builtInDir)

        let mergedStore = MergedUpdateRecipeStore(
            builtInDirectoryURLs: [env.builtInDir],
            userDirectoryURL: env.userDir,
            remoteStore: env.remoteStore
        )
        let cachedStore = CachedUpdateRecipeStore(base: mergedStore)
        XCTAssertEqual(try cachedStore.load().first?.name, "App A BuiltIn")

        let payload = try signCatalog(
            catalogRevision: 3,
            recipes: [makeRecipe(id: "com.example.a", name: "App A Remote", revision: 2)],
            signingKey: env.signingKey
        )
        let baseURL = URL(string: "https://example.com/catalog/")!
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

        let service = RecipeCatalogSyncService(
            registryBaseURL: baseURL,
            publicKeyBase64: env.publicKeyBase64,
            remoteStore: env.remoteStore,
            cachedStore: cachedStore,
            cooldownInterval: 24 * 60 * 60,
            fetch: { request in
                let path = request.url?.lastPathComponent ?? ""
                if path == "manifest.json" {
                    if request.value(forHTTPHeaderField: "If-None-Match") == "\"etag-3\"" {
                        return RecipeCatalogHTTPResponse(statusCode: 304, data: Data(), etag: "\"etag-3\"", finalURL: request.url)
                    }
                    return RecipeCatalogHTTPResponse(statusCode: 200, data: payload.manifestData, etag: "\"etag-3\"", finalURL: request.url)
                }
                if path == "manifest.sig" {
                    return RecipeCatalogHTTPResponse(statusCode: 200, data: Data(payload.signatureBase64.utf8), finalURL: request.url)
                }
                if path == "recipes-bundle.json" {
                    return RecipeCatalogHTTPResponse(statusCode: 200, data: payload.bundleData, finalURL: request.url)
                }
                return RecipeCatalogHTTPResponse(statusCode: 404, data: Data(), finalURL: request.url)
            },
            now: { fixedNow }
        )

        let first = await service.syncIfNeeded()
        if case let .updated(applyResult) = first {
            XCTAssertEqual(applyResult.catalogRevision, 3)
        } else {
            XCTFail("期望 .updated，实际为 \(first)")
        }
        XCTAssertEqual(try cachedStore.load().first?.name, "App A Remote")
        let cooldownOutcome = await service.syncIfNeeded()
        XCTAssertEqual(cooldownOutcome, .skippedCooldown)
        let forcedOutcome = await service.syncIfNeeded(force: true)
        XCTAssertEqual(forcedOutcome, .notModified(catalogRevision: 3))

        let status = await service.currentStatus()
        XCTAssertEqual(status.catalogRevision, 3)
        XCTAssertNil(status.lastError)
        XCTAssertFalse(status.isSyncing)
    }

    // MARK: - Helpers

    private struct TestEnvironment {
        let rootDir: URL
        let builtInDir: URL
        let userDir: URL
        let remoteStore: RemoteUpdateRecipeStore
        let signingKey: Curve25519.Signing.PrivateKey
        let publicKeyBase64: String
    }

    private func makeTestEnvironment() throws -> TestEnvironment {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppManCatalogTests-\(UUID().uuidString)", isDirectory: true)
        let builtInDir = rootDir.appendingPathComponent("built-in", isDirectory: true)
        let userDir = rootDir.appendingPathComponent("user", isDirectory: true)
        let syncedDir = rootDir.appendingPathComponent("synced-recipes", isDirectory: true)
        let stateFile = rootDir.appendingPathComponent("recipe-catalog-state.json")
        try FileManager.default.createDirectory(at: builtInDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: rootDir) }

        let signingKey = Curve25519.Signing.PrivateKey()
        let pubBase64 = signingKey.publicKey.rawRepresentation.base64EncodedString()
        let remoteStore = RemoteUpdateRecipeStore(syncedDirectoryURL: syncedDir, stateFileURL: stateFile)

        return TestEnvironment(
            rootDir: rootDir,
            builtInDir: builtInDir,
            userDir: userDir,
            remoteStore: remoteStore,
            signingKey: signingKey,
            publicKeyBase64: pubBase64
        )
    }

    private struct SignedPayload {
        let manifestData: Data
        let signatureBase64: String
        let bundleData: Data
    }

    private func signCatalog(
        catalogRevision: Int,
        recipes: [UpdateRecipe],
        disabledIDs: [String] = [],
        signingKey: Curve25519.Signing.PrivateKey
    ) throws -> SignedPayload {
        struct BundleObject: Encodable {
            let schemaVersion: Int
            let recipes: [UpdateRecipe]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bundleData = try encoder.encode(BundleObject(schemaVersion: 1, recipes: recipes))

        var entries: [RecipeCatalogManifest.Entry] = try recipes.map { recipe in
            let data = try encoder.encode(recipe)
            return RecipeCatalogManifest.Entry(
                id: recipe.id,
                schemaVersion: UpdateRecipe.currentSchemaVersion,
                revision: recipe.revision,
                path: "recipes/\(FileUpdateRecipeStore.fileName(forRecipeID: recipe.id))",
                sha256: RecipeCatalogCrypto.sha256Hex(of: data),
                size: data.count,
                minClientSchema: UpdateRecipe.currentSchemaVersion,
                status: .active
            )
        }
        for disabledID in disabledIDs {
            entries.append(
                RecipeCatalogManifest.Entry(
                    id: disabledID,
                    schemaVersion: UpdateRecipe.currentSchemaVersion,
                    revision: 1,
                    path: nil,
                    sha256: nil,
                    size: 0,
                    minClientSchema: UpdateRecipe.currentSchemaVersion,
                    status: .disabled
                )
            )
        }

        let manifest = RecipeCatalogManifest(
            catalogRevision: catalogRevision,
            generatedAt: "2026-11-20T00:00:00Z",
            bundle: .init(
                path: "recipes-bundle.json",
                sha256: RecipeCatalogCrypto.sha256Hex(of: bundleData),
                size: bundleData.count
            ),
            recipes: entries
        )
        let manifestData = try encoder.encode(manifest)
        let signature = try signingKey.signature(for: manifestData).base64EncodedString()
        return SignedPayload(manifestData: manifestData, signatureBase64: signature, bundleData: bundleData)
    }

    private func makeEntry(id: String, revision: Int) -> RecipeCatalogManifest.Entry {
        RecipeCatalogManifest.Entry(
            id: id,
            schemaVersion: UpdateRecipe.currentSchemaVersion,
            revision: revision,
            path: "recipes/\(FileUpdateRecipeStore.fileName(forRecipeID: id))",
            sha256: String(repeating: "a", count: 64),
            size: 100,
            minClientSchema: UpdateRecipe.currentSchemaVersion,
            status: .active
        )
    }

    private func makeRecipe(
        id: String,
        name: String,
        revision: Int = 1,
        baseRevision: Int? = nil,
        source: UpdateRecipe.Source = .githubRelease(repo: "example/app", tagPattern: nil, asset: nil)
    ) -> UpdateRecipe {
        UpdateRecipe(
            id: id,
            name: name,
            revision: revision,
            baseRevision: baseRevision,
            match: UpdateRecipe.Match(bundleIdentifier: id),
            source: source,
            updatePageURL: URL(string: "https://example.com/\(id)")
        )
    }

    private func write(_ recipe: UpdateRecipe, to directory: URL) throws {
        let data = try JSONEncoder().encode(recipe)
        try data.write(to: directory.appendingPathComponent(FileUpdateRecipeStore.fileName(forRecipeID: recipe.id)))
    }
}
