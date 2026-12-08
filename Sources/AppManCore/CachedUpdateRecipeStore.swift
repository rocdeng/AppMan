import Foundation

/// 同一进程内只读取一次磁盘 Recipe；写入用户 Recipe 后失效。
/// 一轮检查里每个 App 都会匹配 Recipe，不缓存会让 81 个文件被反复解析。
public final class CachedUpdateRecipeStore: UpdateRecipeStoring, @unchecked Sendable {
    private let base: any UpdateRecipeStoring
    private let lock = NSLock()
    private var cachedReport: RecipeLoadReport?

    public init(base: any UpdateRecipeStoring = MergedUpdateRecipeStore()) {
        self.base = base
    }

    public func loadReport() throws -> RecipeLoadReport {
        lock.lock()
        defer { lock.unlock() }

        if let cachedReport {
            return cachedReport
        }
        let report = try base.loadReport()
        cachedReport = report
        return report
    }

    public func saveUserRecipe(_ recipe: UpdateRecipe) throws {
        try base.saveUserRecipe(recipe)
        invalidate()
    }

    public func archiveStaleOverrides(_ report: RecipeLoadReport) throws {
        defer { invalidate() }
        try base.archiveStaleOverrides(report)
    }

    public func invalidate() {
        lock.lock()
        cachedReport = nil
        lock.unlock()
    }
}
