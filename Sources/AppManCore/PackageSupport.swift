import Foundation

public enum PackageTargetArchitecture: Equatable, Hashable, Sendable {
    case appleSilicon
    case intel

    public static var current: PackageTargetArchitecture {
        #if arch(arm64)
        return .appleSilicon
        #else
        return .intel
        #endif
    }

    public init?(recipeKey: String) {
        switch recipeKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "arm64":
            self = .appleSilicon
        case "x86_64":
            self = .intel
        default:
            return nil
        }
    }

    func score(packageName: String) -> Int {
        switch self {
        case .appleSilicon:
            if containsAny(["arm64", "aarch64", "apple-silicon", "applesilicon", "universal"], in: packageName) {
                return 40
            }
            if containsAny(["x64", "x86_64", "amd64", "intel", "macos-64", "darwin-64"], in: packageName) {
                return -30
            }
        case .intel:
            if containsAny(["x64", "x86_64", "amd64", "intel", "macos-64", "darwin-64"], in: packageName) {
                return 40
            }
            if containsAny(["arm64", "aarch64", "apple-silicon", "applesilicon"], in: packageName) {
                return -30
            }
            if packageName.contains("universal") {
                return 10
            }
        }
        return 0
    }

    private func containsAny(_ keywords: [String], in value: String) -> Bool {
        keywords.contains { value.contains($0) }
    }
}


enum PackageURLParser {
    static func bestPackageURL(in text: String, baseURL: URL, latestVersion: String? = nil) -> URL? {
        let patterns = [
            #"https?://[^\s"'<>]+?\.(?:dmg|pkg|zip)(?:\?[^\s"'<>]*)?"#,
            #"href\s*=\s*["']([^"']+?\.(?:dmg|pkg|zip)(?:\?[^"']*)?)["']"#,
        ]
        let latestVersion = latestVersion?.lowercased()
        var candidates: [URL] = []

        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                continue
            }

            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            for match in regex.matches(in: text, range: range) {
                let captureIndex = match.numberOfRanges > 1 ? 1 : 0
                guard let urlRange = Range(match.range(at: captureIndex), in: text) else {
                    continue
                }

                let rawValue = String(text[urlRange])
                    .replacingOccurrences(of: "&amp;", with: "&")
                guard let url = URL(string: rawValue, relativeTo: baseURL)?.absoluteURL else {
                    continue
                }
                candidates.append(url)
            }
        }

        guard !candidates.isEmpty else {
            return nil
        }

        if let latestVersion,
           let versionedCandidate = candidates.first(where: {
               $0.lastPathComponent.lowercased().contains(latestVersion)
           }) {
            return versionedCandidate
        }

        return candidates.first
    }

    static func isPackageURL(_ url: URL) -> Bool {
        ["dmg", "pkg", "zip"].contains(url.pathExtension.lowercased())
    }
}

extension String {
    func removingVersionPrefix() -> String {
        replacingOccurrences(of: #"(?i)^v"#, with: "", options: .regularExpression)
    }

    func removingPackageExtension() -> String {
        replacingOccurrences(
            of: #"(?i)\.(?:dmg|pkg|zip)$"#,
            with: "",
            options: .regularExpression
        )
    }
}
