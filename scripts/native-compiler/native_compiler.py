#!/usr/bin/env python3
"""Optional, SDK-free, pinned Dylix toolchain integration (Python 3.9+ stdlib).
SPDX-License-Identifier: GPL-3.0-or-later
No downloaded code/scripts are executed. See docs/NATIVE_COMPILER_BUILD.md.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
VENDOR = ROOT / 'Vendor' / 'NativeCompiler'
LOCK = VENDOR / 'dependencies.lock.json'
NAMES = ('libLLVM', 'ios_system', 'clang', 'lld')
SUPPORTED_SDK_VERSIONS = ('16.4', '26.0')
PERL_NAME = 'perl'
LOGOS_RESOURCE_MANIFEST = VENDOR / 'Logos' / 'resource-manifest.json'
DEFAULT_INSTALL = ROOT / 'build' / 'native-compiler' / 'toolchain'


def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as src:
        for block in iter(lambda: src.read(1024 * 1024), b''):
            h.update(block)
    return h.hexdigest()


def read_lock():
    data = json.loads(LOCK.read_text())
    if data['schema'] != 1:
        raise ValueError('Unsupported dependency lock schema')
    return data


def check_files(root, files):
    for relative, expected in sorted(files.items()):
        path = root / relative
        if path.is_symlink() or not path.is_file() or digest(path) != expected:
            raise ValueError('Missing or modified pinned file: ' + str(path))


def verify_vendor():
    manifest = json.loads((VENDOR / 'source-manifest.json').read_text())
    check_files(VENDOR, manifest['files'])
    actual = {str(p.relative_to(VENDOR / 'ClangResource')) for p in
              (VENDOR / 'ClangResource').rglob('*') if p.is_file()}
    expected = {p[len('ClangResource/'):] for p in manifest['files']
                if p.startswith('ClangResource/')}
    if actual != expected:
        raise ValueError('Unexpected Clang resource files; review source manifest')
    return manifest


def verify_logos_vendor():
    """Verify copied text resources; the Perl Mach-O is never read from Vendor."""
    manifest = json.loads(LOGOS_RESOURCE_MANIFEST.read_text())
    source = json.loads((VENDOR / 'source-manifest.json').read_text())
    lock = read_lock()
    if manifest.get('schemaVersion') != 1 or manifest.get('dylixRevision') != source['dylixRevision']:
        raise ValueError('Logos/Perl resource manifest revision/schema mismatch')
    archive = manifest.get('toolchainArchive', {})
    if archive.get('sha256') != lock['asset']['sha256'] or archive.get('url') != lock['asset']['url']:
        raise ValueError('Logos/Perl manifest does not match pinned toolchain archive')
    pinned_perl = {k: v for k, v in lock['files'].items()
                   if k.startswith('Vendor/perl.xcframework/')}
    if manifest.get('perlFramework') != pinned_perl:
        raise ValueError('Perl framework manifest hashes differ from dependency lock')
    perl_component = next((row for row in lock['components'] if row['name'] == 'Perl'), None)
    if not perl_component or manifest.get('perl', {}).get('version') != perl_component['version']:
        raise ValueError('Perl resource version differs from dependency lock')
    package = json.loads((VENDOR / 'Logos' / 'logos' / 'package.json').read_text())
    if manifest.get('logos', {}).get('packageVersion') != package.get('version'):
        raise ValueError('Logos package version differs from resource manifest')

    expected = set(manifest.get('files', {}))
    actual = set()
    for prefix, base in (('Logos/logos', VENDOR / 'Logos' / 'logos'),
                         ('Perl', VENDOR / 'Perl')):
        if not base.is_dir():
            raise ValueError('Missing optional Logos/Perl resource tree: ' + str(base))
        for path in base.rglob('*'):
            if path.is_symlink():
                raise ValueError('Symlink in optional Logos/Perl resources: ' + str(path))
            if path.is_file():
                actual.add(prefix + '/' + path.relative_to(base).as_posix())
    if actual != expected:
        raise ValueError('Logos/Perl resource file set differs from runtime manifest')
    for relative, expected_hash in sorted(manifest['files'].items()):
        path = VENDOR / relative
        if path.is_symlink() or not path.is_file() or digest(path) != expected_hash:
            raise ValueError('Missing or modified Logos/Perl resource: ' + str(path))
    for name, expected_hash in sorted(manifest.get('notices', {}).items()):
        path = VENDOR / 'Logos' / name
        if path.is_symlink() or not path.is_file() or digest(path) != expected_hash:
            raise ValueError('Missing or modified Logos/Perl notice: ' + str(path))
    return manifest


def selected_files(lock, with_logos=False):
    prefixes = tuple('Vendor/' + n + '.xcframework/' for n in NAMES)
    if with_logos:
        prefixes += ('Vendor/perl.xcframework/',)
    return {k: v for k, v in lock['files'].items() if k.startswith(prefixes)}


def safe_extract(archive, stage):
    """Reject path/link/device tricks, duplicate members and decompression bombs."""
    with tarfile.open(archive, 'r:gz') as tar:
        members = tar.getmembers()
        if len(members) > 10000 or sum(m.size for m in members) > 2 * 1024**3:
            raise ValueError('Toolchain archive exceeds audited bounds')
        seen = set()
        for member in members:
            path = PurePosixPath(member.name)
            if (path.is_absolute() or '..' in path.parts or '\\' in member.name
                    or not path.parts or path.parts[0] not in ('Vendor', 'LICENSES')
                    or not (member.isdir() or member.isfile()) or member.name in seen):
                raise ValueError('Unsafe archive member: ' + member.name)
            seen.add(member.name)
        # Extract manually: never restore uid/gid, permissions or special files.
        for member in members:
            target = stage / member.name
            if member.isdir():
                target.mkdir(parents=True, exist_ok=True)
            else:
                target.parent.mkdir(parents=True, exist_ok=True)
                with tar.extractfile(member) as src, target.open('xb') as dest:
                    shutil.copyfileobj(src, dest)
                target.chmod(0o644)


def provision(args):
    lock = read_lock()
    frameworks = list(NAMES) + ([PERL_NAME] if args.with_logos else [])
    plan = {'archive': str(args.archive) if args.archive else None,
            'url': lock['asset']['url'], 'sha256': lock['asset']['sha256'],
            'bytes': lock['asset']['bytes'], 'destination': str(args.install_root),
            'frameworks': frameworks, 'logos': bool(args.with_logos),
            'download': bool(args.download),
            'apple_sdk': 'never downloaded or installed'}
    if args.dry_run:
        print(json.dumps(plan, indent=2))
        return
    if args.archive is None and not args.download:
        raise ValueError('Use --archive PATH (offline) or explicit --download; see --dry-run')
    if args.archive is not None and args.download:
        raise ValueError('--archive and --download are mutually exclusive')
    verify_vendor()
    if args.with_logos:
        verify_logos_vendor()
    if args.install_root.exists():
        raise ValueError('Destination exists; run check, or choose a new --install-root')
    with tempfile.TemporaryDirectory(prefix='minis-native-compiler-') as temp:
        temp = Path(temp)
        archive = args.archive or temp / 'toolchain.tar.gz'
        if args.archive is None:
            request = urllib.request.Request(lock['asset']['url'], headers={'User-Agent': 'OpenMinis-native-compiler/1'})
            with urllib.request.urlopen(request, timeout=120) as src, archive.open('wb') as dest:
                total = 0
                for block in iter(lambda: src.read(1024 * 1024), b''):
                    total += len(block)
                    if total > lock['asset']['bytes']:
                        raise ValueError('Download exceeds pinned byte count')
                    dest.write(block)
        if archive.stat().st_size != lock['asset']['bytes'] or digest(archive) != lock['asset']['sha256']:
            raise ValueError('Archive size/SHA256 mismatch; nothing installed')
        stage = temp / 'unpacked'
        safe_extract(archive, stage)
        # Verify every upstream-locked file, even Perl/Mac Catalyst files we omit.
        check_files(stage, lock['files'])
        licenses = stage / 'LICENSES'
        if not licenses.is_dir() or not any(p.is_file() for p in licenses.rglob('*')):
            raise ValueError('Pinned archive lacks required LICENSES notices')
        args.install_root.parent.mkdir(parents=True, exist_ok=True)
        # Only selected, hashed files are copied; no SDK, Perl or unlisted code.
        with tempfile.TemporaryDirectory(prefix='.native-compiler-', dir=args.install_root.parent) as prepared:
            prepared = Path(prepared)
            for relative in selected_files(lock, args.with_logos):
                target = prepared / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(stage / relative, target)
            shutil.copytree(licenses, prepared / 'LICENSES')
            (prepared / 'receipt.json').write_text(json.dumps(plan, indent=2) + '\n')
            # Destination was checked absent. Never replace an existing install.
            if args.install_root.exists():
                raise ValueError('Destination appeared during provisioning; aborting')
            prepared.rename(args.install_root)
            # TemporaryDirectory tolerates a renamed directory on exit.
    print('Installed pinned toolchain:', args.install_root)


def framework_paths(install, with_logos=False):
    paths = []
    for name in NAMES + ((PERL_NAME,) if with_logos else ()):
        xc = install / 'Vendor' / (name + '.xcframework')
        info = plistlib.loads((xc / 'Info.plist').read_bytes())
        matches = [row for row in info['AvailableLibraries']
                   if row['SupportedPlatform'] == 'ios'
                   and row.get('SupportedPlatformVariant', '') == ''
                   and 'arm64' in row['SupportedArchitectures']]
        if len(matches) != 1:
            raise ValueError('No unique iOS arm64 slice: ' + name)
        row = matches[0]
        for field in ('LibraryIdentifier', 'LibraryPath'):
            path = PurePosixPath(row[field])
            if path.is_absolute() or '..' in path.parts:
                raise ValueError('Unsafe xcframework metadata')
        path = xc / row['LibraryIdentifier'] / row['LibraryPath']
        if path.name != name + '.framework' or not (path / name).is_file():
            raise ValueError('Invalid framework: ' + str(path))
        paths.append(path)
    return paths


def check_install(install, with_logos=False):
    verify_vendor()
    if with_logos:
        verify_logos_vendor()
    check_files(install, selected_files(read_lock(), with_logos))
    if not (install / 'LICENSES').is_dir():
        raise ValueError('Toolchain LICENSES missing; reprovision')
    return framework_paths(install, with_logos)


def check_sdk(sdk, expected_version=None):
    """Validate one explicitly supplied iPhoneOS SDK against the engine contract."""
    if sdk is None:
        return None
    sdk = Path(sdk).expanduser().resolve()
    if not sdk.is_dir():
        raise ValueError('SDK root is not a directory: ' + str(sdk))
    required = ('SDKSettings.plist', 'usr/include/stdio.h',
                'usr/include/c++/v1/vector', 'usr/lib/libSystem.tbd',
                'usr/lib/libobjc.tbd', 'usr/lib/libc++.tbd',
                'System/Library/Frameworks/Foundation.framework/Foundation.tbd',
                'System/Library/Frameworks/Foundation.framework/Headers/Foundation.h')
    for relative in required:
        path = sdk / relative
        if not path.is_file():
            raise ValueError('Incomplete iPhoneOS SDK: ' + relative)
    try:
        metadata = plistlib.loads((sdk / 'SDKSettings.plist').read_bytes())
    except (plistlib.InvalidFileException, OSError) as error:
        raise ValueError('Cannot read SDKSettings.plist: ' + str(error))
    if not isinstance(metadata, dict):
        raise ValueError('SDKSettings.plist must contain a dictionary')
    version = str(metadata.get('Version', ''))
    canonical = str(metadata.get('CanonicalName', ''))
    defaults = metadata.get('DefaultProperties')
    if version not in SUPPORTED_SDK_VERSIONS:
        raise ValueError('Unsupported iPhoneOS SDK version: ' + (version or '(missing)'))
    if expected_version is not None and version != expected_version:
        raise ValueError('SDK path declared as ' + expected_version + ' identifies version ' + version)
    if canonical != 'iphoneos' + version:
        raise ValueError('SDK CanonicalName must be iphoneos' + version)
    if not isinstance(defaults, dict) or defaults.get('PLATFORM_NAME') != 'iphoneos':
        raise ValueError('SDK DefaultProperties.PLATFORM_NAME must be iphoneos')
    if version == '26.0' and not (sdk / 'System/Library/SubFrameworks').is_dir():
        raise ValueError('Incomplete iPhoneOS SDK 26.0: System/Library/SubFrameworks')
    # Relative SDK symlinks may be legitimate but none may escape its root.
    for path in sdk.rglob('*'):
        if path.is_symlink():
            try:
                path.resolve().relative_to(sdk)
            except ValueError:
                raise ValueError('SDK symlink escapes SDK root: ' + str(path))
    return {'version': version, 'canonicalName': canonical}


def sdk_roots_from_args(args):
    """Resolve legacy and VERSION=PATH inputs; reject duplicates and unknown SDKs."""
    roots = {}
    if args.sdk_root is not None:
        metadata = check_sdk(args.sdk_root)
        roots[metadata['version']] = Path(args.sdk_root).expanduser().resolve()
    for item in args.sdk:
        if '=' not in item:
            raise ValueError('--sdk must be VERSION=PATH, for example 26.0=/path/to/SDK')
        version, raw_path = item.split('=', 1)
        if version not in SUPPORTED_SDK_VERSIONS:
            raise ValueError('Unsupported SDK version in --sdk: ' + version)
        if version in roots:
            raise ValueError('Duplicate SDK version supplied: ' + version)
        if not raw_path:
            raise ValueError('SDK path is empty for version ' + version)
        path = Path(raw_path).expanduser().resolve()
        check_sdk(path, expected_version=version)
        roots[version] = path
    return {version: roots[version] for version in SUPPORTED_SDK_VERSIONS if version in roots}


def bundle(args):
    app = args.app.resolve()
    owned = app / 'NativeCompiler'
    compiler_requested = args.enabled.upper() == 'YES'
    logos_requested = args.logos_enabled.upper() == 'YES'
    device = args.platform == 'iphoneos' and set(args.archs.split()) == {'arm64'}
    compiler_enabled = compiler_requested and device
    logos_enabled = logos_requested and device
    if not compiler_enabled and not logos_enabled:
        if compiler_requested or logos_requested:
            print('Native compiler/Logos unavailable on this platform/architecture')
        else:
            print('Native compiler and Logos disabled')
        # Clean only our marked payload, including a stale opt-in Perl framework.
        if (owned / 'manifest.json').is_file() and not args.dry_run:
            marker = json.loads((owned / 'manifest.json').read_text())
            if marker.get('owner') != 'OpenMinis.NativeCompiler':
                raise ValueError('Refusing to clean unowned NativeCompiler resources')
            owned_names = marker.get('frameworks', [])
            shutil.rmtree(owned)
            for framework_name in owned_names:
                dest = app / 'Frameworks' / framework_name
                if dest.exists():
                    shutil.rmtree(dest)
        return

    verified_frameworks = check_install(args.install_root, with_logos=logos_enabled)
    frameworks = [p for p in verified_frameworks
                  if p.stem in (set(NAMES) if compiler_enabled else set())
                  or (logos_enabled and p.stem == PERL_NAME)]
    sdk_roots = sdk_roots_from_args(args) if compiler_enabled else {}
    if compiler_enabled and getattr(args, 'require_sdk', False) and not sdk_roots:
        raise ValueError('Compiler-enabled device bundle requires an explicit licensed iPhoneOS SDK (16.4 and/or 26.0); refusing to ship an unavailable compiler')
    sdk_metadata = {version: check_sdk(path, expected_version=version)
                    for version, path in sdk_roots.items()}
    sdk_versions = list(sdk_roots)
    sdk_version = sdk_versions[0] if len(sdk_versions) == 1 else ''
    sdk_directories = {version: 'NativeCompiler/SDK/' + version for version in sdk_versions}
    if sdk_versions and not args.accept_sdk_license:
        raise ValueError('SDK bundling requires --accept-sdk-license after independent license review')
    logos_manifest = verify_logos_vendor() if logos_enabled else None
    manifest_sha = digest(LOGOS_RESOURCE_MANIFEST) if logos_enabled else None
    perl_source_hash = (logos_manifest['perlFramework'][
        'Vendor/perl.xcframework/ios-arm64/perl.framework/perl'] if logos_enabled else None)
    plan = {'owner': 'OpenMinis.NativeCompiler', 'schemaVersion': 1,
            'sourceRevision': json.loads((VENDOR / 'source-manifest.json').read_text())['dylixRevision'],
            'assetSHA256': read_lock()['asset']['sha256'], 'llvmVersion': '14.0.0',
            'compilerEnabled': compiler_enabled, 'logosEnabled': logos_enabled,
            'sdkVersion': sdk_version, 'sdkVersions': sdk_versions,
            'frameworks': [p.name for p in frameworks], 'platform': 'iphoneos', 'architecture': 'arm64',
            'clangResourceDirectory': 'NativeCompiler/ClangResource' if compiler_enabled else None,
            'sdkDirectory': sdk_directories.get(sdk_version) if sdk_version else None,
            'sdkDirectories': sdk_directories,
            'sdk': sdk_metadata.get(sdk_version) if sdk_version else None,
            'sdkMetadata': sdk_metadata,
            'sdkLicense': ('User-supplied; Apple terms apply; not covered by GPL' if sdk_versions else None),
            'logosResources': ({'manifest': 'NativeCompiler/Logos/resource-manifest.json',
                                'manifestSHA256': manifest_sha,
                                'sourceRevision': logos_manifest['dylixRevision'],
                                'logosVersion': logos_manifest['logos']['packageVersion'],
                                'perlVersion': logos_manifest['perl']['version'],
                                'fileCount': len(logos_manifest['files']),
                                'perlFrameworkSHA256': perl_source_hash}
                               if logos_enabled else None)}
    if args.dry_run:
        print(json.dumps(plan, indent=2))
        return
    if sys.platform != 'darwin':
        raise ValueError('Actual bundle requires macOS otool/codesign; use --dry-run here')
    if not app.is_dir():
        raise ValueError('Built .app does not exist: ' + str(app))
    # Validate dependencies before modifying the app; optional frameworks are embedded only here.
    allowed = set(NAMES) | ({PERL_NAME} if logos_enabled else set())
    for framework in frameworks:
        output = subprocess.check_output(['xcrun', 'otool', '-L', str(framework / framework.stem)], text=True)
        for line in output.splitlines()[1:]:
            dependency = line.strip().split(' (compatibility version')[0]
            if dependency.startswith(('/System/Library/', '/usr/lib/')):
                continue
            parts = dependency.split('/')
            if not (dependency.startswith('@rpath/') and len(parts) == 3
                    and parts[1].endswith('.framework') and parts[1][:-10] in allowed
                    and parts[2] == parts[1][:-10]):
                raise ValueError('Unbundled/non-system framework dependency: ' + dependency)
    previous_frameworks = set()
    if owned.exists():
        marker_path = owned / 'manifest.json'
        if not marker_path.is_file():
            raise ValueError('Refusing to replace unowned NativeCompiler directory')
        marker = json.loads(marker_path.read_text())
        if marker.get('owner') != plan['owner']:
            raise ValueError('Refusing to replace unowned NativeCompiler directory')
        previous_frameworks = set(marker.get('frameworks', []))
        for framework_name in previous_frameworks:
            previous = app / 'Frameworks' / framework_name
            if previous.exists():
                shutil.rmtree(previous)
        shutil.rmtree(owned)
    owned.mkdir(parents=True)
    # Marker written before copies so an interrupted run is identifiable/cleanable.
    (owned / 'manifest.json').write_text(json.dumps(plan, indent=2, sort_keys=True) + '\n')
    if compiler_enabled:
        shutil.copytree(VENDOR / 'ClangResource', owned / 'ClangResource')
        shutil.copytree(VENDOR / 'Notices', owned / 'Notices')
        shutil.copytree(args.install_root / 'LICENSES', owned / 'Notices' / 'ToolchainArchive')
    if logos_enabled:
        (owned / 'Notices' / 'LogosPerl').mkdir(parents=True, exist_ok=True)
        (owned / 'Logos').mkdir(parents=True, exist_ok=True)
        shutil.copytree(VENDOR / 'Logos' / 'logos', owned / 'Logos' / 'logos')
        shutil.copytree(VENDOR / 'Perl', owned / 'Perl')
        shutil.copy2(LOGOS_RESOURCE_MANIFEST, owned / 'Logos' / 'resource-manifest.json')
        for name in logos_manifest['notices']:
            shutil.copy2(VENDOR / 'Logos' / name, owned / 'Notices' / 'LogosPerl' / name)
        check_files(owned, logos_manifest['files'])
        if digest(owned / 'Logos' / 'resource-manifest.json') != manifest_sha:
            raise ValueError('Copied Logos/Perl runtime manifest hash mismatch')
    if sdk_roots:
        sdk_destination = owned / 'SDK'
        sdk_destination.mkdir(parents=True)
        for version, source in sdk_roots.items():
            shutil.copytree(source, sdk_destination / version, symlinks=False)
    destination = app / 'Frameworks'
    destination.mkdir(exist_ok=True)
    identity = os.environ.get('EXPANDED_CODE_SIGN_IDENTITY', '')
    signing = os.environ.get('CODE_SIGNING_ALLOWED', 'YES') != 'NO'
    if signing and not identity:
        raise ValueError('Framework signing requires EXPANDED_CODE_SIGN_IDENTITY (or CODE_SIGNING_ALLOWED=NO)')
    for framework in frameworks:
        dest = destination / framework.name
        if dest.exists():
            if framework.name not in previous_frameworks:
                raise ValueError('Refusing to replace unowned framework: ' + str(dest))
            shutil.rmtree(dest)
        shutil.copytree(framework, dest)
        # Frameworks come only from verified device slices in the pinned archive.
        (dest / framework.stem).chmod(0o755)
        if signing:
            subprocess.run(['/usr/bin/codesign', '--force', '--sign', identity,
                            '--timestamp=none', str(dest)], check=True)
    print('Bundled optional native compiler' + (' + Logos/Perl' if logos_enabled else '') +
          '; SDKs ' + (', '.join(sdk_versions) + ' (user-supplied)' if sdk_versions else 'absent'))


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__)
    sub = p.add_subparsers(dest='command', required=True)
    provision_parser = sub.add_parser('provision', help='Install compiler frameworks; optionally include pinned Perl for Logos')
    provision_parser.add_argument('--archive', type=Path, help='Offline, byte-identical pinned release archive')
    provision_parser.add_argument('--download', action='store_true', help='Explicitly permit one pinned ~82MB download')
    provision_parser.add_argument('--dry-run', action='store_true')
    provision_parser.add_argument('--install-root', type=Path, default=DEFAULT_INSTALL)
    provision_parser.add_argument('--with-logos', action='store_true', help='Verify/copy the pinned Perl 5.34 iOS arm64 framework')
    check_parser = sub.add_parser('check', help='Verify pinned files and available arm64 slices')
    check_parser.add_argument('--install-root', type=Path, default=DEFAULT_INSTALL)
    check_parser.add_argument('--with-logos', action='store_true', help='Also verify Perl and Logos/Perl source manifests')
    bundle_parser = sub.add_parser('bundle', help='Xcode phase: preflight, copy resources/frameworks, sign')
    bundle_parser.add_argument('--install-root', type=Path, default=DEFAULT_INSTALL)
    bundle_parser.add_argument('--enabled', default=os.environ.get('MINIS_NATIVE_COMPILER_ENABLED', 'NO'), choices=['YES', 'NO'])
    bundle_parser.add_argument('--logos-enabled', default=os.environ.get('MINIS_NATIVE_LOGOS_ENABLED', 'NO'), choices=['YES', 'NO'])
    bundle_parser.add_argument('--platform', default=os.environ.get('PLATFORM_NAME', 'unknown'))
    bundle_parser.add_argument('--archs', default=os.environ.get('ARCHS', ''))
    bundle_parser.add_argument('--app', type=Path, required=True)
    bundle_parser.add_argument('--sdk-root', type=Path,
                               help='Legacy single explicit iPhoneOS SDK root; version is read from SDKSettings')
    bundle_parser.add_argument('--sdk', action='append', default=[], metavar='VERSION=PATH',
                               help='Explicit iPhoneOS SDK root; repeat for 16.4 and 26.0')
    bundle_parser.add_argument('--accept-sdk-license', action='store_true')
    bundle_parser.add_argument('--require-sdk', action='store_true',
                               help='Fail compiler-enabled device bundles without at least one validated SDK')
    bundle_parser.add_argument('--dry-run', action='store_true')
    args = p.parse_args(argv)
    try:
        if args.command == 'provision':
            provision(args)
        elif args.command == 'check':
            frameworks = check_install(args.install_root, with_logos=args.with_logos)
            print(json.dumps({'verified': True, 'frameworks': [str(p) for p in frameworks],
                              'logosResources': bool(args.with_logos),
                              'sdk': 'separate, never downloaded'}, indent=2))
        else:
            bundle(args)
    except (ValueError, OSError, KeyError, tarfile.TarError, subprocess.CalledProcessError) as error:
        print('error: native compiler: ' + str(error), file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
