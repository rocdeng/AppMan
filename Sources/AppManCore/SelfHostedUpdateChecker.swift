import Foundation

public protocol SelfUpdateSearching: Sendable {
    func searchOfficialWebsite(for app: AppRecord) throws -> URL?
}

public struct GoogleSelfUpdateSearcher: SelfUpdateSearching {
    private let fetchData: @Sendable (URL) throws -> Data

    public init(fetchData: @escaping @Sendable (URL) throws -> Data = { url in
        try Data(contentsOf: url)
    }) {
        self.fetchData = fetchData
    }

    public func searchOfficialWebsite(for app: AppRecord) throws -> URL? {
        guard let url = searchURL(for: app) else {
            return nil
        }

        let data = try fetchData(url)
        guard let html = String(data: data, encoding: .utf8) else {
            return nil
        }
        return GoogleSearchResultParser.firstCandidateURL(in: html)
    }

    private func searchURL(for app: AppRecord) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.google.com"
        components.path = "/search"
        let bundlePart = app.bundleIdentifier.map { " \($0)" } ?? ""
        components.queryItems = [
            URLQueryItem(name: "q", value: "\(app.name)\(bundlePart) mac official download"),
        ]
        return components.url
    }
}

public struct PreferredSelfUpdateSearcher: SelfUpdateSearching {
    private let tinyFishAPIKey: String
    private let tinyFishSearcher: TinyFishSelfUpdateSearcher
    private let googleSearcher: GoogleSelfUpdateSearcher

    public init(
        tinyFishAPIKey: String,
        tinyFishSearcher: TinyFishSelfUpdateSearcher? = nil,
        googleSearcher: GoogleSelfUpdateSearcher = GoogleSelfUpdateSearcher()
    ) {
        self.tinyFishAPIKey = tinyFishAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.tinyFishSearcher = tinyFishSearcher ?? TinyFishSelfUpdateSearcher(apiKey: tinyFishAPIKey)
        self.googleSearcher = googleSearcher
    }

    public func searchOfficialWebsite(for app: AppRecord) throws -> URL? {
        if !tinyFishAPIKey.isEmpty {
            return try tinyFishSearcher.searchOfficialWebsite(for: app)
        }
        return try googleSearcher.searchOfficialWebsite(for: app)
    }
}

public struct TinyFishSelfUpdateSearcher: SelfUpdateSearching {
    private let apiKey: String
    private let fetchData: @Sendable (URL, [String: String]) throws -> Data

    public init(
        apiKey: String,
        fetchData: @escaping @Sendable (URL, [String: String]) throws -> Data = { url, headers in
            try TinyFishSelfUpdateSearcher.defaultFetchData(url: url, headers: headers)
        }
    ) {
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.fetchData = fetchData
    }

    public func searchOfficialWebsite(for app: AppRecord) throws -> URL? {
        guard !apiKey.isEmpty, let url = searchURL(for: app) else {
            return nil
        }

        let data = try fetchData(url, ["X-API-Key": apiKey])
        let response = try JSONDecoder().decode(TinyFishSearchResponse.self, from: data)
        return response.results
            .map(\.url)
            .first { GoogleSearchResultParser.isAllowedCandidate($0) }
            .map(GoogleSearchResultParser.normalized)
    }

    private func searchURL(for app: AppRecord) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.search.tinyfish.ai"
        let bundlePart = app.bundleIdentifier.map { " \($0)" } ?? ""
        components.queryItems = [
            URLQueryItem(name: "query", value: "\(app.name)\(bundlePart) mac official download"),
            URLQueryItem(name: "limit", value: "10"),
            URLQueryItem(name: "purpose", value: "Find the official website or official download/update page for this macOS app"),
        ]
        return components.url
    }

    public static func defaultFetchData(url: URL, headers: [String: String]) throws -> Data {
        var request = URLRequest(url: url)
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        return try URLSession.shared.synchronousData(for: request)
    }
}

private struct TinyFishSearchResponse: Decodable {
    let results: [TinyFishSearchResult]
}

private struct TinyFishSearchResult: Decodable {
    let url: URL
}

public struct SelfHostedUpdateChecker: AppUpdateChecking {
    private let googleSearcher: any SelfUpdateSearching
    private let recipeStore: any UpdateRecipeStoring
    private let fetchData: @Sendable (URL) throws -> Data
    private let resolveFinalURL: @Sendable (URL) throws -> URL

    public init(
        googleSearcher: any SelfUpdateSearching = GoogleSelfUpdateSearcher(),
        recipeStore: any UpdateRecipeStoring = CachedUpdateRecipeStore(),
        fetchData: @escaping @Sendable (URL) throws -> Data = { url in
            try SelfHostedUpdateChecker.defaultFetchData(url)
        },
        resolveFinalURL: @escaping @Sendable (URL) throws -> URL = { url in
            try RedirectDownloadUpdateDetector.defaultResolveFinalURL(url)
        }
    ) {
        self.googleSearcher = googleSearcher
        self.recipeStore = recipeStore
        self.fetchData = fetchData
        self.resolveFinalURL = resolveFinalURL
    }

    public func checkUpdates(for apps: [AppRecord]) throws -> [AppRecord] {
        try checkUpdates(for: apps, onProgress: { _ in })
    }

    public func checkUpdates(
        for apps: [AppRecord],
        onProgress: @escaping @Sendable (AppRecord) -> Void
    ) throws -> [AppRecord] {
        let recipes = try recipeStore.loadReport().recipes
        // 同一轮检查共用一个 Runner，让多个 App 指向同一个 URL 时只请求一次。
        let evaluator = RecipeUpdateEvaluator(runner: UpdateRecipeRunner(
            fetchData: fetchData,
            resolveFinalURL: resolveFinalURL
        ))
        return try LimitedConcurrentMap.map(apps, limit: 3, onResult: onProgress) { app in
            guard case .manual = app.installSource else {
                var updatedApp = app
                updatedApp.updateStatus = .unsupported(reason: "暂不支持此安装渠道")
                return updatedApp
            }

            return checkUpdate(for: app, recipes: recipes, evaluator: evaluator)
        }
    }

    private func checkUpdate(
        for app: AppRecord,
        recipes: [UpdateRecipe],
        evaluator: RecipeUpdateEvaluator
    ) -> AppRecord {
        if let recipe = UpdateRecipeMatcher.bestRecipe(for: app, in: recipes) {
            return checkUpdate(for: app, recipe: recipe, evaluator: evaluator)
        }

        var updatedApp = app
        updatedApp.updatePackageSHA256 = nil
        do {
            if let candidateURL = try googleSearcher.searchOfficialWebsite(for: app) {
                updatedApp.updateURL = candidateURL
                updatedApp.updateStatus = .needsOfficialWebsiteConfirmation(candidateURL: candidateURL)
            } else {
                updatedApp.updateStatus = .needsManualUpdateURL
            }
        } catch {
            updatedApp.updateStatus = .needsManualUpdateURL
        }
        return updatedApp
    }

    private func checkUpdate(
        for app: AppRecord,
        recipe: UpdateRecipe,
        evaluator: RecipeUpdateEvaluator
    ) -> AppRecord {
        if case let .none(reason) = recipe.source {
            return evaluator.status(for: reason, recipe: recipe, app: app)
        }

        if let checkedApp = evaluator.evaluate(recipe, for: app) {
            return checkedApp
        }

        var updatedApp = app
        updatedApp.updateURL = recipe.updatePageURL ?? recipe.source.referenceURL(for: evaluator.architecture)
        updatedApp.updateURLIsDirectDownload = false
        updatedApp.updatePackageSHA256 = nil
        if case .heuristic = recipe.source {
            updatedApp.updateStatus = .undetectable
        } else {
            updatedApp.updateStatus = .checkFailed(message: "Recipe 没有从来源中取到版本号")
        }
        return updatedApp
    }

    public static func defaultFetchData(_ url: URL) throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("AppMan", forHTTPHeaderField: "User-Agent")
        // 匿名 GitHub API 每小时只有 60 次；开发和批量验证时可用 GITHUB_TOKEN 提高到 5000 次。
        if url.host(percentEncoded: false) == "api.github.com",
           let token = ProcessInfo.processInfo.environment["GITHUB_TOKEN"], !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return try URLSession.shared.synchronousData(for: request)
    }
}

private enum GoogleSearchResultParser {
    static func firstCandidateURL(in html: String) -> URL? {
        let patterns = [
            #"/url\?q=(https?://[^"&]+)"#,
            #"href="(https?://[^"]+)""#,
        ]

        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else {
                continue
            }
            let range = NSRange(html.startIndex..<html.endIndex, in: html)
            let matches = regex.matches(in: html, range: range)
            for match in matches {
                guard match.numberOfRanges > 1,
                      let urlRange = Range(match.range(at: 1), in: html) else {
                    continue
                }
                let rawValue = String(html[urlRange])
                guard let decodedValue = rawValue.removingPercentEncoding ?? rawValue as String?,
                      let url = URL(string: decodedValue),
                      isAllowedCandidate(url) else {
                    continue
                }
                return normalized(url)
            }
        }

        return nil
    }

    static func isAllowedCandidate(_ url: URL) -> Bool {
        guard let host = url.host(percentEncoded: false)?.lowercased() else {
            return false
        }

        let blockedHosts = [
            "google.",
            "support.google.",
            "webcache.googleusercontent.",
            "youtube.",
            "apps.apple.",
            "itunes.apple.",
            "apps.microsoft.",
            "github.com",
            "sourceforge.net",
            "macupdate.com",
            "softonic.com",
            "cnet.com",
        ]

        return !blockedHosts.contains { host == $0 || host.contains($0) }
    }

    static func normalized(_ url: URL) -> URL {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.query = nil
        components?.fragment = nil
        return components?.url ?? url
    }
}

extension URLSession {
    func synchronousData(for request: URLRequest) throws -> Data {
        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<Data, Error>!
        dataTask(with: request) { data, response, error in
            if let error {
                result = .failure(error)
            } else if let response = response as? HTTPURLResponse,
                      !(200...299).contains(response.statusCode) {
                result = .failure(HTTPStatusError(statusCode: response.statusCode, url: request.url))
            } else {
                result = .success(data ?? Data())
            }
            semaphore.signal()
        }.resume()
        semaphore.wait()
        return try result.get()
    }
}

private struct HTTPStatusError: LocalizedError {
    let statusCode: Int
    let url: URL?

    var errorDescription: String? {
        if let url {
            return "HTTP \(statusCode)：\(url.host() ?? url.absoluteString)"
        }
        return "HTTP \(statusCode)"
    }
}
