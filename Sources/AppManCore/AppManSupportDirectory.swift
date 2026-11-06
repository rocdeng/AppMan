import Foundation

enum AppManSupportDirectory {
    /// 测试通过该环境变量把数据目录指向临时目录，避免读写用户真实数据。
    static let overrideEnvironmentKey = "APPMAN_SUPPORT_DIRECTORY"

    static func url() -> URL {
        if let override = ProcessInfo.processInfo.environment[overrideEnvironmentKey],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let baseURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? FileManager.default.homeDirectoryForCurrentUser
        return baseURL.appendingPathComponent("AppMan", isDirectory: true)
    }
}
