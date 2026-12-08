import CryptoKit
import Foundation

public struct RecipeCatalogManifest: Codable, Equatable, Sendable {
    public static let supportedCatalogSchemaVersion = 1

    public struct BundleDescriptor: Codable, Equatable, Sendable {
        public let path: String
        public let sha256: String
        public let size: Int

        public init(path: String, sha256: String, size: Int) {
            self.path = path
            self.sha256 = sha256
            self.size = size
        }
    }

    public enum EntryStatus: String, Codable, Equatable, Sendable {
        case active
        case disabled
    }

    public struct Entry: Codable, Equatable, Sendable {
        public let id: String
        public let schemaVersion: Int
        public let revision: Int
        public let path: String?
        public let sha256: String?
        public let size: Int
        public let minClientSchema: Int
        public let status: EntryStatus

        public init(
            id: String,
            schemaVersion: Int,
            revision: Int,
            path: String?,
            sha256: String?,
            size: Int,
            minClientSchema: Int,
            status: EntryStatus
        ) {
            self.id = id
            self.schemaVersion = schemaVersion
            self.revision = revision
            self.path = path
            self.sha256 = sha256
            self.size = size
            self.minClientSchema = minClientSchema
            self.status = status
        }
    }

    public let catalogSchemaVersion: Int
    public let catalogRevision: Int
    public let generatedAt: String
    public let bundle: BundleDescriptor
    public let recipes: [Entry]

    public init(
        catalogSchemaVersion: Int = RecipeCatalogManifest.supportedCatalogSchemaVersion,
        catalogRevision: Int,
        generatedAt: String,
        bundle: BundleDescriptor,
        recipes: [Entry]
    ) {
        self.catalogSchemaVersion = catalogSchemaVersion
        self.catalogRevision = catalogRevision
        self.generatedAt = generatedAt
        self.bundle = bundle
        self.recipes = recipes
    }

    public var disabledIDs: Set<String> {
        Set(recipes.filter { $0.status == .disabled }.map(\.id))
    }

    public var entriesByID: [String: Entry] {
        var result: [String: Entry] = [:]
        for entry in recipes {
            result[entry.id] = entry
        }
        return result
    }
}

public enum RecipeCatalogError: LocalizedError, Equatable, Sendable {
    case invalidPublicKey
    case invalidSignatureEncoding
    case signatureVerificationFailed
    case unsupportedCatalogSchemaVersion(Int)
    case invalidCatalogRevision(Int)
    case rollbackDetected(remoteRevision: Int, localRevision: Int)
    case catalogRevisionConflict(revision: Int)
    case unsafeRelativePath(String)
    case insecureOrCrossOriginURL(String)
    case bundleSizeLimitExceeded(actual: Int, limit: Int)
    case bundleSizeMismatch(expected: Int, actual: Int)
    case bundleChecksumMismatch(expected: String, actual: String)
    case unsupportedBundleSchemaVersion(Int)
    case invalidBundleFormat(String)
    case duplicateManifestEntryID(String)
    case httpStatus(Int, url: String)

    public var errorDescription: String? {
        switch self {
        case .invalidPublicKey:
            return "内置 Recipe Registry 公钥格式无效"
        case .invalidSignatureEncoding:
            return "manifest.sig 签名编码无效（需要 64 字节 Base64）"
        case .signatureVerificationFailed:
            return "manifest.json Ed25519 签名校验失败"
        case let .unsupportedCatalogSchemaVersion(version):
            return "不支持的 catalogSchemaVersion：\(version)"
        case let .invalidCatalogRevision(revision):
            return "无效的 catalogRevision：\(revision)"
        case let .rollbackDetected(remote, local):
            return "检测到规则库回滚：远端 revision \(remote) 小于本地已接受 revision \(local)"
        case let .catalogRevisionConflict(revision):
            return "检测到同版本目录冲突：catalogRevision \(revision) 内容摘要与本地不一致"
        case let .unsafeRelativePath(path):
            return "manifest 包含不安全的相对路径：\(path)"
        case let .insecureOrCrossOriginURL(url):
            return "拒绝不安全或跨源的 Registry 地址：\(url)"
        case let .bundleSizeLimitExceeded(actual, limit):
            return "规则包体积 \(actual) 字节超过上限 \(limit) 字节"
        case let .bundleSizeMismatch(expected, actual):
            return "规则包体积不匹配：期望 \(expected) 字节，实际 \(actual) 字节"
        case let .bundleChecksumMismatch(expected, actual):
            return "规则包 SHA-256 校验失败：期望 \(expected)，实际 \(actual)"
        case let .unsupportedBundleSchemaVersion(version):
            return "不支持的 recipes-bundle schemaVersion：\(version)"
        case let .invalidBundleFormat(message):
            return "recipes-bundle.json 格式无效：\(message)"
        case let .duplicateManifestEntryID(id):
            return "manifest 包含重复的 Recipe ID：\(id)"
        case let .httpStatus(code, url):
            return "请求失败（HTTP \(code)）：\(url)"
        }
    }
}

public enum RecipeCatalogCrypto {
    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 使用 Ed25519 公钥（32 字节 Base64）对 `manifest.json` 原始字节验证 `manifest.sig`（64 字节 Base64）。
    public static func verifyEd25519Signature(
        manifestData: Data,
        signatureBase64: String,
        publicKeyBase64: String
    ) throws {
        let trimmedPub = publicKeyBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pubData = Data(base64Encoded: trimmedPub), pubData.count == 32 else {
            throw RecipeCatalogError.invalidPublicKey
        }
        let publicKey: Curve25519.Signing.PublicKey
        do {
            publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: pubData)
        } catch {
            throw RecipeCatalogError.invalidPublicKey
        }

        let trimmedSig = signatureBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sigData = Data(base64Encoded: trimmedSig), sigData.count == 64 else {
            throw RecipeCatalogError.invalidSignatureEncoding
        }

        guard publicKey.isValidSignature(sigData, for: manifestData) else {
            throw RecipeCatalogError.signatureVerificationFailed
        }
    }
}

public enum RecipeCatalogPathValidator {
    /// 仅允许安全相对路径：禁止绝对路径、`..`、反斜杠、协议前缀与空路径。
    public static func validateRelativePath(_ rawPath: String) throws -> String {
        let path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.contains("\\"),
              !path.contains("://"),
              !path.contains("?"),
              !path.contains("#") else {
            throw RecipeCatalogError.unsafeRelativePath(rawPath)
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty,
              segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw RecipeCatalogError.unsafeRelativePath(rawPath)
        }
        return path
    }

    /// 将安全相对路径解析到 Registry 根 URL，并强制要求 HTTPS 且同源（host + port 一致）。
    public static func resolveURL(relativePath: String, baseURL: URL) throws -> URL {
        guard baseURL.scheme?.lowercased() == "https",
              let baseHost = baseURL.host(percentEncoded: false)?.lowercased(),
              !baseHost.isEmpty else {
            throw RecipeCatalogError.insecureOrCrossOriginURL(baseURL.absoluteString)
        }
        let safePath = try validateRelativePath(relativePath)
        let normalizedBase = baseURL.absoluteString.hasSuffix("/")
            ? baseURL
            : baseURL.appendingPathComponent("")
        guard let resolved = URL(string: safePath, relativeTo: normalizedBase)?.absoluteURL,
              resolved.scheme?.lowercased() == "https",
              resolved.host(percentEncoded: false)?.lowercased() == baseHost,
              resolved.port == baseURL.port else {
            throw RecipeCatalogError.insecureOrCrossOriginURL(safePath)
        }
        return resolved
    }
}

public enum RemoteRecipeSecurityValidator {
    /// 校验远程 Recipe 是否满足安全边界：禁止 `heuristic`，所有 URL 必须为 `https://`。
    public static func validate(_ recipe: UpdateRecipe) -> String? {
        if case .heuristic = recipe.source {
            return "远程规则禁止使用 heuristic 来源"
        }

        switch recipe.source {
        case .githubRelease, .homebrewCask, .none:
            break
        case let .sparkle(feedURL, _):
            if let error = validateHTTPS(feedURL, field: "source.feedURL") { return error }
        case let .electronUpdater(url, _):
            if let error = validateHTTPS(url, field: "source.url") { return error }
        case let .json(url, _, _, _):
            if let error = validateHTTPS(url, field: "source.url") { return error }
        case let .redirect(url, _):
            if let error = validateHTTPS(url, field: "source.url") { return error }
        case let .html(checks, _, download):
            for (index, check) in checks.enumerated() {
                if let error = validateHTTPS(check.url, field: "source.checks[\(index)].url") {
                    return error
                }
            }
            if let downloadURL = download?.url,
               let error = validateHTTPS(downloadURL, field: "source.download.url") {
                return error
            }
        case .heuristic:
            return "远程规则禁止使用 heuristic 来源"
        }

        if let packageURL = recipe.packageURL,
           let error = validateHTTPS(packageURL, field: "packageURL") {
            return error
        }

        if let updatePageURL = recipe.updatePageURL,
           !isHTTPS(updatePageURL) {
            return "updatePageURL 必须使用 https:// 协议"
        }

        return nil
    }

    private static func validateHTTPS(_ value: ArchString, field: String) -> String? {
        switch value.storage {
        case let .single(raw):
            return isHTTPSString(raw) ? nil : "\(field) 必须使用 https:// 协议"
        case let .perArchitecture(mapping):
            for (arch, raw) in mapping {
                if !isHTTPSString(raw) {
                    return "\(field).\(arch) 必须使用 https:// 协议"
                }
            }
            return nil
        }
    }

    private static func isHTTPSString(_ raw: String) -> Bool {
        let sample = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "{version}", with: "1.0.0")
        guard let url = URL(string: sample) else {
            return false
        }
        return isHTTPS(url)
    }

    private static func isHTTPS(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https" else {
            return false
        }
        return url.host(percentEncoded: false)?.isEmpty == false
    }
}

/// 逐条隔离解码 `recipes-bundle.json`，单条损坏不会导致整包失败。
public struct RecipeCatalogBundleDecoder {
    public static let supportedBundleSchemaVersion = 1

    public enum DecodeOutcome: Sendable {
        case decoded(UpdateRecipe)
        case failed(String)
    }

    public struct DecodedItem: Sendable {
        public let index: Int
        public let outcome: DecodeOutcome
    }

    public struct DecodedBundle: Sendable {
        public let schemaVersion: Int
        public let items: [DecodedItem]
    }

    public static func decode(data: Data) throws -> DecodedBundle {
        let rawObject: Any
        do {
            rawObject = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw RecipeCatalogError.invalidBundleFormat("不是有效的 JSON：\(error.localizedDescription)")
        }

        guard let root = rawObject as? [String: Any] else {
            throw RecipeCatalogError.invalidBundleFormat("顶层必须是 JSON 对象")
        }
        guard let schemaVersion = root["schemaVersion"] as? Int else {
            throw RecipeCatalogError.invalidBundleFormat("缺少 schemaVersion")
        }
        guard schemaVersion == supportedBundleSchemaVersion else {
            throw RecipeCatalogError.unsupportedBundleSchemaVersion(schemaVersion)
        }
        guard let rawRecipes = root["recipes"] as? [Any] else {
            throw RecipeCatalogError.invalidBundleFormat("缺少 recipes 数组")
        }

        let decoder = JSONDecoder()
        var items: [DecodedItem] = []
        items.reserveCapacity(rawRecipes.count)

        for (index, element) in rawRecipes.enumerated() {
            guard JSONSerialization.isValidJSONObject(element) else {
                items.append(DecodedItem(index: index, outcome: .failed("recipes[\(index)] 不是 JSON 对象")))
                continue
            }
            do {
                let itemData = try JSONSerialization.data(withJSONObject: element, options: [])
                let recipe = try decoder.decode(UpdateRecipe.self, from: itemData)
                items.append(DecodedItem(index: index, outcome: .decoded(recipe)))
            } catch {
                items.append(DecodedItem(index: index, outcome: .failed("recipes[\(index)] 解码失败：\(error.localizedDescription)")))
            }
        }

        return DecodedBundle(schemaVersion: schemaVersion, items: items)
    }
}
