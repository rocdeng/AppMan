import Foundation

/// 把 AppMan 数据目录指向临时目录，避免未显式注入存储路径的测试
/// 读写用户真实的 Application Support 数据。
enum IsolatedSupportDirectory {
    static let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("AppManTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)

    static let install: Void = {
        setenv("APPMAN_SUPPORT_DIRECTORY", directory.path, 1)
    }()
}
