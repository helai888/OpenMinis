# Full-port configuration and SDK26 acceptance contract

Status: **project manifest inventory, engine source integration, a Logos/package fixture, and static checks only; no real YuMengDY compile or app/runtime claim.** The engine selects validated SDK16.4/26.0 roots, accepts 512 sources and a 1024-entry snapshot, handles `debug`, and can pass `.x/.xm` through an opt-in Logos/Perl API. The Xcode bundler accepts explicit single/dual SDK roots. Package requests have an integrated bounded path for three schemes: strict `packageSchemes`, root-level control/filter, scheme-specific ad-hoc links, page-hash verification, `layout/` payload trees and explicit project-relative resource mappings. `weakFrameworks` maps to `-weak_framework`; no free-form `LDFLAGS` is accepted. The fixture checks inputs only. Embedded Perl5.34, SDK26 C++ and actual Xcode/device execution remain unvalidated. Do not describe YuMengDY as built.

## Desired configuration contract

The full-port implementation must consume the project's `MobileCompiler.json` as the source of truth (with Studio defaults applied only to omitted fields), preserve/validate rather than silently drop supported upstream fields, and report unsupported fields with actionable errors.

| Field/behavior | Acceptance requirement |
|---|---|
| `sdkVersion` | Accept exact supported selections `16.4` and `26.0`; reject malformed/unknown versions. Resolve the selected SDK directory and verify its SDKSettings version before invoking Clang. |
| `deploymentTarget` | Parse numeric dotted versions (not lexical string comparison); require >= 15.0 and <= selected SDK. Include boundary and malformed cases for both SDK selections. |
| `cpuArchitecture` | Validate supported `arm64` and `arm64e` choices only where toolchain/linker support is proven; never silently rewrite an arm64e request to arm64. |
| packaging | The source accepts `package`/`exportDylib`, `packageSchemes` (`rootless`, `rootful`, `roothide`), `weakFrameworks`, `layout/` and explicit `resources` mappings; emits scheme-specific archive paths only after ad-hoc signature page-hash gates. Remaining acceptance evidence: real LLD14 linked output, inspect a generated archive, verify each mapped runtime file is complete and paths are collision-free, and test per-scheme artifacts. Static API/XCTest source fixtures do not prove these. |
| Logos | Preserve `logosGenerator` (`internal`, `MobileSubstrate`, `libhooker` as upstream allows), compile `.x/.xm` through matching generator before C/ObjC compile, and fail on missing/unsupported generator. |
| SDK26 C++ | SDK26 remains the target sysroot/platform-header/link-stub set; when C++/ObjC++ sources are requested, require a separately validated SDK16.4 libc++ compatibility root and fail closed if absent. This mirrors the upstream Clang14 workaround but still requires real SDK26/LLVM14 device tests. |
| target/link flags | Assert selected SDK + deployment target reach compile and link target triples; architecture macros (`__arm64__`, `__arm64e__` where applicable), `-target-cpu`, sysroot, framework search/link flags, and Dylix subframework flags are consistent. |
| sources | Validate project-relative paths, regular files, allowed source extensions and duplicate rejection. Remove arbitrary 64-source ceiling only with bounded total input/file-size safeguards; report ignored/unlisted files. |
| YuMengDY | Inspect the full project manifest and all sources (not a hand-picked subset); count and classify files, identify Logos, flags, packages, includes, subframeworks, and make/preprocessor dependencies. Acceptance requires all declared compile units accounted for and final artifact/link/package verification. |

## Actual YuMengDY inventory (analysis, not a build)

Found the full tree at `/var/minis/workspace/reverse_autoplugin/YuMengDY`. Its real `MobileCompiler.json` SHA-256 is `991a26720d9a4c14ae32eb3d422261e5b863737354bdd61cff375fe5783c7b7c`; the inventory command `python3 scripts/native-compiler/test_full_port_contract.py --project-root <YuMengDY-root>` confirmed all 293 declared source paths exist, with no duplicate source entries. Types: 170 `.xm`, 117 `.m`, 4 `.mm`, 2 `.c`. Manifest: SDK 26.0, deployment 15.0, arm64, `optimization: debug`, internal Logos, ARC on, package + dylib export, rootless, 43 include directories, 17 frameworks, library `z`, define `__IPHONE_OS_VERSION_MIN_REQUIRED=150000`, warning flag `-w`. The Makefile independently specifies arm64, internal Logos and the same framework list.

The native engine now accepts `packageSchemes` and `package: true` only with strict package metadata: root-level `control`, exactly one filter plist, and supported scheme values. When creating a Deb it automatically collects regular files from `layout/` and supports explicit project `resources` mappings; the sample fixture statically checks both paths. The project still has 170 Logos sources: preprocessing only runs when the optional Perl/Logos app integration is enabled and runtime preflight succeeds. The 293-source count is within the current 512-source cap, and 543 project entries are within the 1024-entry snapshot cap. SDK26 C++/Objective-C++ additionally needs SDK16.4 compatibility headers in the App bundle. The exact App-bundle SDK resources still must be explicitly supplied and licensed. This inventory is not a compiled project: no YuMengDY source unit or generated package has been built.

The local SDK26 code in Dylix `SDKResources.m` accepts 16.4/26.0, checks extracted `SDKSettings.plist` version and archive digest, and its build path applies an SDK26 C++ header compatibility fallback to SDK16.4 while retaining SDK26 platform headers/link stubs. Dylix `main.m` also adds SDK26 target macros and `System/Library/SubFrameworks`, and runs embedded Perl/Logos before compiling generated `.m`/`.mm`. These are source-level upstream references only; no assertion is made that SDK26 C++ compatibility succeeds under this port's LLVM14 or that Apple SDK content is available/licensable in this environment.

## Acceptance matrix / required evidence

1. Config parser: valid SDK 16.4 and 26.0; missing fields/default inheritance; wrong JSON types; unknown keys; invalid SDK; deployment boundaries (`15.0`, SDK max), below/above bounds, malformed and numerically tricky versions (`16.10`).
2. Architecture and package schema: arm64/arm64e; unsupported architecture; each package scheme; empty, duplicate, invalid scheme arrays; combinations of package/export flags.
3. Source enumeration: `.c`, `.cc`, `.cpp`, `.cxx`, `.m`, `.mm`, Logos `.x/.xm`; duplicate, empty, missing, path escape, symlink/nonregular file, large project (>64 units). Ensure Logos preprocessing is ordered before compilation.
4. SDK/flags: both SDK roots and SDKSettings mismatch/missing files; compile and link argv for each SDK/target; target macros and framework/subframework flags; SDK26 C++ standard and representative libc++ headers. No Apple SDK binaries/content may be fabricated and treated as proof.
5. Full project: YuMengDY manifest is the actual project manifest; every source and build setting is analyzed; run build, link, package, inspect Mach-O architecture/install-name/dependencies and package metadata. Capture exact source count and artifacts. Do not claim runtime/injection success absent device tests.
6. Safety/regression: SDK16.4 minimal fixture remains valid; malformed config rejects before tool invocation; unsupported feature never silently downgrades; SDK licensing/user-supplied provenance is honored; errors and reports identify SDK/architecture/deployment.

## Integration checklist for main

- Keep the package path tied to validated `LC_ID_DYLIB`, `LC_RPATH`, ad-hoc CodeDirectory page hashes and package layout. Only regular files from the immutable snapshot can be packaged from `layout/` or explicit mappings; archive building does not verify semantic resource completeness.
- Add acceptance tests against the real config parser/argv builder for boundary and malformed deployment values, include/link flags, Logos disabled/enabled, and SDK26 C++ with and without the SDK16.4 compatibility root. Do not treat synthetic file fixtures as proof of Apple SDK compatibility.
- Keep project tree/user SDK input handling bounded and licensed. No Apple SDK binary should be committed to the source release; SDK settings must feed the build rather than merely appearing in UI/config.
- Run static/synthetic tests and macOS/Xcode/device tests separately. This environment can report only source-level/host cross-target evidence, not native iOS runtime compatibility.
