# Native compiler edition: in-process Dylix-style plugin workflow

The Minis app contains an optional in-process Clang cc1/LLD engine for trusted local arm64 dylib projects; it does not send source to Dylix Remote. The installed app must actually bundle and enable `minis-compiler` plus the pinned toolchain, optional Logos/Perl runtime and licensed iPhoneOS SDK resources. The source checkout alone is not an enabled compiler. The compiler CLI builds a project into a validated `.dylib`, and with `package: true` can also create selected-scheme `.deb` outputs. It does not install, inject or execute them.

Supported target SDKs are 16.4 and 26.0; SDK26 C++/Objective-C++ additionally requires the SDK16.4 libc++ compatibility headers. Logos/Perl preprocessing is optional and still requires device verification. Deb builds require root-level `control` and one filter plist; resource files under `layout/` are included, and explicit `{source,destination}` entries in `resources` map other project files into the package. `weakFrameworks` expresses Theos `-weak_framework` linkage; if a framework appears in both arrays it is linked weakly. Every build requires the in-app approval, and output claims require the actual report/log and hashed validated artifact.

Source baseline: OpenMinis `91901db`; Dylix `38b95e3c7a6315b6fab30d4a265132bc5dc24c4a`. This is source integration, **not a verified iOS application build**. macOS/Xcode, SDK license review and device validation are still required. The actual pinned PBX Minis app target configurations (Debug, Release, Release-AppStore) set `IPHONEOS_DEPLOYMENT_TARGET=16.0`; host build SDK/Xcode requirements are separate from the app's minimum OS, compiler target SDK, and generated dylib deployment target. This patch does not prove iPadOS runtime compatibility.

## Default build: no extra dependencies

`MINIS_NATIVE_COMPILER_ENABLED = NO` on all three Minis configurations (Debug, Release, Release-AppStore). The new Objective-C engine/offload and Swift bridge sources are compiled, but no compiler frameworks or resources are required to build/launch the ordinary app. `+capabilities` reports unavailable when resources are missing. The default phase exits without Python, network access, or a toolchain install. Existing project/dependency setup requirements are unchanged.

`ios_system` native TLS uses its **pinned compiler-visible header** and direct framework linkage; manually calling Darwin TLV descriptor thunks is not used. LLVM/clang/lld and non-TLS ios_system entry points remain dynamically resolved. The Xcode settings map `MINIS_NATIVE_COMPILER_ENABLED=YES` to the numeric C preprocessor definition `MINIS_NATIVE_COMPILER_ENABLED=1` **only** for `[sdk=iphoneos*][arch=arm64]`. That same condition adds the framework search path `$(MINIS_NATIVE_COMPILER_TOOLCHAIN_ROOT)/Vendor/ios_system.xcframework/ios-arm64` and `-framework ios_system`. The switch must be `YES`, not a raw numeric build-setting value. Default `NO`, Simulator, and non-arm64 builds map to macro `0`, empty compiler framework search/link additions, and an unavailable capability; no compiler framework installation is needed. `$(inherited)` preserves existing preprocessing settings, including Debug definitions. Simulator intentionally remains unsupported; the pinned compiler does not provide an arm64 simulator slice.

The installer migrates earlier versions of this integration as well as fresh project graphs. All optional settings apply to the **Minis app target only**. The required real pinned header is `build/native-compiler/toolchain/Vendor/ios_system.xcframework/ios-arm64/ios_system.framework/Headers/ios_system.h`; do not substitute a hand-written TLS descriptor ABI.

`src/ios/Minis.xcodeproj/project.pbxproj` already contains the source graph and **Bundle Optional Native Compiler** phase on the Minis app target only. Its source references use `SOURCE_ROOT`, so grouping does not change filesystem resolution. The phase runs after ordinary framework embedding and before Xcode's final app signing. Extensions and test targets do not receive compiler assets. To reproduce these edits on the original baseline after copying the new sources:

```sh
python3 scripts/native-compiler/install_project.py
python3 scripts/native-compiler/test_integration.py
```

The installer is idempotent, does not download dependencies, checks filenames and parses OpenStep syntax before writing. Do not run it against an unrelated project and assume the target IDs match.

## Optional Logos/Perl preprocessing (explicit opt-in)

The optional Logos path is disabled by default. To build it into the **Minis app target only**, provision and verify the pinned Perl slice with `--with-logos`, then set both compiler and Logos switches to `YES`. `MINIS_NATIVE_LOGOS_ACTIVE` resolves to `YES` only for an `iphoneos` arm64 build; the framework search/link additions are otherwise empty. The Xcode phase forwards `MINIS_NATIVE_LOGOS_ENABLED` as `--logos-enabled`. The Perl XCFramework is installed from the pinned toolchain archive, not checked into the source distribution.

```sh
python3 scripts/native-compiler/native_compiler.py provision \
  --archive /absolute/path/Dylix-toolchain-v1.tar.gz --with-logos
python3 scripts/native-compiler/native_compiler.py check --with-logos
xcodebuild -project src/ios/Minis.xcodeproj -scheme Minis \
  -configuration Debug -sdk iphoneos -destination 'generic/platform=iOS' \
  MINIS_NATIVE_COMPILER_ENABLED=YES MINIS_NATIVE_LOGOS_ENABLED=YES \
  MINIS_NATIVE_COMPILER_SDK_ROOT=/licensed/path/iPhoneOS16.4.sdk \
  MINIS_NATIVE_COMPILER_ACCEPT_SDK_LICENSE=YES build
```

`MNCLogosPreprocessor.[hm]` is in the app Sources graph. In the current source tree the compiler accepts `.x/.xm` inputs, validates `logosGenerator` (`internal`, `MobileSubstrate`, or `libhooker`), invokes `MNCLogosPreprocessSource` before the ordinary compile steps, and passes generated `.m/.mm` inputs onward. This is source-level integration only: no Xcode build or iOS device run has verified the embedded Perl 5.34 framework or Logos output in Minis. A separate Linux smoke test generated Logos C/Objective-C output with host Perl 5.40.4; that does **not** exercise the embedded Perl 5.34 runtime.

The regular compiler switch is also required: enabling only `MINIS_NATIVE_LOGOS_ENABLED` does not enable the native compiler command. Simulator and non-device-arm64 builds do not link or bundle Perl. `check --with-logos` verifies the Perl framework files against the pinned lock and checks Logos/Perl resource manifests. The optional bundled app payload contains `NativeCompiler/Logos`, `NativeCompiler/Perl`, the resource manifest and notices, plus `Frameworks/perl.framework`.

## Audited optional provisioning

Run from the OpenMinis repository root. Python 3.9+ standard library only; no downloaded build scripts execute. First inspect the plan:

```sh
python3 scripts/native-compiler/native_compiler.py provision --dry-run
```

Pinned origin from Dylix `dependencies.lock.json` (copied verbatim to `Vendor/NativeCompiler/dependencies.lock.json`):

- URL: `https://github.com/yangokok886/dylix/releases/download/v1.0.3-open-source-build134/Dylix-toolchain-v1.tar.gz`
- Size: `82238091` bytes (approximately 82 MB).
- SHA-256: `8fd21764e9988d54bb24e356cfbd3093bac6c66825fd073ee9d38360bec9d6b4`.
- Compiler: holzschu LLVM/Clang/LLD 14.0.0; `ios_system` 3.0.5.

Prefer an existing offline archive:

```sh
python3 scripts/native-compiler/native_compiler.py provision \
  --archive /absolute/path/Dylix-toolchain-v1.tar.gz
python3 scripts/native-compiler/native_compiler.py check
```

Or explicitly authorize the pinned download:

```sh
python3 scripts/native-compiler/native_compiler.py provision --download
```

Provisioning is an explicit build dependency and the pinned archive must not be included in source releases. `Vendor/NativeCompiler/PerlFramework/` is a generated local artifact: `.gitignore` prevents staging it and `.gitattributes` marks its framework files `export-ignore` for Git source archives. The source retains only the pinned hashes in dependency/resource manifests; `provision --with-logos` extracts the framework from the user-supplied or explicitly downloaded archive. Without `--archive` or `--download`, provisioning fails closed. Default install root is `build/native-compiler/toolchain`; use `--install-root /absolute/path` on provision/check/bundle for an alternate destination. Existing installs are never overwritten: `check` verifies them; use a different destination if damaged.

Provisioning copies only the four compiler frameworks and archive `LICENSES` by default. With `--with-logos`, it additionally copies the pinned `perl.xcframework` device slice; no SDK is downloaded or copied by provisioning. All selected installed files are checked again before bundling. The device slices are selected from xcframework Info.plist, not guessed from simulator directory names. On macOS the bundle phase audits `otool -L`: system dylibs or the selected `@rpath` frameworks only; unknown dependencies fail rather than silently copying extra frameworks. The default path intentionally omits Perl; use the explicit Logos opt-in above when it is required.

## Licensed SDK: explicitly supplied, never fetched

**No Apple SDK is downloaded by these scripts, vendored here, or included in the source patch/archive.** Apple SDKs are not granted under OpenMinis/Dylix GPL. Possession of an SDK does not automatically grant redistribution rights. Independently review the applicable Apple SDK agreement and app distribution/signing rules. Do not copy Dylix's checked-out SDK into the source release ZIP.

The bundler accepts no SDK (SDK-less embedding), one explicitly supplied iPhoneOS SDK 16.4 or 26.0, or both. It never downloads or infers SDKs: each root must be provided by the build operator and pass validation against its exact `SDKSettings.plist` `Version`, `CanonicalName`, `DefaultProperties.PLATFORM_NAME`, required headers/stubs and (for 26.0) `System/Library/SubFrameworks`; SDK symlinks may not escape the root. Every supplied SDK requires `MINIS_NATIVE_COMPILER_ACCEPT_SDK_LICENSE=YES` after the operator independently reviews Apple terms and redistribution rights. The legacy `MINIS_NATIVE_COMPILER_SDK_ROOT`/`--sdk-root` still accepts one root (version is read from its metadata). For new Xcode builds, set `MINIS_NATIVE_COMPILER_SDK_16_4_ROOT` and/or `MINIS_NATIVE_COMPILER_SDK_26_0_ROOT`; the CLI also accepts repeatable `--sdk VERSION=PATH`. Supplied SDKs are copied only during that explicit app bundle phase to `NativeCompiler/SDK/16.4` and/or `NativeCompiler/SDK/26.0`. No SDK is copied into this source patch or downloaded by the scripts. SDK-less embedding remains allowed, but does not provide compilation capability. No requested SDK is substituted for another.

For SDK26 C++/Objective-C++ the engine requires both valid SDK26 and SDK16.4 roots: SDK26 is the target sysroot, while the engine uses SDK16.4 libc++ compatibility headers. With only SDK26 installed, its language capability is limited to C and Objective-C. This compatibility route is not device-validated. The engine does not modify or repair SDK contents.

On a suitably configured macOS checkout, a dual-SDK Xcode build can be requested as follows (omit either root setting when that SDK is not being bundled):

```sh
xcodebuild -project src/ios/Minis.xcodeproj -scheme Minis \
  -configuration Debug -sdk iphoneos -destination 'generic/platform=iOS' \
  MINIS_NATIVE_COMPILER_ENABLED=YES \
  MINIS_NATIVE_COMPILER_SDK_16_4_ROOT=/licensed/path/iPhoneOS16.4.sdk \
  MINIS_NATIVE_COMPILER_SDK_26_0_ROOT=/licensed/path/iPhoneOS26.0.sdk \
  MINIS_NATIVE_COMPILER_ACCEPT_SDK_LICENSE=YES \
  build
```

This is a documented command, **not a build performed here**. Existing Minis build/bootstrap prerequisites still apply. Optional overrides: `MINIS_NATIVE_COMPILER_TOOLCHAIN_ROOT=/absolute/install`, `MINIS_NATIVE_COMPILER_PYTHON=/absolute/python3`. For a compiler-enabled device build, the phase resolves exact `iphoneos16.4` through `xcrun` when the versioned root is `auto`; it never falls back to a newer SDK or downloads one. To use SDK26, pass an explicit licensed `MINIS_NATIVE_COMPILER_SDK_26_0_ROOT`; if an SDK26 build is selected, its exact root is validated. Do not combine the legacy single `MINIS_NATIVE_COMPILER_SDK_ROOT` with versioned roots. Missing enabled dependencies fail with an actionable error; default disabled builds remain unaffected.

The macOS bundler copies only the selected device `.framework` directories to the app's `Frameworks`, marks copied Mach-O binaries executable, then codesigns each with `EXPANDED_CODE_SIGN_IDENTITY` before final app signing. `CODE_SIGNING_ALLOWED=NO` permits an unsigned build artifact but does not make it installable. No compiler output is signed/loaded by this bundler. SDK files are inert resources, not runnable frameworks. Re-signing tools that mistake SDK static archives for executable code need separate validation; do not apply blanket executable signing to SDK resources.

To inspect a plan without copying/signing:

```sh
python3 scripts/native-compiler/native_compiler.py bundle \
  --enabled YES --platform iphoneos --archs arm64 \
  --app /tmp/Minis.app --dry-run
```

A verified provisioned toolchain is still required for enabled dry-run; no SDK is inferred. Disabling after an enabled build removes only payloads carrying this integration's ownership marker, preventing stale compiler shipping. A clean DerivedData rebuild is also appropriate. Cleanup of an existing marked payload needs Python even when disabled.

## Exact app resource contract

```text
Minis.app/
  Frameworks/{ios_system,libLLVM,clang,lld}.framework/...
  Frameworks/perl.framework/...       # only with Logos opt-in, device arm64
  NativeCompiler/
    manifest.json
    ClangResource/include/{stddef.h,stdarg.h,...}
    Logos/logos/...                    # only with Logos opt-in
    Perl/...                            # only with Logos opt-in
    Logos/resource-manifest.json        # only with Logos opt-in
    Notices/...
    SDK/16.4/...                       # only when explicitly supplied/licensed
    SDK/26.0/...                       # only when explicitly supplied/licensed
```

The current manifest includes `sdkVersions` (supported version strings in stable order) and `sdkVersion` (the version when exactly one SDK is present; empty for zero or multiple). `sdkDirectories` maps each version to its resource path; `sdkMetadata` records its validated version and canonical name. A singleton `sdkDirectory`/`sdk` is retained for convenience and is null unless exactly one SDK is present. Legacy engine manifests that only declare `sdkVersion` remain readable. The engine selects an exact installed version and does not fall back. When Logos is enabled, `logosEnabled` is true and `logosResources` records the resource-manifest hash, Logos/Perl versions, file count and pinned Perl framework hash. Clang resources come unchanged from Dylix `Resources/ClangInclude`, whose SOURCE.json pins a-Shell `a2f5f20b77ea863cfffbbf4f8011f982eb607ea1`, path `Resources/usr_old/lib/clang/12.0.0/include`. These are **Clang 12 compatibility headers**, not falsely relabeled Clang 14 headers. SDK26 C++/Objective-C++ capability is exposed only when both SDK26 and SDK16.4 are installed; this compatibility path and actual LLVM 14 SDK link behavior still require device validation.

## Attribution and verification limits

`Vendor/NativeCompiler/source-manifest.json` hashes every imported header, original Dylix lock/license/notices and retrieved license copy, and records upstream URLs/revisions. `Vendor/NativeCompiler/README.md` states precise component scope. Original file notices remain intact. All archive LICENSES are retained at install time and bundled with compiler notices; the full upstream Dylix notice is reference history, not a claim that all its components ship here. See the main project's existing LICENSE/THIRD_PARTY_LICENSES.md as well.

Tests use synthetic tiny tar/xcframework fixtures, not real binaries/SDKs: project syntax/graph and source existence, idempotent installer, pinned imports, default-disabled/simulator gates, explicit download consent, offline hash validation, tamper rejection, unsafe archives, resource-manifest plan and stale-payload cleanup. They are not Xcode builds, linker validation, framework code-sign validation, execution tests, or proof of a working compiler. Before release: run full macOS build; inspect/sign/verify the app; test `minis-compiler status`, missing resources and mixed-language builds on an authorized arm64 iOS device; repeat builds to exercise LLVM global/TLS state. Never claim these stages passed from static tests alone.
