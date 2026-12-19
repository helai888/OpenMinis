#!/usr/bin/env python3
"""Static invariants / Apple cross-target syntax only; no native runtime test."""
import argparse, hashlib, json, re, shutil, subprocess
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--sdk', type=Path, required=True)
parser.add_argument('--report', type=Path)
args = parser.parse_args()
root = Path(__file__).resolve().parents[1]
engine = (root / 'MinisNativeCompiler.m').read_text()
bridge = (root / 'MNCToolchain.m').read_text()
header = (root / 'MinisNativeCompiler.h').read_text()
readme = (root / 'README.md').read_text()
checks = []
def check(name, predicate):
    checks.append({'test': name, 'passed': bool(predicate)})
    assert predicate, name
check('Foundation API', '+ (NSDictionary<NSString *, id> *)capabilities;' in header and 'buildProjectAtPath:' in header)
check('reusable LLVM14 entries', '_Z8cc1_mainN4llvm8ArrayRefIPKcEES2_Pv' in bridge and '_ZN3lld5macho4linkEN4llvm8ArrayRefIPKcEEbRNS1_11raw_ostreamES7_' in bridge)
check('fork cc1 retains token', '(call->argv + 1)' in bridge and '(size_t)call->argc - 1' in bridge and 'slice(1)' in bridge)
check('LLD cannot exit early', 'linkEntry(args, false,' in bridge)
check('no driver or artifact execution', not re.search(r'dlsym\([^;]*"main"|\b(system|popen|execve|posix_spawn|fork)\s*\(', engine + bridge))
check('no remote/network dependency', not any(s in engine + bridge for s in ['NSURLSession', 'DXRemote', 'UIKit.h']))
check('dynamic non-TLS ios_system functions', all('"' + s + '"' in bridge for s in ['ios_switchSession', 'ios_closeSession', 'ios_setStreams', 'ios_setenv', 'ios_getCommandStatus']))
check('compiler-managed TLS, no descriptor guessing', 'thread_stdin = call->input' in bridge and 'MNCTLV' not in bridge and 'MINIS_NATIVE_COMPILER_ENABLED' in bridge)
check('resource bundle contract', 'ClangResource/include' in bridge and '@"manifest.json"' in bridge and '@"SDK"' in bridge)
check('serialized and background', engine.count('@synchronized(MinisNativeCompiler.class)') == 2 and 'NSThread.isMainThread' in engine)
check('bounded no-follow snapshot', all(s in engine for s in ['AT_SYMLINK_NOFOLLOW', 'O_NOFOLLOW', 'openat(', 'st_nlink != 1', '> 1024', 'depth > 12', 'MNCMaxTotal', 'MNCMaxFile']))
check('frozen inputs and hashes', 'fchmod(output, 0444)' in engine and 'chmod(stage.fileSystemRepresentation, 0555)' in engine and 'CC_SHA256_Update' in engine)
check('strict source/config limits and SDK allowlist', all(s in engine for s in ['Unsupported configuration key', 'maximum = [key isEqual:@"sources"] ? 512 : 64', '@[@"16.4", @"26.0"]', 'packageSchemes', 'packageSchemes is required and nonempty when package is true']))
check('signed scheme links and package gate', all(s in engine for s in ['-adhoc_codesign', 'MNCPackageRPath', 'MNCPackageInstallName', 'validateSignedDylib:', 'buildDylib:image', 'signature gate failed', 'projectResourcesIncluded', 'validated project resources']))
check('Dylix linker defaults and weak framework mapping', all(s in engine for s in ['@"-framework", @"UIKit"', '@"-undefined", @"dynamic_lookup"', '@"weakFrameworks"', '@"-weak_framework"', 'if (![weakFrameworks containsObject:framework])']))
check('Dylix package runtime resources are collected from layout and manifest mappings', all(s in engine for s in ['@"resources"', 'MNCAppendPackageResourceTree', '@"layout"', 'resources:packageInputs[@"resources"]', '@"mode": @(before.st_mode & 0777)', 'projectResourceCount', 'DEBIAN/control is generated from the validated root control file']))
check('SDKSettings allowlist and exact installed-version preflight', all(s in bridge for s in ['@[@"16.4", @"26.0"]', 'settings[@"Version"]', 'settings[@"CanonicalName"]', 'sdkVersion/sdkVersions mapping is invalid', '@"sdkVersions"']))
check('SDK26 C++ uses validated 16.4 compatibility headers and fails closed if absent', 'no SDK fallback is performed' in engine and 'SDK 26.0 C++/Objective-C++ requires the separately licensed and validated SDK 16.4 libc++ compatibility headers' in engine and 'sdkRoots[@"16.4"]' in engine)
check('Logos sources preprocess only when optional integration is available', all(s in engine for s in ['MNCLogosPreflight', 'MNCLogosPreprocessSource', 'logosSources.count', 'Logos sources require the optional enabled Perl/Logos integration', 'logosGenerator', '@"x"', '@"xm"']))
check('installed SDK capability and matching limits', all(s in engine for s in ['@"sdkVersions": installedSDKs', '@"supportedSDKVersions"', '@"sources": @512', '@"entries": @1024', '@"languageSDKs"']))
check('SDK framework header/stub paths and selected LLD platform version', all(s in engine for s in ['MNCFrameworkSearchPaths(sdk)', 'System/Library/SubFrameworks', 'System/Cryptexes/OS/System/Library/Frameworks', 'config[@"sdkVersion"]']))
check('compile all then scheme links', 'MNCLinkCommand(config, toolchain, objects, run, scheme, outputName)' in engine and 'if (!compile && failure) break;' in engine and 'MNCArtifact(args.lastObject, compile ? MH_OBJECT : MH_DYLIB' in engine)
check('bounded validated Mach-O', all(s in engine for s in ['lstat(path.fileSystemRepresentation', 'CPU_TYPE_ARM64', 'CPU_SUBTYPE_ARM64_ALL', 'header.filetype != type', '128 * 1024 * 1024']))
check('strict full regex match', 'match.location == 0 && match.length == [value length]' in engine)
check('report and offload aliases', all('@"' + s + '"' in engine for s in ['reportPath', 'logPath', 'manifestPath', 'log_path', 'report_path', 'manifest_path', 'artifact', 'success']))
check('non-hermetic warning', 'not a hermetic compiler sandbox' in readme and 'absolute/macro' in readme)
clang = shutil.which('clang')
assert clang, 'clang is required for syntax checks'
syntax = []
for filename in ['MinisNativeCompiler.m', 'MNCToolchain.m']:
    command = [clang, '-target', 'arm64-apple-ios15.0', '-isysroot', str(args.sdk.resolve()), '-fsyntax-only', '-fobjc-arc', '-fblocks', '-Wall', '-Wextra', '-Werror', '-Wno-deprecated-declarations', str(root / filename)]
    result = subprocess.run(command, capture_output=True, text=True)
    syntax.append({'file': filename, 'exit': result.returncode, 'diagnostics': result.stderr})
    check('Apple arm64 syntax ' + filename, result.returncode == 0)
framework = root.parents[2] / 'build/native-compiler/toolchain/Vendor/ios_system.xcframework/ios-arm64'
if (framework / 'ios_system.framework/Headers/ios_system.h').is_file():
    pinned = (framework / 'ios_system.framework/Headers/ios_system.h').read_text()
    shim = (root / 'Tests/Support/ios_system/ios_system.h').read_text()
    for name in ['thread_stdin', 'thread_stdout', 'thread_stderr']:
        declaration = 'extern__threadFILE*' + name + ';'
        check('shim matches pinned TLS declaration ' + name, declaration in re.sub(r'\s+', '', pinned) and declaration in re.sub(r'\s+', '', shim))
    # Production imports the real framework header. The partial local SDK cannot
    # parse its UIKit umbrella (missing OpenGLES/EAGLDrawable.h), so this check
    # substitutes ONLY the three verified TLS declarations, never production.
    enabled_command = [clang, '-target', 'arm64-apple-ios15.0', '-isysroot', str(args.sdk.resolve()), '-fsyntax-only', '-fobjc-arc', '-fblocks', '-Wall', '-Wextra', '-Werror', '-Wno-deprecated-declarations', '-DMINIS_NATIVE_COMPILER_ENABLED=1', '-I' + str(root / 'Tests/Support'), str(root / 'MNCToolchain.m')]
    result = subprocess.run(enabled_command, capture_output=True, text=True)
    syntax.append({'file': 'MNCToolchain.m (enabled / verified TLS declaration shim ONLY)', 'exit': result.returncode, 'diagnostics': result.stderr, 'realUmbrellaHeaderVerified': False, 'reason': 'Partial SDK lacks OpenGLES/EAGLDrawable.h required by real ios_system UIKit umbrella'})
    check('enabled-device syntax with verified test-only TLS declarations', result.returncode == 0)
report = {'scope': 'source invariants and cross-target syntax ONLY', 'checks': checks, 'syntax': syntax,
          'deviceRuntimeVerified': False, 'linkedAppVerified': False, 'compilerArtifactsExecuted': False,
          'sourceSHA256': {name: hashlib.sha256((root / name).read_bytes()).hexdigest() for name in ['MinisNativeCompiler.h', 'MinisNativeCompiler.m', 'MNCToolchain.m']}}
if args.report:
    args.report.write_text(json.dumps(report, indent=2) + '\n')
print(json.dumps(report, indent=2))
