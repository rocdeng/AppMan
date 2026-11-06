import Foundation

/// 设置页「关于」卡片显示的版本信息，来自 App 的 Info.plist。
struct AppVersionInfo: Equatable {
    let name: String
    let version: String
    let build: String?
    let copyright: String?

    init(infoDictionary: [String: Any]?) {
        let info = infoDictionary ?? [:]
        name = (info["CFBundleDisplayName"] as? String)
            ?? (info["CFBundleName"] as? String)
            ?? "AppMan"
        version = (info["CFBundleShortVersionString"] as? String) ?? "未知"
        build = info["CFBundleVersion"] as? String
        copyright = info["NSHumanReadableCopyright"] as? String
    }

    static var current: AppVersionInfo {
        AppVersionInfo(infoDictionary: Bundle.main.infoDictionary)
    }

    /// 例如「版本 1.0.19（20261106131415）」；通过 swift run 启动时没有 Info.plist，显示「未知」。
    var versionText: String {
        guard let build, !build.isEmpty, build != version else {
            return "版本 \(version)"
        }
        return "版本 \(version)（\(build)）"
    }
}
