# 更新检查与 Recipe 设计评审

日期：2026-10-11
状态：已按本文实现 Recipe v2（格式见 `docs/update-recipe-v2.md`）。下文"现状"与"问题清单"描述的是改造前的状态；未实现部分：Cask 兜底数据源作为独立检查层、读取 App 内 `app-update.yml`、CDN 增量分发与签名

## 结论

现有方案能用，对"手动安装 App"的覆盖也够实用；但它不是最佳设计。核心问题是 Recipe 只表达了"抓 URL + 正则"这一种能力，代码里已有的结构化检测器（GitHub Release、Sparkle、JSON API）在 Recipe 路径上没被复用，结果 81 个 Recipe 都在用正则重写同一类逻辑。另外，匹配规则、架构选择、用户数据持久化、安装包可信度这几处有确定的缺陷。

建议：升级到 Recipe v2，用"带类型的 source"取代"正则 checks"；统一匹配器和持久化；安装前增加签名团队校验；Homebrew Cask API 作为兜底数据源。可以分阶段迁移，v1 JSON 可自动转换。

## 现状

```mermaid
flowchart TD
    A[扫描 App] --> B[InstallSourceResolver]
    B -->|Homebrew 证据| H[HomebrewCaskUpdateChecker<br/>brew outdated]
    B -->|_MASReceipt| M[MacAppStoreUpdateChecker]
    B -->|SUFeedURL| S[SparkleAppcastUpdateChecker]
    B -->|无证据 → manual| SH[SelfHostedUpdateChecker]
    S -->|bundleId 或 appName 命中 Recipe 且 checks 非空| R[UpdateRecipeRunner]
    S -->|否则| SF[解析 appcast]
    SH -->|UpdateRecipeMatcher 命中| R
    SH -->|self-update-sources.json 有记录| D[启发式检测器链<br/>GitHub/Sparkle/JSON/Redirect/HTML]
    SH -->|否则| G[Google/TinyFish 搜索官网 → 待用户确认]
    G -->|用户确认| U[写入 self-update-sources.json]
```

| 组件 | 位置 | 作用 |
|---|---|---|
| Recipe 模型 | `Sources/AppManCore/UpdateRecipe.swift` `UpdateRecipe` | `match` + `checks[{url, extract{regex}}]` + `download{url/sourceURL/template + regex}` |
| 存储 | `FileUpdateRecipeStore` | 内置 `Resources/UpdateRecipes/*.json` + 用户目录 `update-recipes/`，按 `id` 用户覆盖内置 |
| 执行 | `UpdateRecipeRunner.latestRelease` | 逐个 fetch，正则提取全部版本取最大值；下载地址走显式规则或 `PackageURLParser` 猜测 |
| 用户确认的更新地址 | `SelfUpdateSourceStore` → `self-update-sources.json` | 只存一个 URL，每次检查都重新跑启发式检测器链 |
| 生成 | `RecipeWebService/`（Codex CLI + prompt） | LLM 研究官网后输出 v1 JSON |

内置 Recipe 统计（2026-10-11，81 个文件）：

| 指标 | 数量 |
|---|---|
| `checks` 为空（仅作"已知但不可检查"标记） | 19 |
| 有 checks 的 Recipe 中，check 指向 GitHub | 22 |
| check 指向 appcast XML / electron-updater yml | 7 / 3 |
| `download.sourceURL` 与 check URL 相同（同一页面抓两次） | 47 |
| Recipe 中硬编码 `arm64` | 22 |
| 使用 `linkRegex` | 6（代码中与 `regex` 行为完全相同） |
| 有 checks 的 63 个 Recipe 中，Homebrew 官方 cask 数据里能找到对应 App | 49 |

## 问题清单

### P0：会产生错误结果或安全风险

1. **单个用户 Recipe 损坏导致所有 Recipe 检查失败。** `FileUpdateRecipeStore.loadRecipes` 在循环里 `try JSONDecoder().decode`，任何一个文件解码失败都会抛错到 `load()`；`SelfHostedUpdateChecker.checkUpdates` 开头调用 `recipeStore.load()`，整批 manual App 一起失败。RecipeWebService 会往用户目录写文件，这个风险是实际存在的。

2. **两套匹配逻辑不一致。** `SelfHostedUpdateChecker` 用 `UpdateRecipeMatcher`（bundleId、appName 都声明时要求同时匹配）；`SparkleAppcastUpdateChecker.checkUpdate` 自己写了 `bundleIdentifier == || appName ==`，只要名字相同就命中。名字相似或同名的 App 会套错 Recipe（DoubaoWork / Doubao 类问题的同源风险）。另外 `officialHost` 只在传入 `officialURL` 时生效，而第一次匹配不传，所以 72 个声明了 `officialHost` 的 Recipe 中这个字段基本不起约束作用，语义也不清楚。

3. **架构硬编码。** 22 个 Recipe 把 `arm64` 写在正则或 URL 里（如 `kiro.json`、`vscode.json` 的 `darwin-arm64`、`baidunetdisk.json` 的 `_arm64.dmg`），而仓库里有 `Scripts/build_app_bundle_intel.sh`。Intel 构建会拿到 arm64 包，或者因为版本正则只匹配 arm64 路径而出现漏报。`sourceURLTemplate` 只支持 `{version}`，没有 `{arch}`。

4. **安装包可信度只校验 bundle ID。** `DownloadedAppInstaller` 只比对 `CFBundleIdentifier`。下载地址来自对 HTML 跑正则或启发式猜测，页面被篡改、命中镜像站或 CDN 劫持时，任何人都能造一个相同 bundle ID 的包。应该比对已安装 App 与新包的代码签名 Team ID（`SecStaticCodeCreateWithPath` + `kSecCodeInfoTeamIdentifier`），这个校验不依赖 Recipe，所有 App 都能用。

### P1：维护成本和正确性

5. **Recipe 没有复用已有的结构化检测器。** `GitHubReleaseUpdateDetector`、`SparkleFeedUpdateDetector`、`JSONAPIUpdateDetector` 已经存在，但 Recipe 仍然对 GitHub API 的 JSON 跑 `"tag_name"\s*:\s*"v?(...)"` 正则（22 个），对 appcast 跑正则（7 个），对 JSON API 跑正则（`claude.json`）。每个 Recipe 都在重复写架构选择、预发布过滤、asset 挑选，LLM 生成时也最容易在这里出错。

6. **"所有匹配取最大值"容易被噪声干扰。** `latestRelease` 合并所有 check 的所有匹配后取 `max`。页面上的历史版本、其他平台版本、脚本资源号都会参与比较（`wechat.json`、`baidunetdisk.json` 的 recipePrompt 里专门写了这类规避说明）。而且这里用的是 `String.compare(.numeric)`，`AppVersionComparator` 用的是去掉括号 build 后再比较，两处规则不一致。

7. **空 `checks` 被当成语义标记。** 19 个 Recipe 用 `checks: []` 表示"随主程序更新 / 无公开渠道"，运行时会走到 `needsManualUpdateURL`，与"规则失效"无法区分。

8. **用户确认的地址没有固化。** `SelfUpdateSourceStore` 只存 URL，每次检查都重新跑 5 个检测器，检测器的结果不稳定（`GenericWebPageUpdateDetector` 会抓页面上最大的版本号）。它和用户 Recipe 是两套持久化机制，做的是同一件事："这个 App 去哪查更新"。

9. **用户覆盖会让内置更新失效。** 用户 Recipe 按 `id` 整体覆盖内置 Recipe，之后内置 Recipe 修复了也看不到，而且没有提示。

10. **重复请求与限流。** 47 个 Recipe 的下载规则会把同一页面再 fetch 一次。未认证的 GitHub API 限额是每 IP 每小时 60 次，22 个 GitHub Recipe，加上手动刷新和验证，很容易触发限流。`SparkleAppcastUpdateChecker` 每个 App 都会重新 `recipeStore.load()`，相当于每个 App 读一遍 81 个文件。

### P2：小问题

- 没有 `schemaVersion`，后续演进只能靠可选字段堆叠。
- 验证用 `HEAD`，部分 CDN 不支持（`baidunetdisk.json` 已记录 405）。改用 `GET` + `Range: bytes=0-0` 更可靠。
- `linkRegex` 枚举值没有对应行为，属于死字段。
- `Scripts/recipe_probe.py` 关闭了 TLS 校验，而且用 Python 重新实现了一遍 Runner，两边会逐渐不一致。

## 备选方案对比

| 方案 | 维护成本 | 覆盖 | 准确性 | 适用 |
|---|---|---|---|---|
| A. 维持现状（正则 Recipe） | 高：每个 App 手写正则 | 任意网页 | 依赖正则质量 | — |
| B. Recipe v2：带类型的 source | 低：多数 App 只需 repo / feed / token | 同 A | 结构化解析，版本和 asset 规则统一 | 主方案 |
| C. 以 Homebrew Cask API 为数据源（`formulae.brew.sh/api/cask.json`，包含 version、url、sha256） | 极低：社区维护 | 实测 63 个中约 49 个 | 有滞后；版本格式可能是 `1.2,build`；`auto_updates` 类 cask 的版本可能落后 | B 的兜底和交叉校验 |
| D. 直接读 App 自带的更新元数据（Sparkle `SUFeedURL`、electron-updater 的 `app-update.yml`、Squirrel） | 零配置 | Electron/Sparkle 类 App | 与 App 自更新同源，最准确 | 扩展 `InstallSourceResolver` |
| E. 外部服务（Latest、MacUpdater 类） | 无 | 广 | 依赖第三方 | 不推荐：闭源、存在隐私与可用性风险 |

推荐 **B + D + C 分层**：先读 App 自带元数据（D），其次用 Recipe（B），最后用 Cask API（C），搜索官网让用户确认放在最后。

## 推荐设计：Recipe v2

### 模型

```json
{
  "schemaVersion": 2,
  "id": "com.electron.ollama",
  "revision": 3,
  "match": {
    "bundleIdentifier": "com.electron.ollama",
    "teamIdentifier": "XXXXXXXXXX"
  },
  "installedVersion": "shortVersion",
  "source": {
    "type": "githubRelease",
    "repo": "ollama/ollama",
    "asset": "Ollama-darwin\\.zip$",
    "prerelease": false
  },
  "updatePageURL": "https://ollama.com/download/mac",
  "notes": "原 recipePrompt，仅供人和 LLM 阅读"
}
```

`source.type` 取值：

| type | 必填字段 | 说明 |
|---|---|---|
| `githubRelease` | `repo`、`asset`（可按架构分别给） | 走 `GitHubReleaseUpdateDetector`；支持 token 或 ETag 条件请求，缓解限流 |
| `sparkle` | `feedURL` | 复用 `SparkleReleaseParser`；可选按 `sparkle:channel` 过滤 |
| `electronUpdater` | `url`（`latest-mac.yml`） | 解析 `version`、`files[].url`，按 `arm64` / `x64` 选择 |
| `json` | `url`、`version`（JSONPath）、`download`（JSONPath） | 例如 Claude：`$.currentRelease`、`$.releases[0].updateTo.url` |
| `homebrewCask` | `token` | 从 Cask API 取版本和下载地址，同时拿到 sha256 |
| `redirect` | `url` | 读最终跳转地址的文件名提取版本，复用 `RedirectDownloadUpdateDetector` |
| `html` | `url`、`version`（正则，要求恰好一个捕获组）、`download`（正则，可选） | 兜底；版本取第一个匹配而不是全局最大值，减少噪声 |
| `none` | `reason`（`bundled` / `noPublicChannel` / `selfUpdatesOnly`） | 取代空 `checks`，UI 显示明确原因 |

架构：字符串字段支持 `{arch}` 占位符，或者使用 `"arch": {"arm64": {...}, "x86_64": {...}}` 分支覆盖；运行时由 `PackageTargetArchitecture.current` 选择。

### 匹配

- 只保留一个 `UpdateRecipeMatcher`，Sparkle 和 SelfHosted 都调用它。
- 优先按 `bundleIdentifier` 精确匹配。App 没有 bundle ID 时才用 `appName`。
- `teamIdentifier` 可选；声明了就必须与已安装 App 的签名一致，不一致时视为不匹配。它取代语义含糊的 `officialHost`。

### 持久化统一

- 用户在 UI 确认官网后，先跑一次检测器链，把命中的检测器和参数固化成一个用户 Recipe（如 `{type: githubRelease, repo: ...}`），写入用户目录，`origin: "user"`。`self-update-sources.json` 迁移后删除。
- 内置与用户同 `id` 冲突时：如果用户 Recipe 是由旧的内置 Recipe 派生的（记录 `baseRevision`），而内置 `revision` 已经更新，UI 提示"内置规则已更新"，由用户选择保留哪个。
- 加载时逐个文件容错：坏文件跳过并在 UI 的 Recipe 校验里报告，不影响其他 Recipe。

### 执行

- 同一轮检查内按 URL 缓存响应，check 与 download 共用一次 fetch。
- 版本比较统一使用 `AppVersionComparator`。
- 安装前校验：bundle ID 一致，并且 Team ID 与已安装 App 一致（P0-4）；`homebrewCask` 类型额外校验 sha256。

### 分发

- 内置 Recipe 继续随 App 打包，作为离线基线。
- RecipeWebService / CDN 发布 `index.json`（id → revision、sha256），客户端增量拉取。签名可以用 minisign / Ed25519，防止 CDN 被篡改后推送恶意下载地址。

## 迁移步骤

| 阶段 | 内容 | 风险 |
|---|---|---|
| 1 | 修复 P0：加载容错、统一匹配器、Team ID 校验 | 低；不改 JSON 格式 |
| 2 | 引入 v2 模型和 `source` 类型；Store 同时读取 v1/v2，v1 在内存中转换为 `html` 类型 | 中；需要逐个回归 |
| 3 | 脚本批量把 v1 转成 v2：GitHub API URL → `githubRelease`，`.xml` → `sparkle`，`latest-mac.yml` → `electronUpdater`，空 checks → `none`；其余保留为 `html` | 低；用 Swift 版 probe 对比新旧结果 |
| 4 | `self-update-sources.json` 迁移为用户 Recipe；删除 `SelfUpdateSourceStore` | 中；需要迁移已有用户数据 |
| 5 | 更新 `recipe-schema.json` 和 `recipe-generation-prompt.md`，要求 LLM 优先输出结构化 type；`recipe_probe.py` 改为调用 Swift CLI，删除 Python 版 Runner | 低 |
| 6 | 接入 Cask API 兜底，以及读取 App 内 `app-update.yml` | 中；需处理 Cask 版本格式 |

## 不建议的方向

- 全部改用 Homebrew Cask：约 14 个 App 在 cask 里找不到（如 DoubaoWork、v2rayN、Synergy、Pencil），国内软件覆盖差，而且 cask 有更新滞后。
- 用 LLM 在运行时实时判断版本：成本高、结果不确定、离线不可用。LLM 只应该用在生成 Recipe 的阶段。
- 引入 SQLite 做客户端存储：Recipe 数量只有百级，JSON 文件足够；RecipeWebService 那边的 SQLite 只做索引。
