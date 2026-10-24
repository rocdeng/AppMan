import Foundation

/// `json` 来源的取值路径，例如 `data.version`、`releases[0].url`、
/// `Releases[Platform=MacOS][Architecture=universal].ProductVersion`，可带 `$.` 前缀。
enum UpdateRecipeJSONPath {
    enum Segment: Equatable {
        case key(String)
        case index(Int)
        case filter(field: String, value: String)
    }

    static func parse(_ path: String) throws -> [Segment] {
        let characters = Array(path.trimmingCharacters(in: .whitespaces))
        var position = 0
        if characters.count > 1, characters[0] == "$", characters[1] == "." {
            position = 2
        } else if characters.count > 1, characters[0] == "$", characters[1] == "[" {
            position = 1
        }

        var segments: [Segment] = []
        while true {
            var key = ""
            while position < characters.count, characters[position] != ".", characters[position] != "[" {
                key.append(characters[position])
                position += 1
            }

            var producedSegment = false
            if !key.isEmpty {
                segments.append(.key(key))
                producedSegment = true
            }
            while position < characters.count, characters[position] == "[" {
                guard let close = characters[position...].firstIndex(of: "]") else {
                    throw UpdateRecipeError.invalidPattern(path)
                }
                let content = String(characters[(position + 1)..<close])
                segments.append(try bracketSegment(content, path: path))
                producedSegment = true
                position = close + 1
            }

            guard producedSegment else {
                throw UpdateRecipeError.invalidPattern(path)
            }
            if position >= characters.count {
                return segments
            }
            guard characters[position] == "." else {
                throw UpdateRecipeError.invalidPattern(path)
            }
            position += 1
            if position >= characters.count {
                throw UpdateRecipeError.invalidPattern(path)
            }
        }
    }

    /// 路径指向的值；路径不存在或值为 null 时返回 nil。
    /// 连续的 `[字段=值]` 作用在同一个数组上，取第一个同时满足全部条件的元素。
    static func value(at path: String, in root: Any) throws -> Any? {
        let segments = try parse(path)
        var current = root
        var position = 0
        while position < segments.count {
            switch segments[position] {
            case let .key(key):
                guard let dictionary = current as? [String: Any],
                      let next = dictionary[key] else {
                    return nil
                }
                current = next
                position += 1
            case let .index(index):
                guard let array = current as? [Any],
                      array.indices.contains(index) else {
                    return nil
                }
                current = array[index]
                position += 1
            case .filter:
                var conditions: [(field: String, value: String)] = []
                while position < segments.count, case let .filter(field, value) = segments[position] {
                    conditions.append((field, value))
                    position += 1
                }
                guard let array = current as? [Any],
                      let match = array.first(where: { element in
                          guard let dictionary = element as? [String: Any] else {
                              return false
                          }
                          return conditions.allSatisfy { condition in
                              dictionary[condition.field].flatMap(scalarString) == condition.value
                          }
                      }) else {
                    return nil
                }
                current = match
            }
        }
        return current is NSNull ? nil : current
    }

    /// 字符串或数字（整数不带小数点）的文本形式；布尔、对象、数组、null 返回 nil。
    static func scalarString(_ value: Any) -> String? {
        if let string = value as? String {
            return string
        }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.stringValue
        }
        return nil
    }

    private static func bracketSegment(_ content: String, path: String) throws -> Segment {
        let trimmed = content.trimmingCharacters(in: .whitespaces)
        if let index = Int(trimmed), index >= 0 {
            return .index(index)
        }
        if let separator = trimmed.firstIndex(of: "=") {
            let field = trimmed[..<separator].trimmingCharacters(in: .whitespaces)
            var value = trimmed[trimmed.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2,
               let quote = value.first,
               quote == "\"" || quote == "'",
               value.last == quote {
                value = String(value.dropFirst().dropLast())
            }
            if !field.isEmpty {
                return .filter(field: field, value: value)
            }
        }
        throw UpdateRecipeError.invalidPattern(path)
    }
}
