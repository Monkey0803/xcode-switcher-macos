# Xcode Switcher for macOS

一个原生 macOS 应用，用于发现、诊断和切换本机安装的 Xcode，并为不同项目固定对应的开发环境。

当前版本：`2.3.1`（仅支持 Apple Silicon，最低支持 macOS 15.0）。`v2.3.0` 为上一个公开稳定版本。

## 下载与安装

> **预编译产物是 ad-hoc 签名、未经 Apple 公证**，因此从 GitHub Releases 下载后首次启动会被 Gatekeeper 拦截。这是刻意的取舍（见[正式发布](#正式发布非-app-store)），不是打包失误。

三条路径，按推荐顺序：

**1. Homebrew（推荐，只需多一条 `brew trust`）**

```bash
brew tap Monkey0803/xcode-switcher
brew trust Monkey0803/xcode-switcher   # Homebrew 6 起拒绝加载未信任的第三方 tap
brew install --cask xcode-switcher
```

细节与从源码构建的 formula 见 [Homebrew](#homebrew)。

**2. 直接从 GitHub Releases 下载 ZIP/DMG**

首次启动会被拦截，处理方式见[首次打开的处理方式](#首次打开的处理方式)。命令行等价做法是去掉下载隔离标记：

```bash
xattr -dr com.apple.quarantine "/Applications/Xcode Switcher.app"   # 仅在你校验过 SHA-256 后使用
```

**3. 从源码构建——完全不会遇到 Gatekeeper**

```bash
git clone https://github.com/Monkey0803/xcode-switcher-macos.git
cd xcode-switcher-macos && ./build_app.sh
```

本地构建的产物没有 quarantine 属性，Gatekeeper 不介入。代价是需要 **Xcode 26 或更新**：Liquid Glass 用到的 `NSGlassEffectView` 是 macOS 26 API，运行时 `#available` 无法让旧 SDK 通过编译。

全局快捷键使用 macOS 系统热键注册，不需要辅助功能权限。自动打开 Xcode 的 Settings 窗口仍需要该权限。

## 功能

- 菜单栏常驻，支持自定义全局快捷键唤起主窗口并直接聚焦搜索框，默认快捷键为 `⌃⌥⌘X`。
- “关于 Xcode Switcher”窗口显示当前版本，并提供 GitHub 项目入口。
- 通过 Spotlight、标准应用目录和自定义目录发现多个 Xcode，支持搜索、收藏和版本别名。
- 使用进程内复用的系统管理员授权执行 `xcode-select --switch`，同一次运行期间首次切换后可连续切换，切换后自动验证当前 Developer 路径。
- 查看 Xcode 路径、iPhoneOS SDK、Swift 和当前 `xcode-select` 环境诊断。
- 浏览索引中的全部 Xcode 版本（含本机未安装的）：「所有 Xcode 版本」窗口按渠道、安装状态、版本号、构建号或芯片（全部 / Apple Silicon / Intel）筛选，按版本或发布日期排序，每行显示图标，未安装的给出发行说明与下载链接；数据来自 `xcodereleases.com` 的索引，搜索框旁的按钮可手动刷新，刷新失败时改用上次缓存并标注缓存时间与失败原因。主窗口左栏底部、状态栏菜单、详情页「版本与兼容」区与应用菜单 `⇧⌘V` 都能打开它。
- 版本列表判断本机能否运行：索引声明的 `requires` 与当前系统按点分数字比较，跑不了的条目行内标注「需要 macOS …」，并可按「隐藏本机无法运行的版本」过滤；只有 x86_64 下载的条目按「需要 Rosetta 2」提醒，而不是判定为跑不了。
- 已安装的版本有更新时给出提示：索引里存在同一主版本、比本机更新、且本机跑得起来的正式版时，主窗口列表行显示「有新版 x.y」，详情页给出完整提示。只提示、不安装——应用不提供索引内下载，理由见 `docs/superpowers/plans/2026-09-21-no-in-app-xcode-download.md`。
- 该窗口右侧显示所选版本的版本与兼容信息：构建号、发布日期与渠道、最低 macOS、架构、随附 SDK、编译器；所选版本本机已安装时，并列显示 bundle 自身的平台版本、iPhoneOS SDK 构建与其声明的最低 macOS，便于与索引数据对照，并可跳回主窗口查看该安装。
- 主窗口与「所有 Xcode 版本」窗口都是可拖动的左右分栏，标题栏各有一个开关可一键折叠侧栏：主窗口折叠版本列表、详情页随即占满整宽，「所有 Xcode 版本」折叠右侧版本详情栏；开关只用图标，文字放在悬停提示与无障碍标签里。
- 详情页按「概览 / 环境 / 版本与兼容 / 模拟器 / 磁盘清理」分类切换，不再是一条需要长距离滚动的列表；「版本与兼容」区汇总该安装的版本、构建、发布日期与渠道、最低 macOS、平台版本、iPhoneOS SDK 构建、安装路径、随附 SDK 与编译器。
- 查看 Simulator Runtime 的占用与最近使用时间，可逐个删除，或按 simctl 的「已过时 / 30 天未使用 / 不可用」批量回收；也可启动 Runtime 下载，将指定版本导出为原生 Bundle 或 ZIP，并在另一台 Mac 上导入到所选 Xcode。哪些镜像符合条件由 `simctl` 判断，预览即其 `--dry-run` 输出。
- 查看 Simulator 设备状态，并可启动、关闭、抹掉、删除、克隆、重命名或新建设备（新建时按所选运行系统过滤设备类型）；不再受当前 Xcode SDK 支持的设备可一次性清理（这类设备无法启动也无法抹掉，此前只能不断堆积）；切换 Xcode 后可回滚到最近使用版本。
- 清理 Xcode 磁盘占用：DerivedData、Products、DeviceLogs、文档缓存与索引、CoreSimulator 缓存、包缓存、Archives 与 iOS DeviceSupport 子项，按「可安全清理 / 需谨慎清理」分级；谨慎项（归档、真机支持、包缓存）删除时移到废纸篓以便恢复。
- 移除不再需要的 Xcode：详情页的「磁盘清理」区顶部显示这个 Xcode.app 自身占用多少，并可在确认后把它移到废纸篓（缓存清理永远不碰 Xcode.app，两者刻意分开）。它是当前系统默认、正在运行、被某个项目绑定、或路径含符号链接时会被拒绝并说明原因——这几种情况下移除要么没用，要么会破坏别的东西。**「被项目绑定」两个来源都算**：App 里的项目列表，以及项目或仓库里的 `.xcode-switcher.json`（后者会被项目扫描目录发现，不要求先在 App 里添加过这个项目）；被拒时会逐条列出是哪个项目、这份绑定写在哪里，因为两者该改的地方不同。
- 添加 `.xcodeproj` / `.xcworkspace`，为项目绑定 Xcode；可用项目匹配的 Xcode 直接打开工程，或在项目目录打开已注入 `DEVELOPER_DIR` 的终端，两者都不修改系统默认开发者目录。需要全局切换时，可从项目行的「更多操作」明确选择「切换系统默认并打开」。
- 自动读取项目或上级目录中的 `.xcode-version`、`.tool-versions`，匹配对应 Xcode；绑定版本或项目路径失效时会阻止误开并给出提示。
- 项目要求的版本若同时匹配多个安装包（例如 27.0 的 Beta 与正式版），会列出构建号和路径并阻止自动打开或注入 `DEVELOPER_DIR`；可在项目页固定其中一个安装，或在 `.xcode-switcher.json` 中使用唯一别名或完整路径。
- 一键打开指定 Xcode，或打开注入对应 `DEVELOPER_DIR` 的 Terminal。
- 在 macOS 26 及以上按 Liquid Glass 呈现：自绘的快捷键录制控件改用 `NSGlassEffectView`，主要操作按钮使用 glass 样式；更早系统保持原有外观（最低支持 macOS 15）。SwiftUI 的 `.glassEffect()`、`GlassEffectContainer` 与 AppKit 的玻璃视图均支持 macOS 26+；快捷键控件复用现有 AppKit 实现，并响应降低透明度与增强对比度设置。
- 明确区分两条路径：**系统级切换**执行 `xcode-select --switch`，需要管理员授权并影响全机的开发者目录；**不改系统设置**的方式（打开注入 `DEVELOPER_DIR` 的终端、一键复制 `export` 命令、zsh 项目 Hook、用指定 Xcode 直接打开工程）不需要授权，只影响当前会话或当前项目。详情页与设置页都会说明这一点。
- 配置导入导出，保存搜索目录、收藏、别名、项目绑定、快捷键组合、快捷键开关和切换历史；每次保存前自动备份并可一键恢复，历史备份最多保留 10 份且内容未变化时不重复归档；保存失败会在界面上提示。
- 自动发现 Xcode 的方式是监听 `/Applications`、`~/Applications` 与自定义搜索目录的变化，并在打开菜单或窗口时按需刷新，不再定时全量扫描。
- 签名管理页读取 Keychain 代码签名证书、Provisioning Profile，并支持按 Scheme、Configuration、Target 查看项目签名配置。
- 证书支持导出公钥 `.cer` 并在 Finder 中显示；Profile 支持直接打开其 Finder 路径。
- Runtime 下载显示命令进度，支持主动取消，并为外部命令设置超时保护。
- 针对每个 Xcode 执行环境体检，检查安装路径、Command Line Tools、首次启动任务、License、iPhoneOS SDK、Simulator、Rosetta 与磁盘空间，并经登录 shell 核对「终端里的 Xcode」与第三方工具（如 CocoaPods）实际使用的版本——「明明切了 Xcode，构建还是老 SDK」通常就出在这里；报告支持复制和导出。
- 菜单栏“项目”子菜单可直接按项目配置匹配 Xcode 并打开，失效项目会禁用并提示原因。
- 内置 `xcodeswitcher` CLI：列出/解析/诊断/切换 Xcode、按项目配置打开工程、统计各 Xcode 与 Runtime 的磁盘占用（`sizes`）、清理缓存（`clean`，默认仅预览、需 `--force` 才执行）、移除已安装的 Xcode（`uninstall`，默认只预览，需 `--force` 才越过「正在运行」这一条）、管理别名与项目绑定（`alias`/`pin`/`workspace`）、生成 shell 补全（`completions`）。
- 支持登录时启动、仅在菜单栏运行；正式签名构建使用 Sparkle 2 自动更新，直接分发构建可检查 GitHub Releases 并跳转下载。
- App 与 CLI 均仅面向 Apple Silicon（`arm64`）构建，并提供本地直接分发 ZIP/DMG，以及可选的 Developer ID 签名、公证、DMG 与 appcast 发布脚本。

## 已知取舍

有些能力是**刻意不做**的，写在这里免得每次都被重新提起；每条的完整理由与将来若重开的前置条件都在链接的决策文档里。

- **不在应用内下载或安装 Xcode**：版本列表只到「打开 Apple 下载页 / 复制直链」为止。直链 `.xip` 需要开发者会话 cookie，应用内实现它等于索取 Apple ID 凭据，而这与「ad-hoc 签名、未公证」的分发形态不相称。见 [2026-09-21-no-in-app-xcode-download.md](docs/superpowers/plans/2026-09-21-no-in-app-xcode-download.md)。
- **不做 App Intents / Shortcuts**：前置是把 `XcodeInstallation.id` 从每台机器不同的路径换成跨设备稳定标识，那会波及所有以安装 ID 为键的持久化数据；而意图能表达的动作（切换、按项目打开）CLI 已经覆盖，Shortcuts 用「运行 Shell 脚本」调用 `xcodeswitcher` 即可。见 [2026-09-21-no-app-intents.md](docs/superpowers/plans/2026-09-21-no-app-intents.md)。
- **不集成 Xcode Cloud**：它的对象是 App Store Connect 里的应用记录，而本项目不发布到 Mac App Store；应用管的是本机上的 Xcode，与 CI 服务状态无关。本仓库的 CI 也不迁过去：现有 GitHub Actions 免费、可复现、零凭据依赖。见 [2026-09-21-no-xcode-cloud.md](docs/superpowers/plans/2026-09-21-no-xcode-cloud.md)。
- **不做正式签名与公证分发**：`build_release.sh` 保留可用，但需要 Developer ID 与公证凭据，不是本项目的发布路径；GitHub 上的产物是 ad-hoc 签名，首次启动需要手动放行一次。
- **不迁移提权方式**：系统级切换仍走自 macOS 10.7 起废弃但可用的 `AuthorizationExecuteWithPrivileges`。换成 `SMAppService` 特权 helper 需要公证（含 LaunchDaemon 的应用必须被公证），而本项目没有 Developer ID。理由已写在代码注释里。

## 构建与运行

> 构建需要 **Xcode 26 或更新**（macOS 26 SDK）：Liquid Glass 适配用到的 `NSGlassEffectView` 是 macOS 26 API，`#available` 无法让旧 SDK 通过编译。「最低支持 macOS 15」指的是运行时。

推荐用 Xcode 工程（`XcodeSwitcher.xcodeproj`），它包含 app、`xcodeswitcher` CLI 和单元测试三个 target：

```bash
cd /Users/huxiaohui/Documents/scripts/xcode-switcher-macos
xcodebuild -project XcodeSwitcher.xcodeproj -scheme "Xcode Switcher" \
  -configuration Debug -derivedDataPath build/DerivedData build
xcodebuild -project XcodeSwitcher.xcodeproj -scheme "Xcode Switcher" \
  -configuration Debug -derivedDataPath build/DerivedData test
open "build/DerivedData/Build/Products/Debug/Xcode Switcher.app"
```

也可以继续用原有的脚本路径，它不依赖 Xcode 工程：

```bash
./build_app.sh
open "build/Xcode Switcher.app"
```

脚本会解析固定版本的 Sparkle 依赖，先把 `Sources/XcodeSwitcherKit` 编译成模块，再让 `Sources/XcodeSwitcher` 与 `SourcesCLI` 链接它（与 `Package.swift`、生成的 Xcode 工程三处目标定义一致），并按 Sparkle 官方要求的嵌套顺序执行 ad-hoc 签名。开发签名仅为本地运行启用 Library Validation 调试例外；正式 Developer ID 构建不会携带该例外。未提供正式更新地址和公钥的开发构建会明确禁用“检查更新”。两条路径产出的 app bundle 结构一致（`XcodeSwitcherApp`、内嵌 `xcodeswitcher`、嵌入并签名的 Sparkle、图标）。

### Homebrew

发布到 GitHub 的预编译产物是 **ad-hoc 签名、未经公证**，`spctl --assess` 判定为 rejected，因此**不符合官方 `homebrew/cask` 的要求**（Homebrew 明确要求 Gatekeeper 能通过评估）。仓库里提供两份供自定义 tap 使用的定义：

| 文件 | 用途 | 代价 |
| --- | --- | --- |
| `Casks/xcode-switcher.rb` | 安装 GitHub Release 发布的 ZIP | 未公证，首次启动需要在系统设置中放行 |
| `Formula/xcode-switcher.rb` | 从源码构建，产物无 quarantine 属性 | 仅限 **macOS 26 及更早**：macOS 27 上 Homebrew 要求 Xcode 27，而 SDK 27 的 `@State` 宏经 `swift-plugin-server` 展开会被其构建沙箱拒绝；改用 Xcode 26 则 Homebrew 直接拒绝构建。macOS 27 请用 cask |

两者已放进 tap 仓库 [Monkey0803/homebrew-xcode-switcher](https://github.com/Monkey0803/homebrew-xcode-switcher)（本仓库中的 `Casks/` 与 `Formula/` 是其源头）：

```bash
brew tap Monkey0803/xcode-switcher
brew trust Monkey0803/xcode-switcher   # Homebrew 6 起拒绝加载未信任的第三方 tap

brew install --cask xcode-switcher   # 预编译产物
brew install xcode-switcher           # 从源码构建
```

`brew trust` 是必需的：Homebrew 6 起会拒绝加载未信任的第三方 tap。Homebrew 6 也已移除 `--no-quarantine`，所以预编译产物带隔离属性，用户需要在「系统设置 → 隐私与安全性」放行一次——**放行之前，bundle 内的 `xcodeswitcher` 也会被 Gatekeeper 直接杀掉**（表现为静默的 `Killed: 9`）。若目标 app 不由 Homebrew 管理（例如手工装过），还需加 `--force`，否则 Homebrew 会拒绝覆盖并清掉刚下载的版本。

发新版本后，需要用**已发布**的 ZIP 更新 cask 的版本与校验值，再同步到 tap；本地 `build_local_release.sh` 产物的哈希不能代替 CI 发布的产物：

```bash
release_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)
release_check_dir=$(mktemp -d)
gh release download "v${release_version}" --dir "$release_check_dir" \
  --pattern '*-local.zip' --pattern '*-local.dmg' --pattern 'SHA256SUMS'
(cd "$release_check_dir" && sed 's@release/local/@@' SHA256SUMS | shasum -a 256 -c -)
shasum -a 256 "$release_check_dir"/*-local.zip
# 用上一行的哈希更新 Casks/xcode-switcher.rb，再运行 ./Scripts/sync_tap_repo.sh
```

### 本地化（String Catalog）

界面文案集中在 `Resources/Localizable.xcstrings`，源语言为 `zh-Hans`。SwiftUI 的 `Text("…")` 字面量会被编译器自动提取；以普通 `String` 传递的文案（状态栏消息、模型层标签、菜单项）在代码里用 `String(localized:)` 标注，因此同样会被提取。

```bash
# 构建 app 后把编译器提取的结果合并回 catalog
xcodebuild -project XcodeSwitcher.xcodeproj -scheme "Xcode Switcher" \
  -configuration Debug -derivedDataPath build/DerivedData build
./Scripts/sync_string_catalog.sh
```

`xcodebuild` 只产出 `.stringsdata`，**不会**把结果写回源目录的 catalog——那一步在 Xcode IDE 里发生。`Scripts/sync_string_catalog.sh` 调用 `xcstringstool sync` 完成同样的合并，所以在 CI 里也能复现，不依赖有人用 Xcode 打开工程。添加语言时在 catalog 里补 `localizations`，构建会自动产出对应的 `<lang>.lproj/Localizable.strings`。

当前语言：界面源语言为 `zh-Hans`，并提供 **English** 译文。翻译术语与规则见 [TRANSLATION.md](TRANSLATION.md)；`Scripts/verify_string_catalog.sh` 会校验占位符一致性并统计翻译覆盖情况，该检查已接入 CI。

```bash
# 校验 catalog（占位符、换行、stale 条目）
./Scripts/verify_string_catalog.sh
```

工程文件由 `Scripts/generate_xcode_project.py` 生成（XML 格式的 `project.pbxproj`，重复生成结果完全一致）。改动 target、构建配置或源文件后请重新运行它，而不是手改工程文件。


## CLI

CLI 位于 App 包内：

```bash
"build/Xcode Switcher.app/Contents/MacOS/xcodeswitcher" help
"build/Xcode Switcher.app/Contents/MacOS/xcodeswitcher" --json list
"build/Xcode Switcher.app/Contents/MacOS/xcodeswitcher" current
"build/Xcode Switcher.app/Contents/MacOS/xcodeswitcher" resolve /path/Demo.xcworkspace
"build/Xcode Switcher.app/Contents/MacOS/xcodeswitcher" doctor 16.4
"build/Xcode Switcher.app/Contents/MacOS/xcodeswitcher" --json use --dry-run 16.4
"build/Xcode Switcher.app/Contents/MacOS/xcodeswitcher" --json open --no-switch --dry-run /path/Demo.xcodeproj
"build/Xcode Switcher.app/Contents/MacOS/xcodeswitcher" --json uninstall --dry-run 16.0
```

安装到 `/Applications` 后，可将它链接到用户命令目录：

```bash
mkdir -p "$HOME/.local/bin"
ln -s "/Applications/Xcode Switcher.app/Contents/MacOS/xcodeswitcher" "$HOME/.local/bin/xcodeswitcher"
```

`use` 和普通 `open` 会在确实需要切换 Command Line Tools 时请求管理员授权；`open --no-switch` 只用项目匹配的 Xcode 打开工程，不修改 `xcode-select`，无需管理员授权。`resolve` 与 `doctor` 也不改变系统配置。`uninstall` 把 Xcode.app 移到废纸篓（不删除项目、签名或用户数据），需要 `--dry-run` 预览，并在它是系统默认、被项目绑定或路径含符号链接时拒绝——只有「它正在运行」这一条能用 `--force` 越过。
所有命令默认输出人类可读文本；`--json` 输出机器可读 JSON，`--dry-run` 只解析并展示 `use`/`open` 将执行的动作，不会切换 Xcode 或打开项目。`open --dry-run --json` 的 `switchSystem` 字段说明实际执行时是否会修改系统默认 Xcode。
命令失败时，`--json` 会在标准错误输出 `{"code":"usage|failed","message":"…"}`，退出码按下面的约定：

| 退出码 | 含义 |
| --- | --- |
| `0` | 成功 |
| `1` | 命令执行了但没成功：没有这个 Xcode、项目解析不了、切换后校验失败；`list` 在本机没有任何 Xcode 时也是 `1` |
| `2` | 仅 `doctor` 的「严重问题」等级（`doctor` 自己用 `0` 健康 / `1` 有问题 / `2` 严重） |
| `64` | 命令行本身写错：未知命令、缺参数（`sysexits.h` 的 `EX_USAGE`） |

`2` 没有用作通用错误码，是因为 `doctor` 已经把它当作结果等级在用；把两者混在一起，脚本就无法区分「参数写错了」和「这台机器的工具链坏了」。在 2.1.1 及更早的版本里所有失败都返回 `2`，脚本如果按 `2` 判断失败需要改成 `1`。

### Shell 项目环境

可以让 zsh 在进入项目目录时自动设置项目要求的 `DEVELOPER_DIR`：

```zsh
eval "$(xcodeswitcher shell-init zsh)"
```

这行命令需要由用户自行加入 `.zshrc`，只影响当前 Shell，不会修改全局 `xcode-select`。App 的「设置 → Shell 集成」会直接给出这行命令和把 CLI 链接到 PATH 的命令，都可以一键复制。目录解析会沿父目录查找项目；同级同时存在 workspace 和 project 时优先 workspace，多个 workspace 或 project 时需要显式指定：

```zsh
eval "$(xcodeswitcher env /path/to/App.xcworkspace)"
```

没有项目要求或解析失败时，Hook 会恢复进入 Shell 前的 `DEVELOPER_DIR`。

Hook 只在切换目录时重新解析，同一目录不会每条命令都启动一次 `xcodeswitcher`。因此修改了项目里的 `.xcode-version` 或 `.xcode-switcher.json` 后，需要重新进入该目录，或手动执行 `eval "$(xcodeswitcher env "$PWD")"` 才会生效。

项目也可以在仓库中保存 `.xcode-switcher.json`，其中 `xcode` 支持版本、别名、Xcode 路径或安装 ID；它的优先级高于 App 内绑定和 `.xcode-version` / `.tool-versions`：

```json
{
  "xcode": "16.4",
  "workspace": "App.xcworkspace"
}
```

这个文件里写的 `xcode` 也是**移除守卫的依据**：项目或仓库里绑定着某个版本时，「移除 Xcode」会拒绝把它移到废纸篓，并告诉你这个绑定写在哪个文件里。文件放在仓库根目录时，它覆盖其下的所有项目。

如果同一版本安装了多个 Xcode，写版本号会得到歧义提示，不会按列表顺序挑选。团队共用配置可为各机器上的目标安装设置同一个唯一别名；只针对本机的配置也可以直接写 Xcode.app 的完整路径。

项目文件中的 `xcode` 优先于 App 内的项目绑定。项目页会显示实际生效的配置文件路径；当该文件控制 Xcode 时，App 绑定选择器不会出现，可用「显示配置文件」找到需要修改的文件。项目页的「用匹配 Xcode 打开」和「在项目目录打开终端」都会在点击时重新读取配置，以文件当前内容为准。

项目设置会标记失效路径或失效 Xcode 绑定，并提供“清理失效项目”批量移除入口。

## 正式发布（非 App Store）

本项目不要求发布到 Mac App Store。若只用于本机或团队内部，可直接生成未公证的 ZIP/DMG：

```bash
./build_local_release.sh
```

产物位于 `release/local/`。这类包不依赖 App Store，但未经过 Developer ID 签名和 Apple 公证时，首次打开可能被 Gatekeeper 拦截。

### 首次打开的处理方式

1. 从 GitHub Releases 下载 ZIP/DMG，并解压或拖入“应用程序”文件夹。
2. 打开“系统设置 → 隐私与安全性”，在安全性提示旁点击“仍要打开”，输入登录密码或使用 Touch ID 确认。**这是所有版本上都能走通的方式。**
3. 在 macOS 14 及更早版本上，还可以在 Finder 中按住 Control 点击 `Xcode Switcher.app` 选择“打开”。Apple 在 macOS 15 移除了这条捷径（其公开变更说明，本仓库未在 macOS 15 上复现），所以不要把它当作唯一手段。

仅当你确认文件来自可信的 GitHub Release 且校验过发布者提供的 SHA-256 时，才可使用命令行移除下载隔离标记：

```bash
xattr -dr com.apple.quarantine "/Applications/Xcode Switcher.app"
open "/Applications/Xcode Switcher.app"
```

不要对来源不明的 App 执行上述命令。Sparkle 自动更新只适用于配置了 HTTPS feed、公钥并完成正式签名的构建。

可选：如果希望公开下载时不出现 Gatekeeper 提示，并启用 Sparkle 自动更新，可在 Keychain 中安装 Developer ID Application 证书，使用 `notarytool store-credentials` 保存公证凭据，并使用 Sparkle 的 `generate_keys` 生成 EdDSA 密钥。然后配置：

```bash
export DEVELOPER_ID_APPLICATION="Developer ID Application: Example (TEAMID)"
export NOTARYTOOL_PROFILE="xcode-switcher-notary"
export SU_FEED_URL="https://example.com/xcode-switcher/appcast.xml"
export SPARKLE_PUBLIC_KEY="<Sparkle EdDSA public key>"
export SPARKLE_DOWNLOAD_URL_PREFIX="https://example.com/xcode-switcher/releases/"
# 可选：不使用 Keychain 中的 ed25519 私钥时，指定私钥文件路径
export SPARKLE_PRIVATE_KEY_FILE="/secure/path/sparkle-private-key"
./build_release.sh --preflight
./build_release.sh
```

`--preflight` 会一次性检查证书类型、Keychain 签名身份、HTTPS feed、Ed25519 公钥长度、Sparkle 工具和 Notary Keychain Profile。发布脚本会构建 Apple Silicon App/CLI、使用 hardened runtime 逐层签名、提交 Apple 公证并 stapling，最后生成：

- `release/updates/Xcode-Switcher-<version>-<build>.zip`
- `release/Xcode-Switcher-<version>-<build>.dmg`
- `release/appcast.xml`

私钥只保存在发布机器的 Keychain 中，不写入仓库。将 ZIP 和 appcast 上传至 `SUFeedURL` 对应的 HTTPS 站点即可供 Sparkle 检查更新。

### GitHub Actions 正式发布

推送与 `Info.plist` 中版本一致的 `v<version>` 标签后，`.github/workflows/release.yml` 会在 macOS runner 上生成 ad-hoc 签名的 ZIP/DMG、SHA256 校验文件并创建 GitHub Release。该流程不需要 App Store、Developer ID 或 Actions Secrets；首次运行可能需要用户在 macOS 的安全设置中手动确认。

当前直接分发版本不启用 Sparkle 自动更新，因此不要求配置 `SU_FEED_URL`；设置页提供 GitHub Releases 下载入口。如果之后希望消除 Gatekeeper 提示并启用自动更新，再按上面的正式签名流程配置 Developer ID、公证凭据和 Sparkle 密钥。

### 发布验收

1. 在真实 Apple Silicon 机器上验证首次启动、全局快捷键、自动打开 Xcode Settings 所需的辅助功能授权、管理员授权和多个 Xcode 版本切换。
2. 运行 `./run_smoke_test.sh`，确认测试、Apple Silicon 架构、嵌套签名和实际启动通过；发布工作流会在打包前运行 XCUITest 套件。**它只在发版时跑**，不跟着每次改动跑（见 `AGENTS.md`）。
3. 确认 `CFBundleIdentifier`、应用名称和图标的发布归属，再推送与 `Info.plist` 中版本一致的 `v<version>` 标签。等发布工作流成功并生成 GitHub Release。
4. 从 GitHub Release 下载**正式发布的** ZIP、DMG 和 `SHA256SUMS`，验证哈希与两个包中的 App 一致，再从下载的包运行 App 和内嵌 CLI。不要用本地构建包代替这一步。`SHA256SUMS` 中带有 CI 路径 `release/local/`；三个文件下载到同一目录时，可执行 `sed 's@release/local/@@' SHA256SUMS | shasum -a 256 -c -`。
5. 在装有同版本 Beta 与正式版 Xcode 的机器上，用交付包里的 CLI 验证 `use`、`uninstall`、`resolve`、`open --dry-run` 和 `env` 均拒绝模糊的版本号，并列出候选路径；指定唯一别名或完整路径应能解析。
6. 在干净用户环境安装交付的 DMG，确认 Gatekeeper 手动放行、CLI 链接和项目打开流程。用正式 ZIP 的哈希更新 `Casks/`，用发布标签的提交更新 `Formula/`，再同步并验证 tap 仓库。

## 测试

```bash
./run_smoke_test.sh
```

Smoke Test 会运行核心单元测试，覆盖项目版本匹配、失效绑定保护、进程超时/取消/输出流、多 Target 签名解析、环境报告和旧配置兼容；随后检查 App/CLI Apple Silicon 架构、Sparkle 动态链接、最低系统版本、Info.plist、嵌套签名、发布脚本语法及实际启动。
其中的 Shell 环境 E2E 会验证 `env`、zsh Hook、环境恢复，以及不改变全局开发者目录。

推送到 `main` 或 `1.2.0` 分支会触发 GitHub Actions CI；也可以在 Actions 页面手动触发。CI 会编译包括 UI 测试目标在内的所有目标、运行单元测试与各类门禁，但**不运行** XCUITest 套件——那一道留在发布时由 `release.yml` 在产出之前跑，失败即不出产物（理由见 `AGENTS.md`）。贡献流程见 [CONTRIBUTING.md](CONTRIBUTING.md)，问题报告和功能建议可直接使用 Issue 模板。

## 权限与安全

点击“激活所选 Xcode”后，应用会显示 macOS 原生管理员授权窗口。密码只交给系统授权服务处理，应用不会保存密码，也不会读取旧脚本中的默认密码。

Xcode 发现方式包括 Spotlight 和 `/Applications`、`~/Applications` 的直接扫描；列表按版本稳定排序，并标记当前 `xcode-select` 激活的版本。

项目绑定、收藏、别名、自定义搜索目录和切换历史会保存到：

`~/Library/Application Support/XcodeSwitcher/configuration.json`

每次覆盖配置前会保留 `configuration.json.bak`，并在同目录的 `backups/` 下写入时间戳历史副本。

全局快捷键不需要辅助功能权限。进入“设置 → 通用”，点击快捷键组合区域并按下带修饰键的组合即可录制；按下 `Esc` 可取消录制。若组合键已被其他应用占用，设置页会提示注册失败，可更换组合键后重试。

每个 Xcode 条目右侧都有 Finder 按钮，可直接在 Finder 中定位对应的 `.app`。应用图标由项目内的 `Resources/AppIcon.svg` 自动转换为 `AppIcon.icns` 并写入构建产物。
