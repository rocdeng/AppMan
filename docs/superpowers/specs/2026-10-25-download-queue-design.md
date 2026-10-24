# AppMan 下载队列设计

## 目标

用户可以连续点击多个应用的「更新」，AppMan 按点击顺序串行下载并安装。下载浮层置顶显示当前进度与队列位置（如 `1/3`），但不拦截鼠标点击，列表仍可继续排队。

## 行为定义

| 场景 | 行为 |
|---|---|
| 空闲时点击更新 | 创建新批次，`total = 1`，立即开始，显示 `1/1` |
| 下载中点击其他应用 | 追加到队列，`total += 1`，当前任务不受影响，显示 `1/N` |
| 点击已在队列或正在更新的应用 | 忽略，不重复入队 |
| 扫描、检查更新、卸载进行中点击更新 | 忽略（保持现有互斥） |
| 当前任务结束 | 自动开始下一项，`position` 加一 |
| 队列全部结束 | 浮层消失；若存在失败项，弹出汇总 |
| 某项失败 | 不中断队列，不逐项弹窗；记录应用名与原因，继续下一项 |
| 按 Esc 或取消 | 取消当前任务并清空剩余队列，重置计数 |
| 「更新所有」 | 复用同一队列，按列表顺序入队，显示 `1/N` |

### 失败判定

- `updateApp` 返回 `false` 且设置了 `errorMessage` 或 `downloadFailurePrompt` → 记为失败。
- 需要手动打开官网/商店的更新（返回 `false` 但无错误）→ 记为「已打开网页」，不算失败。
- 批次结束后汇总文案示例：`2 个应用未能完成更新：A（下载失败：…）、B（Homebrew 不可用）`。

### 取消语义

- 当前下载任务通过 Task 取消传播到 URLSession，已下载分片保留，重新点击可从断点续传。
- 剩余队列直接清空，不询问（用户已确认）。
- Homebrew 更新通过独立进程执行，取消在下一个检查点生效；界面立即退出忙碌状态。

## 状态模型

```swift
private struct PendingUpdate {
    let app: AppRecord
    let openURL: @MainActor (URL) -> Void
}

private var pendingUpdates: [PendingUpdate]
private var activeUpdateApp: AppRecord?
private var updateWorkerTask: Task<Void, Never>?
private var updateBatchCompleted: Int
private var updateBatchTotal: Int
private var updateFailures: [String]

@Published private(set) var updateQueueSummary: UpdateQueueSummary?

struct UpdateQueueSummary: Equatable, Sendable {
    let position: Int
    let total: Int
}
```

计数规则：

- 入队时若 worker 空闲且队列为空，重置 `completed = 0`、`total = 0`、`failures = []`。
- 每次入队 `total += 1`。
- 任务开始时 `position = completed + 1`，发布 `UpdateQueueSummary`。
- 任务结束（成功、失败或手动打开）`completed += 1`。
- 队列清空后清空 summary 与计数。

## 执行流程

1. `update(_:openURL:)`：校验互斥 → 去重 → 入队 → 启动 worker（若未运行）→ 立即返回。
2. worker 循环取出队首，设置 `activeUpdateApp` 与 summary。
3. 清空上一项的 `errorMessage` / `downloadFailurePrompt`，调用 `updateApp`。
4. 判定结果；失败时把「应用名（原因）」写入 `updateFailures` 并抑制弹窗。
5. 队列为空后：若本批次包含 Homebrew 更新，统一刷新状态；若有失败，设置汇总 `errorMessage`；清空 summary 与批次计数。

`updateAll` 不再自行循环，改为把可更新应用依次入队。

## UI 改动

| 项目 | 现状 | 新行为 |
|---|---|---|
| 遮罩 | 全屏 `Color.black.opacity(0.08)` | 移除全屏遮罩，只保留中央卡片（材质 + 阴影），保持置顶 |
| 点击 | 浮层拦截全部点击 | 浮层 `.allowsHitTesting(false)`，列表与工具栏照常接收点击 |
| 计数 | 无 | 卡片顶部显示 `1/3`（等宽数字），单任务显示 `1/1` |
| 进度文案 | `updateProgressText` | 保持不变；计数作为独立一行/角标 |
| Esc 取消 | `EscapeKeyCatcher` | 保留；点击穿透不影响键盘事件 |
| 工具栏 | `isBusy` 禁用 | 保持；下载期间扫描/检查/卸载仍禁用 |
| 列表行更新按钮 | 点击后 ViewModel guard 忽略 | 下载期间可点击并入队 |

## 测试

| 测试 | 断言 |
|---|---|
| 连续入队 | 按点击顺序串行执行；summary 依次为 `1/2`、`2/2` |
| 重复入队 | 同一路径只执行一次 |
| 失败继续 | 第 1 项失败后仍执行第 2 项；结束时汇总包含失败应用 |
| 手动打开 | 打开官网不算失败，队列继续 |
| 取消 | 当前任务取消、队列清空、summary 与批次计数重置 |
| 更新所有 | 多个可更新应用依次入队，显示 `1/N` |

测试通过注入 `downloadData` / `homebrewUpdater` 与临时缓存完成，不依赖真实网络。

## 不做的事

- 不支持拖拽调整队列顺序。
- 不支持并发下载多个安装包（保持串行，避免带宽与安装冲突）。
- 不改变下载引擎、安装流程和更新检查逻辑。
- 不持久化队列，App 退出后队列丢失。
