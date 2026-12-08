import Foundation

public struct RecipeCatalogSyncStatus: Equatable, Sendable {
    public let catalogRevision: Int?
    public let lastSyncedAt: Date?
    public let lastError: String?
    public let isSyncing: Bool

    public init(
        catalogRevision: Int?,
        lastSyncedAt: Date?,
        lastError: String?,
        isSyncing: Bool
    ) {
        self.catalogRevision = catalogRevision
        self.lastSyncedAt = lastSyncedAt
        self.lastError = lastError
        self.isSyncing = isSyncing
    }
}

public enum RecipeCatalogSyncOutcome: Equatable, Sendable {
    case skippedCooldown
    case notModified(catalogRevision: Int?)
    case updated(CatalogApplyResult)
    case failed(String)
}

public struct RecipeCatalogHTTPResponse: Sendable {
    public let statusCode: Int
    public let data: Data
    public let etag: String?
    public let finalURL: URL?

    public init(
        statusCode: Int,
        data: Data,
        etag: String? = nil,
        finalURL: URL? = nil
    ) {
        self.statusCode = statusCode
        self.data = data
        self.etag = etag
        self.finalURL = finalURL
    }
}

/// 负责后台非阻塞同步静态 Recipe Registry（ETag、24 小时冷却、验签与失败回退）。
/// 同步成功后调用 `CachedUpdateRecipeStore.invalidate()`，新规则在下一轮检查更新时生效。
public actor RecipeCatalogSyncService {
    public static let defaultCooldownInterval: TimeInterval = 24 * 60 * 60

    public typealias FetchHandler = @Sendable (URLRequest) async throws -> RecipeCatalogHTTPResponse

    private let registryBaseURL: URL
    private let publicKeyBase64: String
    private let remoteStore: RemoteUpdateRecipeStore
    private let cachedStore: CachedUpdateRecipeStore?
    private let cooldownInterval: TimeInterval
    private let fetch: FetchHandler
    private let now: @Sendable () -> Date
    private var isSyncing = false

    public init(
        registryBaseURL: URL,
        publicKeyBase64: String,
        remoteStore: RemoteUpdateRecipeStore = RemoteUpdateRecipeStore(),
        cachedStore: CachedUpdateRecipeStore? = nil,
        cooldownInterval: TimeInterval = RecipeCatalogSyncService.defaultCooldownInterval,
        fetch: @escaping FetchHandler = { try await RecipeCatalogSyncService.defaultFetch($0) },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.registryBaseURL = registryBaseURL
        self.publicKeyBase64 = publicKeyBase64
        self.remoteStore = remoteStore
        self.cachedStore = cachedStore
        self.cooldownInterval = cooldownInterval
        self.fetch = fetch
        self.now = now
    }

    public func currentStatus() -> RecipeCatalogSyncStatus {
        let state = remoteStore.loadState()
        let revision = state.highestCatalogRevision > 0 ? state.highestCatalogRevision : nil
        return RecipeCatalogSyncStatus(
            catalogRevision: revision,
            lastSyncedAt: state.lastSyncedAt,
            lastError: state.lastError,
            isSyncing: isSyncing
        )
    }

    /// 非阻塞触发后台同步；已有同步进行中时直接返回 `.skippedCooldown`。
    @discardableResult
    public func syncIfNeeded(force: Bool = false) async -> RecipeCatalogSyncOutcome {
        guard !isSyncing else {
            return .skippedCooldown
        }

        let currentTime = now()
        let state = remoteStore.loadState()
        if !force,
           let lastSyncedAt = state.lastSyncedAt,
           currentTime.timeIntervalSince(lastSyncedAt) < cooldownInterval {
            return .skippedCooldown
        }

        isSyncing = true
        defer { isSyncing = false }

        do {
            let manifestURL = try RecipeCatalogPathValidator.resolveURL(
                relativePath: "manifest.json",
                baseURL: registryBaseURL
            )
            var manifestRequest = URLRequest(url: manifestURL)
            manifestRequest.timeoutInterval = 30
            if let etag = state.etag, !etag.isEmpty {
                manifestRequest.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }

            let manifestResponse = try await fetchAndValidateOrigin(manifestRequest)
            if manifestResponse.statusCode == 304 {
                try remoteStore.recordNotModified(etag: manifestResponse.etag ?? state.etag, at: currentTime)
                let rev = state.highestCatalogRevision > 0 ? state.highestCatalogRevision : nil
                return .notModified(catalogRevision: rev)
            }
            guard manifestResponse.statusCode == 200 else {
                throw RecipeCatalogError.httpStatus(manifestResponse.statusCode, url: manifestURL.absoluteString)
            }

            let sigURL = try RecipeCatalogPathValidator.resolveURL(
                relativePath: "manifest.sig",
                baseURL: registryBaseURL
            )
            var sigRequest = URLRequest(url: sigURL)
            sigRequest.timeoutInterval = 30
            let sigResponse = try await fetchAndValidateOrigin(sigRequest)
            guard sigResponse.statusCode == 200 else {
                throw RecipeCatalogError.httpStatus(sigResponse.statusCode, url: sigURL.absoluteString)
            }
            guard let sigText = String(data: sigResponse.data, encoding: .utf8) else {
                throw RecipeCatalogError.invalidSignatureEncoding
            }

            let precheck = try remoteStore.verifyManifest(
                manifestData: manifestResponse.data,
                signatureBase64: sigText,
                publicKeyBase64: publicKeyBase64
            )
            if precheck.isUnchanged {
                try remoteStore.recordNotModified(etag: manifestResponse.etag ?? state.etag, at: currentTime)
                return .notModified(catalogRevision: precheck.manifest.catalogRevision)
            }

            let bundleURL = try RecipeCatalogPathValidator.resolveURL(
                relativePath: precheck.manifest.bundle.path,
                baseURL: registryBaseURL
            )
            var bundleRequest = URLRequest(url: bundleURL)
            bundleRequest.timeoutInterval = 60
            let bundleResponse = try await fetchAndValidateOrigin(bundleRequest)
            guard bundleResponse.statusCode == 200 else {
                throw RecipeCatalogError.httpStatus(bundleResponse.statusCode, url: bundleURL.absoluteString)
            }

            let applyResult = try remoteStore.applyVerifiedCatalog(
                manifestData: manifestResponse.data,
                signatureBase64: sigText,
                bundleData: bundleResponse.data,
                publicKeyBase64: publicKeyBase64,
                etag: manifestResponse.etag,
                now: currentTime
            )

            if applyResult.change == .updated {
                cachedStore?.invalidate()
                return .updated(applyResult)
            }
            return .notModified(catalogRevision: applyResult.catalogRevision)
        } catch {
            let message = error.localizedDescription
            remoteStore.recordSyncFailure(message, at: currentTime)
            return .failed(message)
        }
    }

    private func fetchAndValidateOrigin(_ request: URLRequest) async throws -> RecipeCatalogHTTPResponse {
        let response = try await fetch(request)
        if let finalURL = response.finalURL {
            guard finalURL.scheme?.lowercased() == "https",
                  finalURL.host(percentEncoded: false)?.lowercased() == registryBaseURL.host(percentEncoded: false)?.lowercased(),
                  finalURL.port == registryBaseURL.port else {
                throw RecipeCatalogError.insecureOrCrossOriginURL(finalURL.absoluteString)
            }
        }
        return response
    }

    public static func defaultFetch(_ request: URLRequest) async throws -> RecipeCatalogHTTPResponse {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return RecipeCatalogHTTPResponse(
            statusCode: httpResponse.statusCode,
            data: data,
            etag: httpResponse.value(forHTTPHeaderField: "ETag"),
            finalURL: httpResponse.url
        )
    }
}
