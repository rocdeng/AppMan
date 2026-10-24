import Foundation

/// 所有检查路径共用的 Recipe 匹配器。
enum UpdateRecipeMatcher {
    /// 声明了 Bundle ID 的规则优先于只声明名称的规则；同级按传入顺序（用户规则在前）。
    static func bestRecipe(
        for app: AppRecord,
        in recipes: [UpdateRecipe],
        signatureReader: any CodeSignatureReading = SecurityCodeSignatureReader()
    ) -> UpdateRecipe? {
        var installedTeamIdentifier: String??
        func teamIdentifier() -> String? {
            if let installedTeamIdentifier {
                return installedTeamIdentifier
            }
            let value = signatureReader.teamIdentifier(at: app.path)
            installedTeamIdentifier = .some(value)
            return value
        }

        let matching = recipes.filter { matches($0.match, app: app, installedTeamIdentifier: teamIdentifier) }
        return matching.first { $0.match.bundleIdentifier != nil } ?? matching.first
    }

    private static func matches(
        _ match: UpdateRecipe.Match,
        app: AppRecord,
        installedTeamIdentifier: () -> String?
    ) -> Bool {
        if let bundleIdentifier = match.bundleIdentifier {
            guard bundleIdentifier == app.bundleIdentifier else {
                return false
            }
        } else if let appName = match.appName {
            guard appName.localizedCaseInsensitiveCompare(app.name) == .orderedSame else {
                return false
            }
        } else {
            return false
        }

        if let teamIdentifier = match.teamIdentifier {
            return installedTeamIdentifier() == teamIdentifier
        }
        return true
    }
}
