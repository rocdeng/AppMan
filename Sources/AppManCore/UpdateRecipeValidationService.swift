import Foundation

public struct UpdateRecipeValidationResult: Equatable, Sendable {
    public let recipe: UpdateRecipe
    public let latestVersion: String?
    public let packageURL: URL?
    public let packageSHA256: String?
    public let downloadIsValid: Bool
    public let downloadValidationMessage: String

    public init(
        recipe: UpdateRecipe,
        latestVersion: String?,
        packageURL: URL?,
        packageSHA256: String? = nil,
        downloadIsValid: Bool,
        downloadValidationMessage: String
    ) {
        self.recipe = recipe
        self.latestVersion = latestVersion
        self.packageURL = packageURL
        self.packageSHA256 = packageSHA256
        self.downloadIsValid = downloadIsValid
        self.downloadValidationMessage = downloadValidationMessage
    }
}

public struct UpdateRecipeValidationService: Sendable {
    private let recipeStore: any UpdateRecipeStoring
    private let architecture: PackageTargetArchitecture
    private let fetchData: @Sendable (URL) throws -> Data
    private let probeDownload: @Sendable (URL) throws -> String

    public init(
        recipeStore: any UpdateRecipeStoring = FileUpdateRecipeStore(),
        architecture: PackageTargetArchitecture = .current,
        fetchData: @escaping @Sendable (URL) throws -> Data = { try SelfHostedUpdateChecker.defaultFetchData($0) }
    ) {
        self.recipeStore = recipeStore
        self.architecture = architecture
        self.fetchData = fetchData
        self.probeDownload = { try Self.defaultProbeDownload($0) }
    }

    init(
        recipeStore: any UpdateRecipeStoring,
        architecture: PackageTargetArchitecture = .current,
        fetchData: @escaping @Sendable (URL) throws -> Data,
        probeDownload: @escaping @Sendable (URL) throws -> String
    ) {
        self.recipeStore = recipeStore
        self.architecture = architecture
        self.fetchData = fetchData
        self.probeDownload = probeDownload
    }

    public func matchingRecipe(for app: AppRecord) throws -> UpdateRecipe? {
        UpdateRecipeMatcher.bestRecipe(for: app, in: try recipeStore.loadReport().recipes)
    }

    public func validate(
        app: AppRecord,
        recipe: UpdateRecipe,
        architecture overrideArchitecture: PackageTargetArchitecture? = nil,
        probeDownload shouldProbeDownload: Bool = true
    ) throws -> UpdateRecipeValidationResult {
        let targetArchitecture = overrideArchitecture ?? architecture

        if case .none = recipe.source {
            return UpdateRecipeValidationResult(
                recipe: recipe,
                latestVersion: nil,
                packageURL: nil,
                downloadIsValid: false,
                downloadValidationMessage: "此规则声明没有可检查的版本来源"
            )
        }

        let release: UpdateRecipeRelease?
        do {
            release = try UpdateRecipeRunner(
                fetchData: fetchData,
                architecture: targetArchitecture
            ).latestRelease(using: recipe, for: app)
        } catch {
            return UpdateRecipeValidationResult(
                recipe: recipe,
                latestVersion: nil,
                packageURL: nil,
                downloadIsValid: false,
                downloadValidationMessage: "检查规则执行失败：\(error.localizedDescription)"
            )
        }
        guard let release else {
            return UpdateRecipeValidationResult(
                recipe: recipe,
                latestVersion: nil,
                packageURL: nil,
                downloadIsValid: false,
                downloadValidationMessage: "未能从检查规则中提取版本号"
            )
        }

        guard let packageURL = release.packageURL else {
            return UpdateRecipeValidationResult(
                recipe: recipe,
                latestVersion: release.latestVersion,
                packageURL: nil,
                downloadIsValid: false,
                downloadValidationMessage: "已获取最新版本，但未抓取到安装包地址"
            )
        }

        if Self.hasArchitectureConflict(packageURL, for: targetArchitecture) {
            return UpdateRecipeValidationResult(
                recipe: recipe,
                latestVersion: release.latestVersion,
                packageURL: packageURL,
                downloadIsValid: false,
                downloadValidationMessage: "安装包架构与目标架构（\(targetArchitecture.recipeKey)）不匹配"
            )
        }

        guard shouldProbeDownload else {
            return UpdateRecipeValidationResult(
                recipe: recipe,
                latestVersion: release.latestVersion,
                packageURL: packageURL,
                packageSHA256: release.sha256,
                downloadIsValid: true,
                downloadValidationMessage: "未探测安装包地址"
            )
        }

        do {
            let detail = try probeDownload(packageURL)
            return UpdateRecipeValidationResult(
                recipe: recipe,
                latestVersion: release.latestVersion,
                packageURL: packageURL,
                packageSHA256: release.sha256,
                downloadIsValid: true,
                downloadValidationMessage: detail
            )
        } catch {
            return UpdateRecipeValidationResult(
                recipe: recipe,
                latestVersion: release.latestVersion,
                packageURL: packageURL,
                downloadIsValid: false,
                downloadValidationMessage: "安装包地址访问失败：\(error.localizedDescription)"
            )
        }
    }

    static func hasArchitectureConflict(_ url: URL, for architecture: PackageTargetArchitecture = .current) -> Bool {
        let name = url.lastPathComponent.lowercased()
        switch architecture {
        case .appleSilicon:
            return name.contains("x86_64") || name.contains("x64") || name.contains("amd64") || name.contains("intel")
        case .intel:
            return name.contains("arm64") || name.contains("aarch64") || name.contains("apple-silicon")
        }
    }

    static func filename(fromContentDisposition header: String) -> String? {
        guard let range = header.range(of: #"filename\*?=(?:UTF-8'')?"?([^";]+)"?"#, options: .regularExpression) else {
            return nil
        }
        let match = String(header[range])
        let value = match.drop { $0 != "=" }.dropFirst()
        return String(value)
            .replacingOccurrences(of: "UTF-8''", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            .removingPercentEncoding
    }

    private static func defaultProbeDownload(_ url: URL) throws -> String {
        var request = URLRequest(url: url)
        // 部分 CDN 拒绝 HEAD（返回 405）；GET 只取首字节，并在拿到响应头后立即取消，
        // 服务器忽略 Range 时也不会把整个安装包读进内存。
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.timeoutInterval = 60

        let probe = HeaderProbe()
        let session = URLSession(configuration: .ephemeral, delegate: probe, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        session.dataTask(with: request).resume()
        probe.semaphore.wait()

        if let error = probe.error {
            throw error
        }
        guard let response = probe.response else {
            throw UpdateRecipeProbeError.missingHTTPResponse
        }
        guard (200...399).contains(response.statusCode) else {
            throw UpdateRecipeProbeError.httpStatus(response.statusCode)
        }

        let finalURL = response.url ?? url
        // 对象存储的签名地址常把文件名放在 Content-Disposition 里，路径本身没有扩展名。
        let dispositionFilename = response.value(forHTTPHeaderField: "Content-Disposition")
            .flatMap(Self.filename(fromContentDisposition:))
        let finalLooksLikePackage = PackageURLParser.isPackageURL(finalURL)
            || dispositionFilename.map { PackageURLParser.isPackageURL(URL(fileURLWithPath: $0)) } == true
        guard finalLooksLikePackage else {
            throw UpdateRecipeProbeError.redirectedToNonPackage(finalURL)
        }
        if response.mimeType?.lowercased() == "text/html" {
            throw UpdateRecipeProbeError.unexpectedContentType("text/html")
        }

        let totalBytes: Int64?
        if response.statusCode == 206,
           let contentRange = response.value(forHTTPHeaderField: "Content-Range"),
           let total = contentRange.split(separator: "/").last.flatMap({ Int64($0) }) {
            totalBytes = total
        } else if response.statusCode == 200, response.expectedContentLength > 0 {
            totalBytes = response.expectedContentLength
        } else {
            totalBytes = nil
        }
        let size = totalBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        return [
            "HTTP \(response.statusCode)",
            size.map { "大小 \($0)" },
            finalURL == url ? nil : "已跟随重定向",
        ].compactMap { $0 }.joined(separator: "，")
    }
}

private final class HeaderProbe: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let semaphore = DispatchSemaphore(value: 0)
    private(set) var response: HTTPURLResponse?
    private(set) var error: Error?
    private var finished = false

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        self.response = response as? HTTPURLResponse
        completionHandler(.cancel)
        finish()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if response == nil {
            self.error = error
        }
        finish()
    }

    private func finish() {
        guard !finished else {
            return
        }
        finished = true
        semaphore.signal()
    }
}

private enum UpdateRecipeProbeError: LocalizedError {
    case missingHTTPResponse
    case httpStatus(Int)
    case redirectedToNonPackage(URL)
    case unexpectedContentType(String)

    var errorDescription: String? {
        switch self {
        case .missingHTTPResponse:
            return "没有收到 HTTP 响应"
        case let .httpStatus(statusCode):
            return "HTTP \(statusCode)"
        case let .redirectedToNonPackage(url):
            return "最终地址不是安装包：\(url.host(percentEncoded: false) ?? "未知主机")\(url.path)"
        case let .unexpectedContentType(contentType):
            return "响应内容类型不正确：\(contentType)"
        }
    }
}
