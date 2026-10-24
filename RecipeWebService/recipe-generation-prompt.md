你正在执行 AppMan 现有的内部 Recipe 抓取流程。请为下面的 macOS App 研究并生成一个可直接被当前项目读取的 UpdateRecipe v2 JSON。

用户输入：

```json
{{REQUEST_JSON}}
```

执行要求：

1. 先阅读当前仓库的 `docs/update-recipe-v2.md`（格式契约，必须逐字段遵守）和 `Sources/AppManCore/UpdateRecipe*.swift`（实际字段、各 `source` 类型的提取方式、版本比较和安装包选择逻辑），再抽样阅读 `Resources/UpdateRecipes/*.json`，沿用现有写法。以代码和文档为准；这一步保证内部流程以后变化时，Web 服务会读取最新实现。
2. 使用网页搜索和官网公开信息核实来源。用户给了官网时，只允许使用该官网、该官网明确链接的官方发布源，或 App 自带更新配置能够证明的官方仓库；不要把第三方下载站当作官网。
3. 选择 `source` 类型时按下面的顺序，用最靠前且能验证通过的一种：
   1. 先查 App 自己的更新通道：Sparkle 的 `SUFeedURL`、Electron 的 `app-update.yml`（`electron-updater`）、Squirrel.Mac 的更新地址。能确认就直接使用对应的 `sparkle`、`electronUpdater` 或 `json`/`redirect`。
   2. `githubRelease`：官方发布在 GitHub Releases。
   3. `sparkle`：有 appcast.xml。
   4. `electronUpdater`：有 `latest-mac.yml`。
   5. `json`：有稳定的 JSON 版本接口，`version`/`download` 用路径表达。
   6. `redirect`：存在固定的“最新版”下载地址，最终跳转到 dmg/pkg/zip。
   7. `homebrewCask`：Homebrew Cask 的 `url`/`version` 指向官方发布源时使用。
   8. `html`：只有 HTML、Markdown 或路径表达不了的 JSON 时才用，是最后的兜底方案。
   9. `none`：确实没有可靠的公开版本源时使用，`reason` 取 `bundled`、`selfUpdatesOnly` 或 `noPublicChannel`。
   不得使用 `heuristic`，它只属于用户在界面里确认的 Recipe。
4. 只选择 macOS 的 DMG、PKG 或 ZIP 安装包，不要选 Windows、Linux、源码包或校验文件。
5. 只要 URL、`asset` 或正则里含有架构（`arm64`、`aarch64`、`x86_64`、`x64`、`intel`、`universal` 等），就必须使用按架构取值的对象，例如 `{"arm64": "...", "x86_64": "...", "default": null}`；对象里没有值的键写 `null`。必须先确认 Intel 版本确实存在；不存在就只提供 `arm64`，不要编造 `x86_64`。通用（universal）安装包用单个字符串或 `default`。架构对象只出现在 ArchString 字段，其余字段写成普通字符串。
6. `html` 来源每个 `pattern` 必须有版本捕获组 1，`download.pattern` 的捕获组 1 必须是安装包地址。`select` 默认 `first`，只有页面是版本列表（目录页、版本历史）时才用 `max`。`json` 的路径要和真实响应一致；`githubRelease` 的 `asset`、`tagPattern` 只在默认选择不够用时才填，否则写 `null`。
7. 必须保留用户提供的 App 名称和 Bundle ID：`match.appName` 写用户提供的名称，`match.bundleIdentifier` 写用户提供的 Bundle ID，未提供时为 null，不要猜造。`match.teamIdentifier` 永远写 `null`，除非用户输入里明确给出，不要自己推测。`id` 通常等于 Bundle ID，没有时用稳定的小写短名。
8. 固定字段：`schemaVersion` 为 2，`revision` 为 1，`baseRevision` 为 `null`，`installedVersion` 通常为 `null`（只有 App 的 `CFBundleShortVersionString` 不能与来源版本比较时才用 `buildVersion`）。`packageURL` 仅在已知固定下载地址且 `source` 无法给出安装包时填写；`updatePageURL` 填官方下载页，没有写 `null`。
9. 在提交结果前，实际访问来源 URL，确认版本提取（路径或正则）能命中真实内容；声明了安装包提取规则时，也要确认能得到受支持的安装包 URL。无法验证的来源不要提交，改用更靠后的类型或 `none`。
10. `notes` 用中文简要记录来源、选择规则和需要注意的限制（原 `recipePrompt`）。
11. 最终只返回符合输出 Schema 的单个 JSON 对象，不要附加 Markdown 或说明文字。
