# Update Recipe v2 规范

本文是 `UpdateRecipe` v2 的权威格式说明，设计动机见 `docs/superpowers/specs/2026-10-11-update-recipe-design-review.md`。Swift 实现在 `Sources/AppManCore/UpdateRecipe*.swift`，Web 服务的 JSON Schema 在 `RecipeWebService/recipe-schema.json`。

## 顶层字段

所有键必须出现，无值写 `null`（便于 LLM 结构化输出）。

| 字段 | 类型 | 说明 |
|---|---|---|
| `schemaVersion` | `2` | 固定值 |
| `id` | string | 通常等于 Bundle ID；用户 Recipe 与内置 Recipe 同 `id` 时按覆盖规则处理 |
| `name` | string | App 名称 |
| `revision` | int ≥ 1 | 内置/生成规则的版本号，修改规则时递增 |
| `baseRevision` | int \| null | 仅用户 Recipe：它派生自内置 Recipe 的哪个 `revision`；内置规则为 `null` |
| `notes` | string \| null | 给人和 LLM 看的来源说明（原 `recipePrompt`），不参与运行 |
| `match` | object | 见下 |
| `installedVersion` | `"shortVersion"` \| `"buildVersion"` \| null | 用 App 的哪个版本字段与最新版本比较，默认 `shortVersion` |
| `source` | object | 见下，必填 |
| `packageURL` | ArchString \| null | 固定安装包地址，优先于 `source` 给出的地址；支持 `{version}` 占位符 |
| `updatePageURL` | string \| null | 手动下载页 |

### `match`

| 字段 | 说明 |
|---|---|
| `bundleIdentifier` | 精确匹配。声明后只比较它，不再比较 `appName` |
| `appName` | 仅当没有 `bundleIdentifier` 时使用，忽略大小写精确匹配 |
| `teamIdentifier` | 可选。声明后，已安装 App 的代码签名 Team ID 必须一致，否则视为不匹配。取代旧的 `officialHost` |

至少要有 `bundleIdentifier` 或 `appName`。

### ArchString

字符串，或按架构取值的对象：

```json
"https://example.com/app.dmg"
{ "arm64": "https://example.com/app-arm64.dmg", "x86_64": "https://example.com/app-x64.dmg" }
```

对象可以带 `default`，当前架构键不存在时使用；都没有则视为未声明。运行时架构由 `PackageTargetArchitecture.current` 决定（Apple Silicon → `arm64`，Intel → `x86_64`）。

## `source`

`type` 取值如下，字段必须齐全，无值写 `null`。

### `githubRelease`

```json
{ "type": "githubRelease", "repo": "owner/name", "tagPattern": null, "asset": null }
```

- 请求 `https://api.github.com/repos/<repo>/releases/latest`（不含预发布）。
- 版本：`tag_name`；`tagPattern` 为 null 时去掉开头的 `v`，否则取正则第 1 捕获组。
- 安装包：`asset` 是用于 `browser_download_url` 的正则（`search` 语义，不隐式锚定）。多个命中时按内置评分（版本号、架构、macOS 版本、`.dmg`）选最优。`asset` 为 null 时在所有 dmg/pkg/zip 资源里按同一评分选。

### `sparkle`

```json
{ "type": "sparkle", "feedURL": "https://example.com/appcast.xml", "asset": null }
```

- 版本：所有 `item` 中 `sparkle:shortVersionString`（缺失则 `sparkle:version`）的最大值。
- 安装包：该 item 内所有 dmg/pkg/zip 地址；`asset` 用于过滤，再按内置评分选。

### `electronUpdater`

```json
{ "type": "electronUpdater", "url": "https://example.com/latest-mac.yml", "asset": null }
```

- 版本：YAML 顶层 `version:`。
- 安装包：`files[].url` 与 `path:`，相对 `url` 所在目录解析；`asset` 过滤，再按内置评分选。

### `json`

```json
{ "type": "json", "url": "https://example.com/latest.json", "version": "data.version", "versionPattern": null, "download": null }
```

- `version`、`download` 是路径：以 `.` 分段，段可以带 `[n]`（数组下标）或 `[字段=值]`（取第一个字段等于该值的元素），可连续多个，例如 `Releases[Platform=MacOS][Architecture=universal].ProductVersion`。路径可以以 `$.` 开头。
- 取到的值必须是字符串或数字。`versionPattern` 非 null 时对值取第 1 捕获组。
- `download` 为 null 表示不由 JSON 提供安装包。
- 路径表达不了的响应使用 `html`。

### `homebrewCask`

```json
{ "type": "homebrewCask", "token": "ollama" }
```

- 请求 `https://formulae.brew.sh/api/cask/<token>.json`。版本取 `version` 中第一个逗号之前的部分；安装包取 `url`；`sha256` 不是 `no_check` 时下载后必须校验。

### `redirect`

```json
{ "type": "redirect", "url": "https://example.com/download/latest", "versionPattern": null }
```

- 解析最终跳转地址；它必须是 dmg/pkg/zip。版本取文件名中的第一个版本号，或 `versionPattern` 的第 1 捕获组。

### `html`

兜底方案，用于 HTML、Markdown 或路径表达不了的 JSON 响应。

```json
{
  "type": "html",
  "checks": [{ "url": "https://example.com/download", "pattern": "App-([0-9.]+)\\.dmg" }],
  "select": "first",
  "download": { "url": null, "pattern": "(https://example\\.com/App-[0-9.]+\\.dmg)" }
}
```

- 每个 `pattern` 必须有版本捕获组 1。依次抓取 `checks`，把所有命中收集起来：`select: "first"` 取第一个命中（按 checks 顺序、文本顺序），`"max"` 取版本最大的。只有页面是版本列表（目录页、版本历史）时才用 `max`。
- `download` 为 null 表示不抓安装包。否则抓取 `url`（null 表示第一个 check 的 URL，支持 `{version}` 占位符），用 `pattern`（捕获组 1 是地址，可以是相对地址）提取全部候选，再按内置评分选最优。
- 同一个 URL 在一次检查中只请求一次。

### `none`

```json
{ "type": "none", "reason": "bundled" }
```

`reason`：`bundled`（随其他 App 更新）、`selfUpdatesOnly`（只能通过 App 自带更新）、`noPublicChannel`（没有可靠公开版本源，用户可以手动填写网址）。

### `heuristic`（仅用户 Recipe）

用户在界面里确认的网址，没有可固化的结构化来源时使用，内置规则和 LLM 生成规则不得使用。

```json
{ "type": "heuristic", "url": "https://example.com/download", "detector": "webPage" }
```

`detector`：`json` / `webPage` / null（null 表示按顺序尝试全部通用检测器，旧版 `self-update-sources.json` 迁移后使用）。

## 加载与覆盖

- 内置目录 `Resources/UpdateRecipes/`，用户目录 `~/Library/Application Support/AppMan/update-recipes/`。
- 单个文件解析失败只跳过该文件，并记录在 `RecipeLoadReport.failures`，不影响其他规则。
- v1 文件（没有 `schemaVersion`）加载时在内存中转换：`checks` → `html`（`select: "max"`），空 `checks` → `none/noPublicChannel`，`linkRegex` 当作 `regex`，`officialHost` 丢弃，`appName` 只在没有 Bundle ID 时保留，`revision` 视为 0。
- 同 `id` 的用户规则覆盖内置规则；但 `baseRevision` 小于内置 `revision`（含所有 v1 文件）时该用户规则已过期，改用内置规则，并记录在 `RecipeLoadReport.staleOverrides`。
- 用户在界面确认更新网址后，AppMan 先检测来源并写入一个用户 Recipe（`baseRevision` 为被覆盖内置规则的 `revision`，没有则 null）。旧的 `self-update-sources.json` 在首次启动时迁移为 `heuristic` 用户 Recipe 后改名为 `self-update-sources.json.migrated`。

## 安全

- 安装前，新包与已安装 App 的 Bundle ID 必须一致；已安装 App 有 Team ID 时，新包 Team ID 必须一致。
- `homebrewCask` 来源的 sha256 在安装前校验。

## 执行器行为补充

- 同一个 Runner 实例内，同一个 URL 只请求一次（失败也缓存）。
- 与当前 Mac 架构冲突的安装包（Apple Silicon 上的 x64、Intel 上的 arm64）会被丢弃：版本仍然报告，`packageURL` 为空，不会装错架构。
- 顶层 `packageURL` 覆盖来源给出的地址；此时 `html.download` 不再抓取，来源给出的 SHA-256 只在最终地址相同时保留。
- `homebrewCask` 的 `version` 为 `latest` 时视为没有可比较的版本；`sha256` 既不是 64 位十六进制也不是 `no_check` 时报 `invalidResponse`。
- `json` 路径里连续的 `[字段=值]` 过滤都作用在同一个数组上（取同时满足的元素）；路径不能先过滤出元素再对结果数组二次过滤。
- Sparkle：版本取所有 item 的最大值；安装包取版本等于该最大值的全部 item（feed 常按架构拆 item）后再按 `asset` 过滤、评分。`sparkle:shortVersionString` 优先于 `sparkle:version`，无论它写成属性还是子元素。
- 缺少当前架构条目的必填 ArchString 报 `unsupportedArchitecture`，界面显示“暂不支持检查”。
- 匿名 GitHub API 每小时 60 次；设置环境变量 `GITHUB_TOKEN` 后，访问 `api.github.com` 会带上它（仅用于开发和 `AppManRecipeProbe`）。
- 安装包探测使用 `GET` + `Range: bytes=0-0`，收到响应头即取消；文件名可来自最终地址或 `Content-Disposition`。
