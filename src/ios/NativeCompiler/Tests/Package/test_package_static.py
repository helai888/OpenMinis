#!/usr/bin/env python3
"""Portable source invariants for MNCDebPackage; not runtime/package validation."""
from pathlib import Path
import re
root=Path(__file__).resolve().parents[2]
impl=(root/'Package/MNCDebPackage.m').read_text()
header=(root/'Package/MNCDebPackage.h').read_text()
test=Path(__file__).with_name('MNCDebPackageTests.m').read_text()
checks={
 'public scheme/API': all(x in header for x in ['MNCDebPackageSchemeRootless','MNCDebPackageSchemeRootful','MNCDebPackageSchemeRoothide','buildDylib:']),
 'public signature gate API': all(x in header for x in ['validateSignedDylib:','SHA-256 CodeDirectory']) and 'validateSignedDylib:' in impl,
 'scheme load-command contract': all(x in impl for x in ['LC_RPATH','LC_ID_DYLIB','@loader_path/.jbroot/Library/Frameworks']),
 'ar/tar/gzip emitted in process': all(x in impl for x in ['!<arch>\\n','debian-binary','control.tar.gz','data.tar.gz','deflateInit2','TarRecord']),
 'no subprocess launch': not re.search(r'\b(system|popen|fork|execve|posix_spawn)\s*\(',impl),
 'Mach-O signature page hashes checked': all(x in impl for x in ['LC_CODE_SIGNATURE','CC_SHA256','Dylib signature page hash mismatch']),
 'scheme load path validation': all(x in impl for x in ['iphoneos-arm64','iphoneos-arm64e','/var/jb/Library/Frameworks','@loader_path/.jbroot/Library/Frameworks']),
 'bounded files and count': all(x in impl for x in ['64 * 1024 * 1024','128 * 1024 * 1024','MNCMaxEntries = 512']),
 'traversal and collision guard': all(x in impl for x in ['..','File/directory path collision','DEBIAN/']),
 'maintenance resource allowlist and archive routing': all(x in impl for x in ['@"preinst"','@"postinst"','@"prerm"','@"postrm"','@"extrainst_"','@"config"','@"triggers"','@"conffiles"','DEBIAN resource','AddEntry(isDebian?ct:dt,isDebian?leaf:p','DEBIAN script mode must be executable']),
 'hook archive correctness and rejection tests': all(x in test for x in ['ArMembers','TarEntry','testMaintenanceScriptsAreInControlTarAndExecutable','testRejectsUnsupportedDebianPathsAndSymlinkResourceShape','stringWithFormat:@"./%@"','DEBIAN/postinst','nonExecutableHook','executableMetadata','0755u','0644u']),
 'test includes valid synthetic signed fixture': all(x in test for x in ['SignedFixture','testAllThreeSchemesProduceArAndTarMembers','testRejectsPathTraversalDuplicateAndControlInjection']),
}
for name,ok in checks.items(): print(('PASS' if ok else 'FAIL')+' '+name)
if not all(checks.values()): raise SystemExit(1)
print(f'{len(checks)}/{len(checks)} static source checks passed; no runtime claim')
