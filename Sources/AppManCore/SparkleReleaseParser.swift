import Foundation

final class SparkleReleaseParser: NSObject, XMLParserDelegate {
    struct Item {
        let version: String
        /// item 内所有 dmg/pkg/zip 地址，按文档顺序。
        let packageURLs: [URL]
    }

    private let baseURL: URL
    private var items: [Item] = []
    private var currentShortVersion: String?
    private var currentBuildVersion: String?
    private var currentPackageURLs: [URL] = []
    private var capturedText = ""
    private var isInsideItem = false

    init(baseURL: URL) {
        self.baseURL = baseURL
    }

    static func parseLatestRelease(from data: Data, baseURL: URL) -> SelfHostedRelease? {
        guard let items = parseItems(from: data, baseURL: baseURL),
              let item = latestItem(in: items) else {
            return nil
        }
        return SelfHostedRelease(latestVersion: item.version, packageURL: item.packageURLs.first)
    }

    /// 返回 appcast 中全部带版本的 item；XML 无法解析时返回 nil。
    static func parseItems(from data: Data, baseURL: URL) -> [Item]? {
        let delegate = SparkleReleaseParser(baseURL: baseURL)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else {
            return nil
        }
        return delegate.items
    }

    static func latestItem(in items: [Item]) -> Item? {
        items.max(by: { first, second in
            first.version.compare(second.version, options: .numeric) == .orderedAscending
        })
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        capturedText = ""

        if elementName == "item" {
            isInsideItem = true
            resetCurrentItem()
        }

        guard isInsideItem else {
            return
        }

        if let shortVersion = sparkleValue(named: "shortVersionString", in: attributeDict) {
            currentShortVersion = currentShortVersion ?? shortVersion.removingVersionPrefix()
        }
        if let buildVersion = sparkleValue(named: "version", in: attributeDict) {
            currentBuildVersion = currentBuildVersion ?? buildVersion.removingVersionPrefix()
        }

        if let urlValue = attributeValue(named: "url", in: attributeDict) {
            appendPackageURL(urlValue)
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        capturedText += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        defer {
            capturedText = ""
        }

        if elementName == "item" {
            // sparkle:shortVersionString 优先于 sparkle:version，不论写成属性还是子元素。
            if let version = currentShortVersion ?? currentBuildVersion {
                items.append(Item(version: version, packageURLs: currentPackageURLs))
            }
            isInsideItem = false
            resetCurrentItem()
            return
        }

        guard isInsideItem else {
            return
        }

        let name = qName ?? elementName
        let value = capturedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            return
        }

        if name.hasSuffix("shortVersionString") {
            currentShortVersion = currentShortVersion ?? value.removingVersionPrefix()
        } else if name.hasSuffix("version") {
            currentBuildVersion = currentBuildVersion ?? value.removingVersionPrefix()
        } else {
            appendPackageURL(value)
        }
    }

    private func resetCurrentItem() {
        currentShortVersion = nil
        currentBuildVersion = nil
        currentPackageURLs = []
    }

    private func appendPackageURL(_ value: String) {
        guard let url = URL(string: value, relativeTo: baseURL)?.absoluteURL,
              PackageURLParser.isPackageURL(url),
              !currentPackageURLs.contains(url) else {
            return
        }
        currentPackageURLs.append(url)
    }

    private func sparkleValue(named suffix: String, in attributes: [String: String]) -> String? {
        for (key, value) in attributes where key.hasSuffix(suffix) && !value.isEmpty {
            return value
        }
        return nil
    }

    private func attributeValue(named name: String, in attributes: [String: String]) -> String? {
        for (key, value) in attributes where key == name || key.hasSuffix(":\(name)") {
            return value.isEmpty ? nil : value
        }
        return nil
    }
}
