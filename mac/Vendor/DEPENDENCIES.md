# 固定第三方依赖

macOS 应用使用本目录内的第三方源码和 XCFramework。普通构建不会从远程仓库解析或下载依赖；升级依赖时，单独更新对应目录、核对版本和许可证后再提交。

| 依赖 | 固定版本 / revision | 本地目录 |
| --- | --- | --- |
| GhosttyKit | storage.1.3.7 + macOS command records / IME grapheme shaping（上游 `35e1a0160c4f6797e1bb1ef8e7a2b8c6b114ab58`） | `libghostty-spm/GhosttyKit.xcframework` |
| alacritty_terminal | 0.26.0 + 上游修复（`985394dd42`..`407c3980a8`）+ 本地 OSC 7/133 与命令锚点 | `alacritty-bridge/src/alacritty_terminal` |
| vte | 0.15.0 + 上游修复（`80d9877118`、`ddc8a77d08`）+ 本地 OSC 回调 | `alacritty-bridge/src/vte` |
| Sparkle | 2.11.1 / `7653e0fd5fedeac1951de8059ca891396f8b808c` | `Sparkle/Sparkle.xcframework` |
| swift-markdown | main / `ea1d88be47afe8a731b3971d7b3fb7a3a6db1a5a` | `swift-markdown` |
| swift-cmark | gfm / `437611671145d47e6d9679761b8a5987766f4ae5` | `swift-cmark` |
| PierreDiffsSwift | 1.5.0 / `3713d29360b750d3d6146b187ff3b77b7d498fee` | `PierreDiffsSwift` |
| FuzzyMatch | 1.4.0 / `ea09aa7faa3c1832716d1ccdb81dcb83bea89774` | `FuzzyMatch` |
| STTextView-Plugin-Neon | main / `d568bf9d0dbea3f8fd35e4a060f2bbec00457b75` + 固定语法更新 | `STTextView-Plugin-Neon` |
| STTextView | 2.4.1 / `bbdcfd9d413ad3055dafd23a223be9bd39742f89` + 上游 `c7d519318b` + 本地补丁 | `STTextView` |
| Neon | kylemacomber/Neon main / `ce8d252c8fd53ea0b6960e02c423315eef11f141` + 本地 `TreeSitterClient.transformRangeSet` 补丁 | `Neon` |
| SwiftTreeSitter | tree-sitter/swift-tree-sitter main / `cbe31cb3601aa29c1f64b6e4328733511126d6d5` | `SwiftTreeSitter` |
| Tree-sitter | 0.25.10 / `da6fe9beb4f7f67beb75914ca8e0d48ae48d6406` | `tree-sitter` |
| Rearrange | 2.1.1 / `4de8be41dba304192e87dc0a11e0aa39e72aa2e8` + 上游 `c9d52970a8` | `Rearrange` |
| MSDisplayLink | 2.2.1 / `ac406dbb7dd329e256a555f929cd9cb94d809c7b` | `MSDisplayLink` |
| STTextKitPlus | 0.3.1 / `8117f3b6a20633e4ce92df102dd260b808ffc9bd` | `STTextKitPlus` |
| CoreTextSwift | 0.2.0 / `833177201d6421e6322296f39fce6ff6ae52618a` | `CoreTextSwift` |
| TreeSitter TypeScript / TSX | 0.23.2 / `f975a621f4e7f532fe322e13c4f79495e0a7b2e7` | `TreeSitterTSX`、插件中的 TypeScript/TSX targets |
| tree-sitter-javascript | 0.25.0 / `44c892e0be055ac465d5eeddae6d3e194424e7de` | 插件中的 JavaScript target 和 TypeScript 继承查询 |
| tree-sitter-swift | 0.7.6-with-generated-files / `e7b65eeb55258f819729afed53c48e3075c0b21d` | `Neon/tree-sitter-swift`、`SwiftTreeSitter/tree-sitter-swift`、插件中的 Swift target |

## 兼容约束

- GhosttyKit 保留带命令记录、IME 和 arm64e 修复的三个 macOS slices。2.2 系列更换了
  Surface、剪贴板和 DisplayLink API，现有补丁需要迁移后才能升级。
- MSDisplayLink 保留 2.2.1 的产品与 delegate API；3.0 改名为 DisplayLink，不能直接替换。
- SwiftTreeSitter 当前上游 manifest 仍要求 Tree-sitter 0.25.x，因此 runtime 保留该系列最新
  0.25.10。0.27 系列删除了旧 parser timeout API，需先适配 Swift wrapper。
- Neon 的来源是 `kylemacomber/Neon` fork，固定 revision 已是该 fork 的 main 最新提交。
  `slsrepo/Neon` 是不同的 API 分支，不能按同名仓库自动覆盖。本地修复了
  `Sources/TreeSitterClient/TreeSitterClient.swift` 中 `transformRangeSet(_:)` 返回未变换集合的问题。
- STTextView 本地补丁和原版差异见 `STTextView/ZSHELL_PATCHES.md`；工程继续使用 root package。
- TypeScript/TSX 和 JavaScript 的函数节点与继承查询一起升级；JavaScript 的 JSX 查询保留
  对大写组件名的 tag 捕获，避免丢失现有高亮。

## 浏览器终端

`mac/zshell/BrowserAccessWeb/` 随应用打包 xterm 6.0.0、addon-fit 0.11.0 和
addon-unicode11 0.9.0 的发布文件；浏览器页面不从 CDN 加载脚本。
三个包的固定 npm integrity、版权和 MIT 许可证保留在
`mac/zshell/ThirdPartyNotices/Xterm.txt`。升级时从相应固定 npm 包重新取出
JavaScript/CSS，并同步版本、integrity 与许可证；不要修改压缩后的第三方源码。

## 终端命令记录

Ghostty 的 macOS arm64、arm64e、x86_64 静态库由 `libghostty-spm/Ghostty.ref`
固定的上游源码和 `Patches/ghostty/` 内补丁重建。`0012-command-records.patch` 添加
有界 OSC 133 命令元数据、原生 tracked-pin 定位及 C 接口；其余平台仍使用 storage.1.3.7
的原始 slices。macOS 重建保留固定库中未修改的 Metal shader payload（SHA-256
`ef09de8917aaa15f0ebb4847555234b10f938c04d8e17457fe3c90d80a5a2e9d`）。
`Script/build-platform.sh <source> macos <output>` 可重建 macOS 库，产出库与头文件须一起
替换对应 slice。Ghostty 上游许可证与 Swift 包许可证保留在 `libghostty-spm/` 中。

`0013-shape-preedit-graphemes.patch` 保留预编辑中的组合重音、emoji 变体选择符与 ZWJ
序列，并复用终端字形塑形和颜色图集。预编辑不写入 PTY 或终端 grid；右边缘先左移，
超过整行时只裁切完整字素。macOS 三个 slices 均包含此补丁，C 头文件接口不变。

macOS arm64e slice 还包含 TLS 解析器和 Metal Block 的指针认证修复。
`Script/convert-archive-arm64e.py` 根据 TLS relocation 改写解析器调用；
`Patches/arm64e/` 在 Block 交给系统时按最终地址签名，并为 Zig 同步调用转换函数指针。
`python3 mac/tests/test_ghostty_arm64e.py` 在无窗口后台进程验证 TLS、Block 复制释放，
以及三个 macOS 架构的终端创建、预编辑、Metal 呈现和销毁，临时产物会自动清理。

Alacritty core 和 VTE 从固定 crates.io 版本复制，改为桥内的 path 依赖，remote 也复用同一
源码。改动说明见各自 `ZSHELL_PATCHES.md`；core 保留 Apache-2.0，VTE 保留 MIT 和
Apache-2.0。命令锚点随已有 grid reflow 移动，清除或覆盖输出后失效；没有新增第二套
VT 解析器或终端渲染器。

## swift-markdown / swift-cmark

swift-markdown 最初以 `XCRemoteSwiftPackageReference` 固定 revision 引入（Markdown 预览），
每次解析包图都会访问 github.com。现已把 pinned revision 的完整源码复制进
`swift-markdown/` 与 `swift-cmark/`（不含 .git），`swift-markdown/Package.swift` 的
swift-cmark 依赖改写为 `.package(path: "../swift-cmark")`，并移除了未使用的
swift-docc-plugin 远程依赖。工程内 `Markdown` 产品依赖指向 `Vendor/swift-markdown`
本地包引用，`Package.resolved` 因此删除（包图已无远程源）。

另外，SwiftPM 的 manifest 解析、Swift 宏展开（swift-plugin-server）与用户脚本阶段都会在
xcodebuild 之下嵌套 sandbox-exec。在已被 seatbelt 沙箱包裹的进程里（代理 shell、CI runner、
Homebrew 等），macOS 以 `sandbox_apply: Operation not permitted`（EPERM）拒绝嵌套，构建随之
以 "Could not resolve package dependencies" 失败。`mac/Makefile` 会自动探测这种情况，仅在
命中时为 xcodebuild 追加 `-IDEPackageSupportDisableManifestSandbox=1`、
`OTHER_SWIFT_FLAGS=-disable-sandbox` 与 `ENABLE_USER_SCRIPT_SANDBOXING=NO`（三者均为
xcodebuild 官方支持的设置）；正常终端探测通过，不追加任何参数。

升级方法：从上游 swiftlang/swift-markdown、swiftlang/swift-cmark 检出新 revision 覆盖这两个
目录（cmark 需与 markdown 要求的 gfm 分支一致），重新改写 manifest 中的 path 依赖，更新上表
revision 后提交。

## Sparkle 发布工具

`Sparkle/bin/` 内的 `generate_appcast`、`sign_update`、`generate_keys`、`BinaryDelta`
取自同一个 2.11.1 发布包。Sparkle 改为仓库内 binary target 后，Xcode 不再把 SPM
artifact 解包到 DerivedData，`scripts/generate-appcast.ts` 原有的 DerivedData 回退路径
因此失效；`Makefile` 默认导出 `SPARKLE_BIN` 指向这里，让发布脚本继续找到工具。
