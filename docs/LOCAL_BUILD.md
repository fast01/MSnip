# 本地构建与打包（旧工具链 / CLT 16.4 + SDK 15.5）

> 记录本机没有 Xcode 和新 SDK 时，如何把 MSnip 构建、签名、打包成可用的本地 `.app`；
> 以及本次功能优化与一路踩到的坑和解决办法。

## 1. 本次功能优化（代码改动）

分支 `feat/cursor-and-selection-bar-position`，在以下文件：

### 1.1 截图保留光标指针

- **`Sources/MSnip/Config/AppConfig.swift`**：新增 `keepCursorInScreenshot: Bool = false`
  （CodingKeys + 宽松解码 + 编码）。
- **`Sources/MSnip/Capture/ScreenCapturer.swift`**：
  `captureAllScreens(showsCursor:)` / `captureScreen(displayID:showsCursor:)` /
  `captureScreens(_:showsCursor:)` / `captureViaScreenCaptureKit(screens:showsCursor:)`
  增加 `showsCursor` 参数；SCKit 路径按参数设置 `cfg.showsCursor`（原先硬编码 `false`）。
  CoreGraphics 兜底路径（`CGDisplayCreateImage`）没有公开光标开关，保持不含光标。
- **`Sources/MSnip/App/AppController.swift`**、**`AppSessionActions.swift`**：
  区域截图、全屏截图、重截三处抓屏传入 `config.keepCursorInScreenshot`。
- **`Sources/MSnip/Settings/SettingsGeneralTab.swift`**：基础卡片 8→9 行，在
  「截图时自动识别」下方插入「截图时，保留光标指针」开关，后续行号顺延。
- **`Resources/en.lproj/Localizable.strings`**：新增英文译文。

### 1.2 划词工具条六方位 + 偏离距离

- **`Sources/MSnipCore/SelectionBubblePolicy.swift`**：
  - 新增 `SelectionBubbleAnchor` 枚举（`topLeading/topCenter/topTrailing/bottomLeading/
    bottomCenter/bottomTrailing`，标题「上左/上中/上右/下左/下中/下右」）。
  - `SelectionBubblePlacement.frame(...)` 增加 `anchor:` 与 `offset:` 参数（默认
    `.topCenter`、`defaultOffset = 8`）；按六方位计算候选原点，保留「有选区时贴近松手
    端、不遮挡多行选区」以及屏幕内 clamp 逻辑。
- **`Sources/MSnip/Config/AppConfig.swift`**：新增 `selectionBubblePosition`（默认
  `.topCenter`）、`selectionBubbleOffset`（默认 8，`clampedSelectionBubbleOffset`
  夹到 0–200）。
- **`Sources/MSnip/Translation/SelectionBubbleController.swift`**：新增
  `placementAnchorProvider`/`placementOffsetProvider`，`showBubble` 传给
  `SelectionBubblePlacement.frame`。
- **`Sources/MSnip/App/AppSessionActions.swift`**：接上上述 provider。
- **`Sources/MSnip/Settings/SettingsTranslateSection.swift`**、
  **`SettingsOCRAndLatexTab.swift`**：划词卡片新增「划词工具条位置」六段单选 +
  「工具条偏离光标距离」数值步进（0–200）；随「选中文字后显示划词工具条」开关显隐。

### 1.3 NSGlassEffectView 条件编译

- **`Sources/MSnip/System/GlassSurfaceBackdrop.swift`**：用编译标志
  `MSNIP_NO_NATIVE_GLASS` 包住 4 处：
  - `installNativeLiquidGlass` 里的 `NSGlassEffectView`
  - `configureNativeGlass` 整个方法
  - `updateExistingChildren` 里的 `gv as? NSGlassEffectView`
  - `usesNativeLiquidGlass()` 在定义标志时返回 `false`（回退 `NSVisualEffectView`）
  - 不定义标志（CI / Xcode 26）时行为完全不变。

### 1.4 本地构建脚本（不影响原脚本）

- **`scripts/bundle-local.sh`**：`bundle.sh` 的本地版，默认 release 瘦身 + 本机证书签名
  （默认 PingPlace）+ 跳过原生玻璃 + 源码 strings；支持 `--arch` / `--debug` /
  `--release` / `--adhoc` / `--native-glass` / `--sign`。
- **`scripts/install-local.sh`**：把 `dist/MSnip.app` 装到 `/Applications` 并启动；
  `--rebuild` 时调 `bundle-local.sh`。
- 原 `scripts/bundle.sh` / `install.sh` / `release-build.sh` **保持零改动**。

---

## 2. 本地构建的环境背景

| 项目 | 值 |
|---|---|
| 工具链 | Command Line Tools 16.4（无 Xcode） |
| Swift 编译器 | 6.1.2（`swift-frontend`） |
| macOS SDK | 默认 15.5（目录里还有 13.3 / 14.4 / 14.5 / 15.2，都早于 26） |
| 代码签名证书 | 本机自签 `PingPlace`（`security find-identity` 可见） |

## 3. 踩到的坑与解法

### 坑 1：`swift build` 报 `Invalid manifest` / `Undefined symbols ... __allocating_init`

**现象**：连 hello-world 级 SwiftPM 包都编译失败，链接 `Package.swift` 清单时缺
`PackageDescription.Package.__allocating_init(...)` 符号。

**根因**：CLT 16.4 自带的
`/Library/Developer/CommandLineTools/usr/lib/swift/pm/ManifestAPI/libPackageDescription.dylib`
是 Swift 5 风格（`__allocating_init` 入口），与 `swift-frontend` 6.1.2 期望的
Swift 6（`Tj`/`Tq` 入口）接口不匹配——**CLT 安装本身不配套**。

**排查要点**：
- 不能只换 dylib。系统 ManifestAPI 里是**文本 `.swiftinterface`**；swiftc 加载文本接口
  生成 `__allocating_init` 引用，加载**二进制 `.swiftmodule`** 才用 `Tj`/`Tq`。
  所以要同时放**二进制 swiftmodule**并清掉/覆盖旧 interface。
- 旧 `swift-6.1.2` 源码可自行编译出配套库：`swiftpm` 仓库 `Sources/PackageDescription`
  （17 个文件，仅依赖 Foundation，不依赖 swift-syntax），用
  `-package-description-version 999.0 -enable-library-evolution -O` 编译。
- 必须 fat（arm64 + x86_64）；swiftmodule 是单架构数据文件，**不能 lipo**，按
  `arm64-apple-macos.swiftmodule` / `x86_64-apple-macos.swiftmodule` 分别放。

**最终解法**：自编 fat `libPackageDescription.dylib` + 双架构二进制 swiftmodule 替换系统
ManifestAPI 里的旧文件（原件已备份，见 §4）。替换后 `swift build` 能正常编译清单。

### 坑 2：`NSGlassEffectView` 报错 `cannot find type`

**现象**：主程序编不过，`GlassSurfaceBackdrop.swift` 找不到 `NSGlassEffectView`。

**根因**：这是 macOS **26.0** 引入的 API，本机所有 SDK（≤15.5）都没有。换更老 SDK 更不行。

**解法**：加 `MSNIP_NO_NATIVE_GLASS` 条件编译，本地构建定义它、走 `NSVisualEffectView`
回退；CI / Xcode 26 不定义、保持原生玻璃。

### 坑 3：`codesign` 报 `main executable failed strict validation`

**现象**：release 构建成功，签名时被拒。

**根因（关键发现）**：不是链接器标志，是 `bundle.sh` 里的**完整 `strip`** 在旧工具链下
把 `__LINKEDIT` 的 `fileoff` 改到文件尾之外（`fileoff > 文件大小`），二进制结构被破坏，
codesign 严格校验必然拒绝。逐个验证过 `-internalize-at-link`、`-no_function_starts`、
`-objc_stubs_small`、`-dead_strip`、`-exported_symbol _main`、`-Osize`、
`-disable-reflection-metadata`、`-cross-module-optimization`——**单独或组合都不会**
产生空 `__LINKEDIT`，且都能正常签名。

**解法**：
- **完全不 strip**（不完整 strip、也不用 `strip -S`）：见坑 3b，`strip -S` 也会导致启动失败。
- release 优化标志全部保留（不再为了签名而放弃瘦身）。

### 坑 3b：`strip -S` 能签名但启动被 SIGKILL（AppleSystemPolicy 拒绝）

**现象**：先按坑 3 的解法用 `strip -S`，app 签名 `valid on disk`、`spctl accepted`，但
`open` 报
`RBSRequestErrorDomain Code=5 "Launch failed." / NSPOSIXErrorDomain Code=153 "Launchd job spawn failed"`；
直接跑二进制 0.004s 就被杀（exit 137 = SIGKILL）。

**排查**：
- 系统日志：`log show --predicate 'eventMessage CONTAINS "MSnip"'` 看到内核
  `(AppleSystemPolicy) ASP: Security policy would not allow process: <pid> <path>`。
- 隔离变量：PingPlace 签名的 hello-world 能跑；11MB 裸 release 能跑；同一二进制加
  `strip -S` 后就 SIGKILL；**完整瘦身标志但不 strip** 能跑（4.2MB）。→ 元凶是 `strip -S`。
- `strip -S` 只删调试符号却破坏了该工具链二进制，被内核安全策略拦截，签名校验查不出。

**解法**：**不做任何 strip**。完整瘦身标志 + 不 strip 仍有约 4.2MB，只比 strip -S 多
约 130KB，却能正常运行。

### 坑 4：本地 release 体积 11MB，远大于官方 3.6MB

**根因**：早期为绕开坑 3 的签名失败，把 `bundle.sh` 的 release 瘦身标志全去掉了。

**解法**：保留全部 release 瘦身标志、不做 strip。体积变化实测：

| 阶段 | 二进制大小 | 可运行 |
|---|---|---|
| 裸 release（无瘦身标志、无 strip） | 11.1 MB | ✓ |
| + 全部 release 瘦身标志（不 strip） | **4.2 MB** | ✓ |
| + 上述标志再 `strip -S` | 4.1 MB | ✗ SIGKILL |
| 官方发布包（Xcode 26 全流程） | ~3.6 MB | ✓ |

与官方差约 0.5MB（本地化未做 indexed 打包等），功能等价。

### 坑 5：其它环境限制与 CI 状态

- **3 个既有测试文件 type-check 超时**：`ScrollViewTrackerTests.swift:460`、
  `ScrollPanelCoverageTests.swift:230`、`ScrollPageEffectsTests.swift:210`。旧和新的
  Swift（6.1.2 与 CI 的 Swift 6.2 / Xcode 26.0.1 与 Xcode 27）都会报
  `the compiler is unable to type-check this expression in reasonable time`——`swift build`
  会连带编译测试 target，因此本地 `swift build` 与 GitHub CI 的 `swift build + MSnipTests`
  都在这一步失败。**本次未修改这些测试**；上游 `xy-tuoren/MSnip` 的 main 同样失败（其最新
  commit 还临时把 CI 的 `xcode-27` 换成 `macos-26`）。解法方向（未实施）：把超时的长表达式
  拆成显式类型 `let` 中间变量（编译器报错本身也这么建议）。`bundle-local.sh` 因用
  `swift build --product MSnip` 只编主 target，不受影响。
- 无 Xcode，无法本地跑完整 `bundle.sh`（release 流程会碰坑 3）。

## 4. CLT ManifestAPI 的改动与恢复

为修坑 1，替换了系统目录
`/Library/Developer/CommandLineTools/usr/lib/swift/pm/ManifestAPI/` 下的 dylib 与
swiftmodule。备份集中在 `~/Downloads/MSnip-CLT-backup/`：

| 文件 | 用途 |
|---|---|
| `original-ManifestAPI/` | 原始 CLT dylib + swiftmodule |
| `new-fat-libPackageDescription.dylib` | 自编 fat 库（arm64+x86_64） |
| `new-swiftmodule/` | 自编双架构 swiftmodule/swiftdoc |
| `msnip-restore-clt.sh` | 一键恢复原始状态 |
| `msnip-install-new-clt.sh` | 一键装回新版 fat 库 |

**注意**：原始 CLT 自带的 `*.swiftinterface` 文本接口在调试时被删、未单独备份；需要时重装
CLT（`xcode-select --install`）找回。恢复后系统回到「原始 dylib + 无 swiftmodule」等价
状态，不影响其他功能。

## 5. 本地构建用法

```bash
# 本地 release 包（PingPlace 签名，约 4.4MB）
bash scripts/bundle-local.sh --arch arm64

# 本地 Debug 包（可签，约 22MB）
bash scripts/bundle-local.sh --debug --arch arm64

# 构建并安装到 /Applications
bash scripts/install-local.sh --rebuild
```

产物在 `dist/MSnip.app`。`--arch x86_64` 可在 Apple 芯片上交叉构建 Intel 包（需对应
工具链支持，本地未实跑）。

## 6. 本地 vs CI 对照

| 项 | 本地 `bundle-local.sh` | CI `bundle.sh` |
|---|---|---|
| 工具链 | CLT 16.4 + SDK 15.5 | Xcode 26/27 + 新 SDK |
| 原生液态玻璃 | 跳过（回退 `NSVisualEffectView`） | 原生 `NSGlassEffectView` |
| 本地化 | 原始 `.strings` | indexed（`__msnip_l10n` + lzma） |
| strip | 不 strip | 完整 `strip`（新工具链下正常） |
| 签名 | PingPlace（本机自用） | ad-hoc / Developer ID + 公证 |
| 体积 | ~4.4 MB | ~3.6 MB |
