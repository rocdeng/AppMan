import Foundation

/// 所有来源共用的安装包挑选逻辑。
enum UpdateRecipePackageSelector {
    private static let macKeywords = ["macos", "darwin", "osx", "mac", "arm64", "aarch64", "universal"]
    private static let blockedKeywords = ["windows", "win32", "win64", "linux", "android", "x86_64-pc-windows"]

    /// 在候选里挑出最优安装包。
    ///
    /// 文件名与目标架构冲突的候选（Apple Silicon 上的 x64 包、Intel 上的 arm64 包）会被直接丢弃，
    /// 即使它是唯一候选也不返回：装一个跑不起来的包比"只报告版本"更糟。
    /// 评分相同时保留靠前的候选。
    static func bestCandidate(
        in candidates: [URL],
        latestVersion: String,
        architecture: PackageTargetArchitecture
    ) -> URL? {
        let versionForms = Self.versionForms(for: latestVersion)
        var best: (url: URL, score: Int)?

        for candidate in candidates {
            let name = candidate.lastPathComponent.lowercased()
            let architectureScore = architecture.score(packageName: name)
            if architectureScore < 0 {
                continue
            }

            var score = architectureScore
            if versionForms.contains(where: { name.contains($0) }) {
                score += 20
            }
            if macKeywords.contains(where: { name.contains($0) }) {
                score += 10
            }
            if blockedKeywords.contains(where: { name.contains($0) }) {
                score -= 100
            }
            score += operatingSystemCompatibilityScore(packageName: name)
            if candidate.pathExtension.lowercased() == "dmg" {
                score += 2
            }

            if best == nil || score > best!.score {
                best = (candidate, score)
            }
        }

        return best?.url
    }

    private static func versionForms(for version: String) -> [String] {
        guard !version.isEmpty else {
            return []
        }
        return [
            version,
            version.replacingOccurrences(of: ".", with: "_"),
            version.replacingOccurrences(of: ".", with: ""),
        ].map { $0.lowercased() }
    }

    private static func operatingSystemCompatibilityScore(packageName: String) -> Int {
        // `macos-64` 是架构标记，不是 macOS 64。
        let packageName = packageName.replacingOccurrences(of: #"macos[_-]?64"#, with: "", options: .regularExpression)
        guard let regex = try? NSRegularExpression(pattern: #"macos(?:x)?[_-]?(\d+)(?:[_-](\d+))?"#),
              let match = regex.firstMatch(
                in: packageName,
                range: NSRange(packageName.startIndex..<packageName.endIndex, in: packageName)
              ),
              let minimumRange = Range(match.range(at: 1), in: packageName),
              let minimumVersion = Int(packageName[minimumRange]) else {
            return 0
        }

        let parsedMaximumVersion = Range(match.range(at: 2), in: packageName)
            .flatMap { Int(packageName[$0]) }
        let maximumVersion = max(minimumVersion, parsedMaximumVersion ?? minimumVersion)
        let currentVersion = ProcessInfo.processInfo.operatingSystemVersion.majorVersion

        if (minimumVersion...maximumVersion).contains(currentVersion) {
            return 12
        }
        if minimumVersion > currentVersion {
            return -12
        }
        return max(1, 8 - (currentVersion - maximumVersion))
    }
}
