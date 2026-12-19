# Minis 内置原生编译器：后续增量（源码候选 v0.4）

## 本次做的是真正源码接入

不是 Dylix Remote / MCP：在 OpenMinis iOS App 源码内新增 Foundation 编译核心、原生 `minis-compiler` 命令、iSH offload 注册、逐次构建确认、会话工作区映射、Xcode 构建资源阶段。Clang cc1 / Mach-O LLD 调用的是打包进 App 并签名的 Dylix 固定版本工具链，不执行 guest Linux clang，也不访问局域网服务。

固定基线：OpenMinis `91901db77349579890c2449d607a19e93caf5274`；Dylix `38b95e3c7a6315b6fab30d4a265132bc5dc24c4a`。原有 Dylix Remote 配置未移除，也不被本次编译器依赖。

## 范围与尚未完成

- 当前源码范围：arm64、显式许可的 iPhoneOS SDK 16.4 和/或 26.0，可按版本存入同一 App bundle；每个项目配置选择一个目标 SDK，无隐式 fallback。SDK 16.4 支持 C / C++ / Objective-C / Objective-C++。SDK 26.0 的 C/Objective-C 可单独编译；C++/Objective-C++ 只有同时打包 SDK16.4 并使用其 libc++ 兼容头集时才允许，仍缺少真实 Clang14/SDK26 设备构建验证。源码预置/打包脚本已有显式多 SDK 参数与合成资源测试，但实际 SDK 文件不会下载或默认包含在发行包中。
- Logos：已加入可选 Perl 5.34 + Theos Logos 预处理接口，默认关闭；当前源码接收 `.x/.xm`、校验 generator，并在常规编译前调用预处理器。仅有 Linux Perl 5.40.4 生成输出 smoke test；**嵌入式 Perl 5.34 未运行，Xcode/iOS 构建未验证**。
- **完整 YuMengDY 工程可静态审计**：项目 SDK26、最低部署15.0、arm64、293 源文件（含170 `.xm`）、543 项树目，rootless 包。引擎现在可将 `layout/` 文件树和受限 `resources: [{source,destination}]` 映射纳入 Deb，并保存普通文件执行位；新增 `weakFrameworks` 支持对应 `-weak_framework`。重要：YuMengDY 当前 `MobileCompiler.json` 未将 AVFAudio 标为弱链接（其 Theos Makefile 中有 `-weak_framework AVFAudio`），需要在该清单中显式加 `weakFrameworks: ["AVFAudio"]` 才会匹配原语义；没有通用自由格式 `LDFLAGS` 透传。新增 `fixtures/native-compiler/plugin-demo/` 覆盖 Logos、三种 scheme、layout 与映射资源，但只是输入静态样板。该代码不代表 YuMengDY 已编译、Deb 已在设备安装或插件能运行。详见 `docs/FULL_PORT_CONFIG_ACCEPTANCE.md` 与 `docs/NATIVE_COMPILER_AGENT_WORKFLOW.md`。
- **尚未得到可安装 Minis IPA。** 当前设备的 Alpine/iSH 没有 Xcode/Swift 原生应用构建链；需要 macOS/Xcode 按上游构建说明重新构建、签名和安装。已安装的 Minis 没有被热修改。
- 上游 `BUILDING.md` 写有 iOS26.2，但核对当前 `project.pbxproj`，主应用 Minis 三个配置的最低部署均为 iOS16.0；26.2 对应测试目标。构建所用 SDK/Xcode 与部署目标不同。此修改版在 iPadOS18.7.8 或其他设备上的安装和运行兼容性仍未验证。

## 如何构建修改版

先看 `docs/NATIVE_COMPILER_BUILD.md`，以及上游 `BUILDING.md`。需先完成原本的 iSH/FFmpeg 等依赖构建；只修改源码不会补齐那些依赖。

编译器 payload 为显式 opt-in：获取脚本锁定并校验的工具链，提供有权使用的 iPhoneOS SDK16.4 和/或 26.0（若针对 SDK26 构建 C++/ObjC++，还需 SDK16.4 libc++ 兼容头）；按说明配置版本化 SDK 路径并开启 Xcode `MINIS_NATIVE_COMPILER_ENABLED`。Apple SDK、工具链二进制与账号凭据不在本源码归档中。

`scripts/native-compiler/build_compiler_app.py` adds a fail-closed Compiler-edition `.xcarchive` wrapper for macOS/Xcode. It requires an explicitly licensed SDK16.4 plus the hash-verified Logos/Perl toolchain; it does not download, make an IPA, install or inject. See `docs/NATIVE_COMPILER_EDITION.md` for dry-run and archive commands. The Alpine validation shell does not expose `minis-compiler` or `xcodebuild`; whether an installed iOS app has the local compiler must be checked inside that app with `minis-compiler status`. Source edits do not activate the compiler in any already-installed app.

修改版安装后：

```sh
minis-compiler status
minis-compiler build --project /var/minis/workspace/<project>
```

每次构建需要确认；无工具链/SDK时应如实返回 unavailable。输出日志、报告和产物写入本会话工作区。可用最小 `fixtures/native-compiler/minimal/` 手动进行首轮设备验证。

## 本地验证

- 本地源码验证矩阵共 11 项全部通过：构建集成 20/20、移植契约/项目清点 9/9、Deb 包装静态安全 12/12、编译器源码断言 32/32（含 Apple arm64 目标语法）、Compiler-edition 包装器单测 8/8、插件样板/prompt 静态检查、Pinned toolchain hash 检查、Python `py_compile`、Deb Objective-C Apple arm64 严格语法和 unstaged `git diff --check`。报告为 `validation-v0.4/VALIDATION.json`。这些均不是实际插件编译：Xcode `.xcarchive`、Swift/XCTest、iOS 内嵌 Perl/LLVM14 运行、YuMengDY 全量编译、Deb 安装、注入、信任接纳及插件行为均未验证。

## 安全与许可

- 原生编译器并非隔离沙箱。即使项目路径受限，源代码的绝对 include 等仍可能读取 Minis 原生进程能访问的文件；仅编译可信项目。
- LLVM 在进程内崩溃/abort 可结束 Minis。后台线程和串行锁不是进程级容错；不支持安全硬取消。
- 不加载或运行新生成 dylib；不安装/注入到其他 App。
- 保留 GPLv3 / Dylix GPLv3-or-later 和第三方许可；Apple SDK 原有条款独立适用。源码包不含配对 Cookie、API Key 或 SDK。
