import Foundation

/// electron-updater 的 `latest-mac.yml` 里 AppMan 用到的部分。
struct ElectronUpdaterFeed: Equatable {
    let version: String?
    /// `files[].url` 在前，顶层 `path:` 在后，已去重，保持文件顺序。
    let packageNames: [String]
}

/// 只覆盖 `latest-mac.yml` 的结构：顶层 `version:` / `path:` 与 `files:` 列表里的 `url:`。
/// 不是通用 YAML 解析器；其他键（`sha512`、`size`、`releaseDate` 等）一律忽略。
enum UpdateRecipeYAML {
    static func parseElectronUpdaterFeed(_ text: String) -> ElectronUpdaterFeed {
        var version: String?
        var path: String?
        var fileNames: [String] = []
        var isInsideFiles = false

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }

            let indent = line.prefix { $0 == " " }.count
            let isListItem = trimmed == "-" || trimmed.hasPrefix("- ")

            // YAML 允许 `files:` 下的列表项与键同缩进，所以列表项不算顶层键。
            if indent == 0, !isListItem {
                guard let (key, value) = keyValue(trimmed) else {
                    isInsideFiles = false
                    continue
                }
                isInsideFiles = key == "files"
                switch key {
                case "version":
                    version = value.isEmpty ? nil : value
                case "path":
                    path = value.isEmpty ? nil : value
                default:
                    break
                }
                continue
            }

            guard isInsideFiles else {
                continue
            }
            let content = isListItem
                ? String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
                : trimmed
            if let (key, value) = keyValue(content), key == "url", !value.isEmpty {
                fileNames.append(value)
            }
        }

        var names: [String] = []
        for name in fileNames + (path.map { [$0] } ?? []) where !names.contains(name) {
            names.append(name)
        }
        return ElectronUpdaterFeed(version: version, packageNames: names)
    }

    private static func keyValue(_ content: String) -> (key: String, value: String)? {
        guard let colon = content.firstIndex(of: ":") else {
            return nil
        }
        let key = content[..<colon].trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else {
            return nil
        }
        let rawValue = content[content.index(after: colon)...]
        return (key, scalar(String(rawValue)))
    }

    private static func scalar(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespaces)
        guard let quote = value.first, quote == "\"" || quote == "'" else {
            if let comment = value.range(of: " #") {
                return value[..<comment.lowerBound].trimmingCharacters(in: .whitespaces)
            }
            return value
        }

        var result = ""
        var index = value.index(after: value.startIndex)
        while index < value.endIndex {
            let character = value[index]
            let next = value.index(after: index)
            if quote == "'" {
                if character == "'" {
                    if next < value.endIndex, value[next] == "'" {
                        result.append("'")
                        index = value.index(after: next)
                        continue
                    }
                    return result
                }
            } else if character == "\\" {
                if next < value.endIndex {
                    result.append(value[next])
                    index = value.index(after: next)
                    continue
                }
            } else if character == "\"" {
                return result
            }
            result.append(character)
            index = next
        }
        return result
    }
}
