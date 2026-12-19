#!/usr/bin/env python3
"""Static source/ABI regression checks. Does NOT run iOS/LLVM or typecheck Swift."""
from pathlib import Path
import subprocess, tempfile, sys

repo = Path(__file__).resolve().parents[4]
cli = (repo / 'src/ios/NativeOffloads/CompilerOffload.m').read_text()
bridge = (repo / 'src/ios/NativeOffloads/CompilerOffloadBridge.swift').read_text()
permissions = (repo / 'src/ios/Agent/Offload/OffloadPermissionManager.swift').read_text()
kernel = (repo / 'src/ios/iSH/ISHKernel.m').read_text()
header = (repo / 'src/ios/MinisApp-Bridging-Header.h').read_text()
checks = {
    'registered native command': 'native_offload_add_handler("minis-compiler", compiler_handler)' in cli,
    'guest executable installed': 'noff_ensure_guest_stub("/usr/local/bin/minis-compiler")' in cli,
    'kernel registration': 'compiler_offload_register();' in kernel,
    'Swift C bridge header': '#import "CompilerOffload.h"' in header,
    'strict unknown option validation': 'noff_reject_unknown_options' in cli and '@[@"--project="]' in cli,
    'captured guest task context': 'noff_current_fs_context()' in cli,
    'no live mounted-session fallback': 'MinisFsRouter.shared.sid(for: fsContext)' in bridge and 'mountedSessionIdSnapshot' not in bridge,
    'router-based workspace': 'hostURL(forGuest: guestWorkspace, sid: sid)' in bridge,
    'reject dot-dot input': '.pathComponents.contains("..")' in bridge,
    'not hermetic warning': 'may read its files' in bridge and 'not isolated' in bridge,
    'per-invocation confirmation': 'ConfigConfirmationGate.shared.requestConfirmation(request)' in bridge,
    'respect reject and row toggle': 'rows[0].isApproved' in bridge and '.approved(let rows)' in bridge,
    'dispatch permission enforcement': bridge.count('permissionLevel(for: "minis-compiler") != .notAllowed') == 3,
    'permission registered': '.init(name: "minis-compiler"' in permissions,
    'no cached build approval': 'if command == "minis-compiler", level != .notAllowed { return .allowed }' in permissions,
    'off-main serialized engine': 'DispatchQueue(label: "minis.native-compiler", qos: .utility)' in bridge,
    'single active build': 'guard acquire()' in bridge,
    'explicit success semantics': 'result["success"] as? Bool == true' in bridge,
    'preflight error 30 unavailable': 'engineError?["code"] as? Int == 30' in bridge,
    'engine native ABI wrapper': '[MinisNativeCompiler buildProjectAtPath:projectRoot outputDirectory:outputRoot error:error]' in cli,
    'bounded engine log read': 'read(upToCount: 4 * 1024 * 1024)' in bridge,
    'actual engine log key': 'result["logPath"]' in bridge,
    'source snapshot delegated to descriptor-safe engine': 'compiler_offload_build(source.path, folder.path, &error)' in bridge and 'copyItem' not in bridge,
    'guest result path translation': 'replacingOccurrences(of: path(workspace), with: guestWorkspace)' in bridge,
    'persist session report': 'run.appendingPathComponent("report.json")' in bridge,
    'no guest shell or artifact execution': all(x not in bridge for x in ['Process(', 'ios_system(', 'dlopen(', 'execve(', 'system(']),
}
for name, passed in checks.items():
    print(('PASS ' if passed else 'FAIL ') + name)
if not all(checks.values()):
    sys.exit(1)

# Compile the actual ObjC offload against the local Apple headers, stubbing
# ONLY the unavailable iSH registry declaration. No Apple binaries linked/run.
sdk = repo.parent / 'Dylix/Resources/SDK'
if not (sdk / 'System/Library/Frameworks/Foundation.framework/Headers/Foundation.h').exists():
    print('SKIP ObjC syntax: local Apple SDK headers absent')
    sys.exit(0)
with tempfile.TemporaryDirectory(prefix='minis-compiler-offload-') as temp:
    root = Path(temp)
    (root / 'kernel').mkdir()
    (root / 'kernel/native_offload.h').write_text('typedef int (*native_offload_handler)(int,char **,int,int,int);\nint native_offload_add_handler(const char *, native_offload_handler);\n')
    cmd = ['clang', '-target', 'arm64-apple-ios15.0', '-isysroot', str(sdk), '-fobjc-arc', '-fblocks', '-fsyntax-only', '-Werror', '-Wno-nullability-completeness', '-I', str(root), '-I', str(repo / 'src/ios/NativeOffloads'), '-I', str(repo / 'src/ios/NativeCompiler'), str(repo / 'src/ios/NativeOffloads/CompilerOffload.m')]
    result = subprocess.run(cmd)
    if result.returncode:
        sys.exit(result.returncode)
print('PASS ObjC syntax / engine selector ABI declarations (headers-only; iSH registry stub)')
print('NOTE Swift typechecking, iSH integration, confirmation UI and device builds still require Xcode/device testing.')
