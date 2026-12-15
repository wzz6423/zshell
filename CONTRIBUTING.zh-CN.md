# 为 Zshell 贡献

**简体中文** | [English](CONTRIBUTING.md)

可以直接实现改动并提交 PR，开始开发前是否提 Issue 由贡献者自行选择。

## Issue

感谢你开 Issue。请先搜索已有的 Issue 和 Discussion，避免重复报告。

- Bug 报告用 `[Bug] 简短的问题描述`，例如 `[Bug] Closing the git panel loses focus in the active pane`。请写明 zshell 版本、macOS 版本和机型、安装方式、复现步骤、预期行为和实际行为。
- 功能请求用 `[Feature] 简短的需求描述`，例如 `[Feature] Remember the file tree scroll position per project`。请描述问题、你希望的方案，以及你考虑过的替代做法。
- 在表单里选择一个 **Area**。这是必填项，决定 `area:*` 标签：`Feature Development`、`Bug Fix`、`CI & Build`、`Documentation` 或 `Community & Discussion`。
- 如果问题涉及终端本身，请说明它需要哪个终端后端：Ghostty 还是 Alacritty。两者是独立实现，一个 Bug 很少同时出现在两边。
- 请从日志、截图和录屏中移除 token、账号信息、本地路径和其他敏感内容。
- 安全漏洞请通过[安全公告](https://github.com/wzz6423/zshell/security/advisories/new)私下报告，不要开公开 Issue。
- 自动化会同时打上 `bug` 或 `enhancement` 以及对应的 `area:*` 标签，其他标签一概不动。如果标题前缀或某个必填项不符合表单要求，它还会加上 `needs-more-info`，并保留一条评论列出缺失的内容；编辑 Issue 后那条评论会自动更新。
- Issue 和 PR 各保留一条 **Timeline** 评论，以 UTC+08:00 记录提交和结束时间。关闭时记录关闭时间，合并 PR 时记录合并时间，重新打开后将结束状态恢复为 `Pending`。Project 看板中的 `Submitted date` 自动取创建日期，`End date` 记录关闭或合并日期，重新打开后会清空 `End date`；这些日期均按 UTC+08:00 计算。`Start date` 和 `Target date` 仍用于排期。

## 开发环境

```bash
git clone https://github.com/wzz6423/zshell.git
```

构建应用需要完整安装 Xcode。`web/` 和 `mac/scripts/` 还需要 Bun。

需要 Rust 工具链（[rustup](https://rustup.rs)）：Alacritty 后端的桥接层位于
`mac/Vendor/alacritty-bridge`，是一个由 Xcode 构建阶段编译的 Rust 静态库。为第二种
架构构建时也要安装对应 target —— `rustup target add x86_64-apple-darwin`。

`mac/Vendor/STTextView` 是 STTextView 的一个 fork，保留本地布局、行号栏和查找替换
修复，详情见 [ZSHELL_PATCHES.md](mac/Vendor/STTextView/ZSHELL_PATCHES.md)。
`mac/zshell.xcodeproj` 是把它作为 *root package*
引用的 —— 即工程顶层分组里的一个文件夹 —— 而不是通过 Xcode 的
**Add Package Dependency… > Add Local…**。这个区别很关键：
`STTextView-Plugin-Neon` 依赖 `krzyzanowskim/STTextView`，而 SwiftPM 用路径最后一段
推导包标识，于是 fork 和远程仓库都声称自己是 `sttextview`。只有 root package 才能
覆盖同标识的依赖。如果把 fork 注册成 local package reference，它在解析时会带出
`Conflicting identity for sttextview` 警告，Apple 已表示该警告将来会变成错误。
重新添加这个 fork 时请把文件夹拖进工程，绝不要走 **Add Local…**。

### 本地开发签名

Debug 构建使用你自己登录钥匙串里的 Apple Development 证书。先从被跟踪的模板创建那个
被忽略的本地配置文件，然后只替换其中占位的 Team ID：

```bash
cp mac/Config/Local.example.xcconfig mac/Config/Local.xcconfig
```

`mac/Config/Local.xcconfig` 已被忽略，绝不可提交。保持
`CODE_SIGN_IDENTITY = Apple Development` 不变。确认本机有可用的 Apple Development
身份，然后把 `DEVELOPMENT_TEAM` 设为该证书主题中的 `OU` 值：

```bash
security find-identity -v -p codesigning
security find-certificate -c "Apple Development" -p | openssl x509 -noout -subject
```

Developer ID 证书、公证凭据和 Sparkle 私钥都属于仅用于发布的材料。只能按
[RELEASING.md](mac/RELEASING.md) 的说明配置，不要放进 `Local.xcconfig` 或仓库里。

### 构建与验证

打开 `mac/zshell.xcodeproj` 运行 `zshell` scheme，或者：

```bash
xcodebuild -project mac/zshell.xcodeproj -scheme zshell -configuration Debug -destination 'platform=macOS,arch=arm64' build
```

如果你只装了 Xcode beta，请加上
`DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer`。

`make run` 一步完成构建和启动 Debug 应用，`make update` 会重启已在运行的实例。
默认只显示简短构建状态和 Xcode 警告、错误。使用 `make run VERBOSE=1` 或
`make update VERBOSE=1` 查看完整构建输出。

运行 `make run ZSHELL_DEBUG_UPDATE_PREVIEW=1` 后，在「反馈与更新」页检查预览版本。
可以验证下载进度、取消和重启操作。空闲的检查按钮和等待重启的按钮显示持续的蓝色轮廓流光。
启用「减少动态效果」后，轮廓保持静止。预览只改变内存中的状态。

运行 `make run ZSHELL_DEBUG_UPDATE_NOTICE=1`，在项目侧栏底部工具栏上方预览「更新已安装」。
如果侧栏已收起，展开后即可看到提示。提示每次启动只显示一次，6 秒后自动消失。
点击提示可以打开「反馈与更新」。预览不会改写记录的构建号。

运行 `make format` 格式化全部受 Git 跟踪的 Swift 和 Rust 源码，包括 vendored 包。
`make format-check` 只检查，不写文件。命令使用 Xcode 的 `swift-format`、根目录的
`.swift-format`、稳定版 `rustfmt` 和 `rustfmt.toml`，按各 Cargo 包的 Rust edition
格式化。该命令需要 Python 3.11 或更新版本。Swift 格式化保留声明顺序和现有语法写法。
语法测试输入保留原文，因为语法错误和高亮列位置标记属于测试数据。

Rust 构建阶段按内容同步临时构建目录中的输入，让 Cargo 能复用未改动的依赖。
用下面的命令验证产出的 bundle：

```bash
make run
codesign --verify --deep --strict --verbose=2 'mac/build/debug/Build/Products/Debug/zshell Debug.app'
```

`make build-package` 在本地产出固定证书签名的 arm64、x86_64、Universal DMG/ZIP 和签名更新源，不发布。
发布身份和 Sparkle 密钥按 [RELEASING.md](mac/RELEASING.md) 配置。`make clean` 会停止 Debug 应用并清除构建产物和网站产物。这些命令都写入
`mac/build/` 或其他被忽略的输出目录；提交前请清理掉。

Debug 构建的 bundle id 是 `sh.zshell.dev`，状态独立保存，因此可以和已安装的 Zshell
并存而不互相覆盖：设置写入 `~/.config/zshell-dev/config.toml`，会话快照、侧栏宽度和
Sparkle 偏好都存在这个独立 bundle id 下。

### 远程浏览器生命周期检查

运行 `python3 mac/tests/test_browser_remote_routing.py`，用私有本地服务器检查 SSH
认证转发和生产 SOCKS relay。`--relay-only` 只检查断开与重连、部分握手、half-close
和连接清理；加上 `--source-ref <commit>` 可以复现旧版 relay。
另一次运行可用 `--derived-data <directory>` 在构建好的 AppKit 浏览器中检查 Ghostty 与
Alacritty；该选项不能与 `--source-ref` 合用。
fixture 会清理服务器、密钥、binary 和模块缓存。

运行 `python3 -B mac/tests/test_editor_draft_archive.py` 检查草稿恢复，以及同一秒内
不同小数秒时间戳的备份淘汰顺序。测试还覆盖损坏记录和过期清理，不需要构建应用。
加上 `--source-ref <commit>` 可以复现旧版档案实现。fixture 会清理文件、binary 和模块缓存。

### 工作区性能检查

用同一台 Mac、Python 3.11 或更新版本和两份相同架构的可信本地 Release 构建对照。
先等其他构建结束，测量期间保持显示器、窗口大小和焦点不变。

```sh
python3 -B mac/scripts/benchmark-terminal.py --rounds 3 \
  --app stable /path/to/stable/zshell.app --app candidate /path/to/candidate/zshell.app
```

脚本每轮交换构建顺序，分别测试两个终端后端。每次都启动重新签名的临时副本，
使用独立的用户目录、偏好设置和 PTY 目录，关闭自动更新、AI 集成和会话保留。
预热 2 秒、空闲采样 10 秒后，先输出 8,000 行带样式的文本，再用 shell 集成标记模拟 12 条短命令。
脚本逐条核对完成事件，检查退出前后保存的 500 行历史，并在空闲前、输出前和自动保存后检查应用是否处于前台。
同一后端各次运行的前台状态、终端行列数和历史哈希值必须一致。每次运行输出一行 JSON。

建议对比 `workload.cpu_seconds`、`workload.logical_write_bytes` 和 `workload.footprint_mib`
的中位数。采样在最后一次回执后持续至少 750 毫秒，包含后台渲染和自动保存（`drain`）。
`commands` 和 `ack_seconds` 只统计 12 条短命令。`lifetime_peak_mib` 包含启动期间的峰值。

自定义场景可以运行 `python3 -B mac/scripts/monitor_performance.py --pid PID --interval 1 --count 30`。
脚本只观察指定进程，逐行输出各间隔及整个测量期的 JSON，CPU 以单核 100% 计。
shell、辅助进程和守护进程需分开测量。运行 `python3 -B mac/tests/test_pty_mux_relay.py
--built-app '/path/to/zshell Debug.app' --check-idle` 可验证独立的持久终端转发进程。
测量仍有定时轮询的旧版时去掉 `--check-idle`。原始采样文件请保存在仓库外。

在 macOS 和 Xcode 环境中运行以下检查，再比较整应用的 CPU 或内存采样：

```sh
python3 -B mac/tests/test_git_refresh_lifecycle.py
python3 -B mac/tests/test_git_command_runner.py
python3 -B mac/tests/test_git_status.py
python3 -B mac/tests/test_terminal_text_shaper.py --benchmark
```

Git 检查覆盖仓库切换和修改操作中的取消、进程清理，以及目录状态查询与完整扫描的
结果对照。运行 `python3 -B mac/tests/test_git_status_snapshot.py`，检查组合字符开头的文件
路径和分支名，覆盖重命名、冲突、忽略路径和行数统计。
生命周期测试使用真实本地 Git 进程，远端传输使用测试替身。字形缓存检查
将缓存结果与重新执行 CoreText 的结果比较，并报告五轮缓存命中测试的耗时中位数。
为该检查添加 `--source-ref <commit>`，可以用同一测试比较旧实现。每个测试都会清理
临时 binary 和输入文件。

比较耗时时，使用同一台机器和相同负载。这些数据只表示局部执行路径的耗时，不代表
整应用的 CPU 或内存降幅。随后构建 Debug，并运行相关的实际界面检查。持续内存检查
见[英文贡献指南的内存采样流程](CONTRIBUTING.md#memory-soak-checks)。

仓库级 skill 位于 [`skills/`](skills/)。实现和验证用
[应用开发](skills/zshell-app-development/SKILL.md)，发布准备或发布用
[release](skills/zshell-release/SKILL.md)。随应用打包的 `zshell-automation` skill 仍在
`mac/zshell/Skills/`。

## 官网与文档

站点在 [`web/`](web/README.md)，用户文档是 `web/content/docs` 下的 MDX。它是写给使用
应用的人看的 —— 只有在开发应用时才用得上的内容应该写进本文件。本地命令、预渲染、
部署和文档 URL 见[官网指南](web/README.md)。

## 本地化

Zshell 的开发语言是英文，应用和官网支持相同的 17 种语言，应用译文维护在 Xcode String Catalog 中。翻译现有
文案、新增语言、测试本地化以及编写可本地化的 Swift 代码，见
[LOCALIZATION.md](mac/LOCALIZATION.md)。

欢迎只做翻译的 Pull Request。Xcode 的 catalog 编辑器和 XLIFF 导入导出流程都可以用，
贡献者不需要改 Swift 代码。

## 分支与提交

- 从最新的 `main` 创建分支，并以 Pull Request 将要声明的类型作为前缀 —— `feat/`（或 `feature/`）、`fix/`、`docs/`、`style/`、`refactor/`、`perf/`、`test/`、`chore/`、`build/`、`ci/` 或 `revert/` —— 例如 `fix/pane-focus-loss` 或 `ci/skip-directive-timing`。
- 使用英文的 [Conventional Commits](https://www.conventionalcommits.org/) 格式，例如 `type(scope): description` 或 `fix(terminal): restore focus after closing the git panel`。
- 一个分支、一个 Pull Request 只围绕一个明确目标；不要夹带纯格式改动和无关重构。
- 普通贡献通过 Pull Request 提交到 `main`。维护者明确授权的正式发版直接在最新 `main` 提交推送，包括 Zshell 的官网、cask 副本和 Homebrew tap；不创建发布分支或 PR。功能开发和 skill 修改仍走 PR。

## Pull Request

感谢你提交 Pull Request。等待评审期间，请对照下面这些要求自查。

- **PR 标题**必须使用英文的 Conventional Commit 主题，例如：
  - `feat(terminal): add per-pane scrollback search`
  - `fix(git): resolve stale diff after a branch switch`
  - `docs: update contributing guidelines`
  允许的类型是 `feat`、`fix`、`docs`、`style`、`refactor`、`perf`、`test`、`chore`、`build`、`ci` 和 `revert`。

- **PR 正文**必须是英文，并包含 `.github/PULL_REQUEST_TEMPLATE.md` 提供的 `Summary`、`GitHub Project`、`PR Type`、`Validation`、`Risk and Rollback`、`Related Issue` 和 `AI Attribution` 各节。
  - `GitHub Project` 保留模板里的 `- Project: zshell Development`。`Project Automation` 读取它把 Pull Request 放到共享看板上。
  - `GitHub Project` 中必填 `Start date` 和 `Target date`，格式为 `YYYY-MM-DD`，每个字段只能填写一次。日期缺失、留空、重复或非法都会导致 `PR Quality` 失败。`Submitted date` 自动取 UTC+08:00 的创建日期；`End date` 在 PR 关闭或合并时自动填写，重新打开后清空，两者都不需要手动输入。
  - `PR Type` 只声明一个 `- Type:` 值，且必须与标题里的类型一致。`PR Updates` 会把它转成标签，例如 `fix` 转成 `bug`。
  - 每个 `Validation` 块都要声明 `passed`、`failed` 或 `not run`。`passed` 和 `failed` 需要 `Command` 和 `Result`；`not run` 需要 `Reason`。
  - `Related Issue` 要么用 `Closes #123` 这类关键字关闭某个 Issue（这也会打上 `development` 标签），要么就写成 `None`。
  - `AI Attribution` 必须声明 `- Agent:`。除 `None` 以外的任何 agent 都需要一行对应的 `- Co-authored-by: Name <email>`，并且它必须同时作为 trailer 出现在至少一个提交里，这会打上 `ai-assisted` 标签。

  示例 PR 标题：`ci: add a repository hygiene check`

  示例 PR 正文：

  ```markdown
  ## Summary
  - Add a repository hygiene check.

  ## GitHub Project
  - Project: zshell Development
  - Start date: 2026-10-05
  - Target date: 2026-10-12

  ## PR Type
  - Type: ci

  ## Validation
  - Status: passed
  - Command: bash .github/scripts/check-repository-hygiene.sh
  - Result: Repository hygiene check passed.

  ## Risk and Rollback
  - Risk: Only repository automation is affected.
  - Rollback: Revert this pull request.

  ## Related Issue
  Closes #123

  ## AI Attribution
  - Agent: Claude Code
  - Co-authored-by: Claude <noreply@anthropic.com>
  ```

- `PR Quality` 校验格式。`PR Automation` 使用只读权限核对 AI 共同署名。两项检查都通过后才可以合并。`PR Updates` 在默认分支上添加标签、指派 Pull Request 并同步项目。
- 项目没有单元测试 target：应用改动靠构建、运行 Zshell 并实际操作来证明，所以请在 `Validation` 里写清楚你做了什么及验证结果。桥接层改动请在 `mac/Vendor/alacritty-bridge` 运行 `cargo test --locked`，站点改动请在 `web/` 运行 `bun run typecheck && bun run build`，`mac/scripts/` 下的改动请在 `mac/` 运行 `bunx tsc --noEmit`。运行 Bun 检查前先在各自的包里用 `bun install --frozen-lockfile` 安装依赖。
- 所有新 UI 都用 AppKit 写。SwiftUI 属于遗留代码，不得引入也不得扩大；对现有 SwiftUI 视图做实质性修改时，要把受影响的 UI 迁移到 AppKit。
- 改变用户可见行为、构建说明或发布流程时，请同步更新相关文档。[CHANGELOG.md](CHANGELOG.md) 是写给最终用户的，因此只记录最终交付的结果，而不是过程中的修复和重构；版本号只由发布流程提升，绝不在 Pull Request 里改。
- 不要提交 `mac/build/`、`mac/Vendor/alacritty-bridge/target`、`node_modules`、`dist`、下载的文件、日志、token、签名材料或个人数据。`Repository Hygiene` 会因此失败。
- 受保护分支的普通贡献仍须通过经过评审且检查通过的 Pull Request。维护者明确授权的正式发版是 `main` 直推的唯一特例，使用维护者现有权限，流程见 [RELEASING.md](mac/RELEASING.md)。

## 自动评审 Pull Request

CodeRabbit 会评审 Pull Request，包括草稿以及以其他功能分支为目标的 Pull Request。
保留模板 `Summary` 中的 `@coderabbitai summary`，用于生成英文摘要。
仓库配置位于 `.coderabbit.yaml`。

维护者需要为此仓库安装 CodeRabbit GitHub App。公开仓库评审使用其开源免费方案。
评审与 CI 并行启动，后续推送也会继续评审。按模板填写项目日期、验证报告、风险评估
和署名。评审发现按正常流程处理，构建和行为检查结果记录在 `Validation` 中。

## 跳过 CI

维护者和被请求的评审者可以跳过某个改动不可能影响到的检查，例如纯文档修复。把指令
单独写成 Pull Request 评论中的一行：

| 指令 | 效果 |
| --- | --- |
| `skip-all` | 跳过 `.github/ci-skip.json` 中列出的所有工作流。 |
| `skip-<workflow>` | 按名称、文件名或别名跳过单个工作流，例如 `skip-mac`、`skip-web-ci` 或 `skip-Web CI`。 |
| `unskip-all` | 清除所有跳过指令。 |
| `unskip-<workflow>` | 恢复单个工作流。 |

- 指令后面可以跟自由文本，例如 `skip-all: documentation only change`。
- 工作流可以按 GitHub 显示的名字来写，含空格也可以，所以 `skip-Repository Hygiene` 和 `skip-hygiene` 是同一条指令。匹配到的最长名字胜出，剩下的词作为备注。
- 只有仓库所有者、组织成员、协作者或被请求的评审者的指令才被采纳。机器人评论会被忽略。
- `CI Skip` 会取消正在运行的 run，把被跳过的检查报告为成功以满足必需检查，打上 `skip-ci` 标签，并把当前决定写进同一条汇总评论。
- 每次有新评论都会重放整个评论线程，所以最新的指令总是生效的那条。
- 一旦推送了更新的提交，指令立即失效：它只能对作者当时看到的代码负责，否则一个被报告为成功的检查会让新提交在未构建的情况下合并。`CI Skip` 会在每次推送时重新运行，摘掉 `skip-ci` 标签并恢复检查，汇总评论会列出已失效的指令。想跳过新提交，请再评论一次指令。
- 维护者无需新评论也可以重新应用当前决定：**Actions -> CI Skip -> Run workflow**，传入 Pull Request 编号。
- `.github/ci-skip.json` 把每个工作流映射到它发布的检查名。清单与工作流文件不一致时 `Test CI Scripts` 会失败。

## 按路径生效的检查

平台相关的工作流只在 Pull Request 触及它构建的文件时才运行，所以文档改动不会启动
macOS runner：

| 工作流 | 在 Pull Request 触及这些路径时运行 |
| --- | --- |
| `macOS App` | `mac/zshell/**`、`mac/zshell.xcodeproj/**`、`mac/Vendor/**`、`mac/Config/**`、`mac/Makefile`、`Makefile`、`mac/scripts/build-alacritty-bridge.sh`、`mac/scripts/build-remote-server.sh`、`remote/**`、`.github/**` |
| `Remote Sessions` | `remote/**`、`mac/Vendor/alacritty-bridge/**`、`.github/**` |
| `Release Scripts` | `mac/scripts/**`、`mac/package.json`、`mac/bun.lock`、`mac/tsconfig.json`、`.github/**` |
| `Web CI` 的网站构建 | `web/**`、`.github/**` |
| `Skill CI` | `skills/**`、`mac/zshell/Skills/**`、`.github/**` |

- 范围由 `.github/ci-skip.json` 的 `paths` 字段决定，没有声明 paths 的工作流总是运行。因此 `CI Lint`、`Repository Hygiene`、`PR Quality Gates`、`CodeQL` 和 `Dependency Review` 在每个 Pull Request 上都会跑。
- `CodeQL (JavaScript)` 也在每个 Pull Request 上运行，因为扫描范围包含 `web/` 之外的 macOS 脚本和 vendored JavaScript；`Web CI` 的路径筛选仅用于网站构建。
- `mac/scripts/build-alacritty-bridge.sh` 被两个工作流同时认领是刻意的：它位于 `mac/scripts/` 下，同时也是产出 Alacritty 后端静态库的那个 Xcode 构建阶段。
- `mac/scripts/build-remote-server.sh` 和 `remote/**` 也触发应用构建，因为 macOS 安装包内置主机服务端程序。
- `.github/` 下的任何改动都会触发全部检查，因为改 CI 必须在每个平台上验证。
- 这些 job 是用 job 条件跳过的，而不是工作流的 `paths:` 过滤器，这样必需检查会报告成功，而不是永远挂在 pending。
- 文件重命名时新旧路径都会参与匹配，且比较时忽略大小写。
