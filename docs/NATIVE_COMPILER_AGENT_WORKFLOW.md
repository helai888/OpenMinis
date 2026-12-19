# Native compiler workflow for the Minis agent

This workflow applies to a Minis edition that actually exposes `minis-compiler`. It is an in-process compiler command, not a Dylix Remote or MCP operation. A source-side port, successful JSON validation, static checks, or source archive does not establish that the installed app can compile.

## 1. Detect the capability before preparing a build

Run through `shell_execute`:

```sh
command -v minis-compiler
minis-compiler status
```

If the command is missing, disabled, or status says unavailable, report that plainly and stop; do not substitute Remote/MCP. Inspect the status JSON's `data.engine` rather than assuming that command registration means the toolchain is ready:

- Require `available: true` and the requested SDK in `sdkVersions` (or the status' equivalent validated installed-SDK field). `available` is a preflight, not proof that a project will compile.
- Check supported `languages`/`languageSDKs` against the selected project's sources.
- For any `.x`/`.xm` source, require Logos to be enabled and `logosPreflight` to pass. `logosGenerator: "internal"` is supported; do not silently remove or rewrite Logos sources when its preflight fails.
- Check the selected SDK and target before editing the project. Use SDK 16.4 by default. SDK 16.4 supports C, C++, Objective-C, and Objective-C++; SDK 26.0 supports C and Objective-C, and C++/Objective-C++ with SDK 26.0 requires a validated SDK 16.4 libc++ compatibility header set as well. Do not infer an SDK from the host OS or silently fall back to a different version.

`minis-compiler status` is read-only. Every build separately requires in-app approval for the named workspace project; honor the actual confirmation UI and never attempt to bypass, pre-approve, or automate it.

## 2. Prepare a bounded, explicit project

Compile only trusted, user-controlled source: the compiler runs in the Minis process, is not a security sandbox, and source-level includes can read files available to that process. Do not execute project scripts or use app-specific/third-party host targets as test fixtures.

Create or validate `MobileCompiler.json` before building. It must be valid JSON; use only supported keys; declare a nonempty, unique `sources` list whose relative source paths all exist in the project; and choose a supported source extension (`.c`, `.cc`, `.cpp`, `.cxx`, `.m`, `.mm`, with `.x`/`.xm` only when Logos preflight passes). For a simple dylib, use `cpuArchitecture: "arm64"`, `sdkVersion: "16.4"`, `deploymentTarget: "15.0"`, and `exportDylib: true`. The engine defaults to deployment 15.0, arm64, dylib export, and Objective-C ARC; specify project choices explicitly when generating a manifest so they are reviewable. Do not invent flags or fields outside the accepted schema.

For Theos projects, translate linker semantics explicitly: list frameworks that must be weak-imported under `weakFrameworks` (the engine emits `-weak_framework`; this entry takes precedence if also present under `frameworks`), and represent ordinary libraries under `libraries`. The compiler does not parse an arbitrary `LDFLAGS` string or silently import a Makefile, so preserve each required supported setting in the reviewed manifest; do not copy unsafe or unsupported free-form flags.

For package generation, set `package: true`, choose a nonempty unique `packageSchemes` subset of `rootless`, `rootful`, and `roothide`, and provide root-level `control` plus exactly one root-level filter plist. The filter bundle identifier must be the explicitly user-controlled sample/target ID. Package resources can be staged under `layout/` (paths inside `layout` become package-relative) or declared as project-relative `resources` mappings with distinct, safe package-relative destinations. Check for destination collisions. These inputs describe package contents only; a build does not install or activate them.

The new `fixtures/native-compiler/plugin-demo/` is a safe local example. It defines `MCDemoTarget`, a sample `NSObject` subclass implemented in `DemoTarget.m`, and hooks only that class in `Tweak.xm` using the internal Logos generator. Its filter is restricted to the placeholder bundle ID `com.example.MinisCompilerDemo`; the fixture targets no real application. It selects all three package schemes to exercise their independent outputs when a user approves an actual build, and includes both a `layout/.../info.txt` file and a separate mapped resource destination. It is an example/static fixture, not a claim that compilation or runtime testing passed.

## 3. Build through the local command and verify the real result

Use an absolute project path inside the calling session's workspace (the CLI rejects projects outside it):

```sh
minis-compiler build --project /var/minis/workspace/<project>
```

Wait for the per-build confirmation and approve only the intended project. The command is in-process; it is not a shell compiler invocation and does not call Remote. It writes a build report, compiler log, and artifacts beneath `/var/minis/workspace/.minis-compiler/<build-id>/` (use the paths returned in the response, especially `report_path` and `log_path`). A normal failed build can still return a report, so inspect the report rather than treating a nonempty response or non-nil report as success.

Call a build successful only when the actual response/report says `data.engine.success: true`, the log and report agree, and the validated artifact records identify an arm64 `MH_DYLIB` with its SHA-256. For a package request, also verify that each requested scheme has its validated dylib and package result; check the report's signature/page-hash gate and resource counts where applicable. Report the exact log/report/artifact paths and artifact hash. A project ZIP, generated source, successful syntax check, or mere CLI acceptance is not a compiled artifact and must never be reported as a successful native build.

Do not load, run, install, or inject the resulting dylib or package. No real build is performed by the static fixture checks below.

## Static checks for this fixture (not native compilation)

From the repository root, these commands validate JSON, source/package inputs, prompt guardrails, and existing source-level contracts only:

```sh
python3 -m json.tool fixtures/native-compiler/plugin-demo/MobileCompiler.json >/dev/null
python3 - <<'PY'
import json, plistlib
from pathlib import Path
root = Path('fixtures/native-compiler/plugin-demo')
cfg = json.loads((root / 'MobileCompiler.json').read_text())
assert cfg['sdkVersion'] == '16.4' and cfg['deploymentTarget'] == '15.0'
assert cfg['cpuArchitecture'] == 'arm64' and cfg['package'] is True and cfg['exportDylib'] is True
assert cfg['packageSchemes'] == ['rootless', 'rootful', 'roothide']
assert cfg['logosGenerator'] == 'internal'
assert len(cfg['sources']) == len(set(cfg['sources'])) > 0
assert all((root / s).is_file() for s in cfg['sources'])
assert set(cfg['sources']) == {'Tweak.xm', 'DemoTarget.m'}
flt = plistlib.loads((root / 'filter.plist').read_bytes())
assert flt['Filter']['Bundles'] == ['com.example.MinisCompilerDemo']
assert all((root / r['source']).is_file() for r in cfg['resources'])
layout_files = {p.relative_to(root / 'layout').as_posix() for p in (root / 'layout').rglob('*') if p.is_file()}
destinations = layout_files | {r['destination'] for r in cfg['resources']}
assert len(destinations) == len(layout_files) + len(cfg['resources'])
assert 'Library/Application Support/MinisCompilerDemo/info.txt' in layout_files
assert 'Library/Application Support/MinisCompilerDemo/Resources/mapped-note.txt' in destinations
prompt = Path('src/ios/Agent/Chat/AIChatViewModel+SystemPrompt.swift').read_text()
assert '+ PlatformPrompt.appleCommands()\n            // MinisMac (Developer ID)' in prompt
assert '#if os(iOS)\n            // The on-device compiler' in prompt and 'minis-compiler status' in prompt
assert 'minis-compiler build --project /var/minis/workspace/<project>' in prompt
assert 'Do NOT fall back to Dylix Remote/MCP' in prompt
print('fixture manifest, sources, filter and noncolliding resources: PASS')
print('iOS-gated compiler prompt and safety guidance: PASS')
PY
python3 scripts/native-compiler/test_integration.py
# Optional Apple cross-target syntax/static test; requires a licensed local SDK:
python3 src/ios/NativeCompiler/Tests/test_source.py --sdk /absolute/path/to/iPhoneOS16.4.sdk
```

The `test_source.py` command is intentionally not run here because this Alpine/iSH workspace has no iPhoneOS SDK. These static tests do not provide a `minis-compiler status` result and do not prove the bundled compiler, SDK, Logos runtime, a dylib build, package correctness on-device, installation, or runtime behavior. Do not claim any of those stages from this workflow document or the fixture alone.
