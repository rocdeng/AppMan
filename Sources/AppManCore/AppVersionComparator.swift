import Foundation

public enum AppVersionComparator {
    public static func isLatestVersion(_ latestVersion: String, newerThan installedVersion: String?) -> Bool {
        guard let installedVersion, !installedVersion.isEmpty else {
            return true
        }

        return normalized(latestVersion).compare(normalized(installedVersion), options: .numeric) == .orderedDescending
    }

    private static func normalized(_ version: String) -> String {
        let withoutBuild = version.split(separator: "(", maxSplits: 1, omittingEmptySubsequences: false)[0]
        return withoutBuild.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
