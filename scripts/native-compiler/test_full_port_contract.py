#!/usr/bin/env python3
"""Static full-port contract checks; no SDK binaries, Xcode, or runtime claims.

Optional --project-root points at a real YuMengDY project directory. Inventory
then inspects its actual MobileCompiler.json and verifies declared source paths;
it does not invoke Dylix Remote or compile anything.
"""
import argparse
import json
import os
import sys
import tempfile
import unittest
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DYLIX = ROOT.parent / 'Dylix'
YUMENGDY = ROOT.parent.parent / 'reverse_autoplugin' / 'YuMengDY'
ENGINE = ROOT / 'src/ios/NativeCompiler/MinisNativeCompiler.m'

EXTENSIONS = {'.c', '.cc', '.cpp', '.cxx', '.m', '.mm', '.x', '.xm'}
LOGOS_EXTENSIONS = {'.x', '.xm'}
SCHEMES = {'rootless', 'rootful', 'roothide'}


def inventory_project(project_root):
    """Inspect a real manifest's source inventory, without invoking a compiler."""
    root = Path(project_root).resolve()
    manifest_path = root / 'MobileCompiler.json'
    if not manifest_path.is_file():
        raise ValueError('MobileCompiler.json not found in project root')
    config = json.loads(manifest_path.read_text(encoding='utf-8'))
    if not isinstance(config, dict):
        raise ValueError('MobileCompiler.json must be an object')
    sources = config.get('sources')
    if not isinstance(sources, list) or not sources or not all(isinstance(x, str) for x in sources):
        raise ValueError('sources must be a non-empty array of relative paths')
    if len(set(sources)) != len(sources):
        raise ValueError('duplicate sources')
    missing, unsupported, logos = [], [], []
    for item in sources:
        p = Path(item)
        if p.is_absolute() or '..' in p.parts:
            raise ValueError('source path escapes project: ' + item)
        if p.suffix.lower() not in EXTENSIONS:
            unsupported.append(item)
        if p.suffix.lower() in LOGOS_EXTENSIONS:
            logos.append(item)
        target = root / p
        if not target.is_file() or target.is_symlink():
            missing.append(item)
    if unsupported:
        raise ValueError('unsupported source extension(s): ' + ', '.join(unsupported))
    if missing:
        raise ValueError('missing/non-regular sources: ' + ', '.join(missing))
    schemes = config.get('packageSchemes', [])
    if schemes and (not isinstance(schemes, list) or not schemes or len(set(schemes)) != len(schemes) or not set(schemes) <= SCHEMES):
        raise ValueError('packageSchemes must be unique supported scheme names')
    # Mirror the current input-tree budget for an auditable compatibility report.
    entries = files_count = total_bytes = 0
    largest_file = {'path': '', 'bytes': 0}
    symlinks = []
    for base, dirs, filenames in os.walk(root, topdown=True, followlinks=False):
        dirs[:] = [d for d in dirs if d not in {'.git', '.hg', '.svn'}]
        entries += len(dirs)
        for filename in filenames:
            if filename == '.DS_Store':
                continue
            path = Path(base) / filename
            entries += 1
            if path.is_symlink():
                symlinks.append(path.relative_to(root).as_posix())
                continue
            if path.is_file():
                size = path.stat().st_size
                files_count += 1
                total_bytes += size
                if size > largest_file['bytes']:
                    largest_file = {'path': path.relative_to(root).as_posix(), 'bytes': size}
    native_keys = {'name', 'productName', 'sources', 'sdkVersion', 'deploymentTarget',
                   'cpuArchitecture', 'objcArc', 'cStandard', 'cxxStandard', 'optimization',
                   'includeDirectories', 'defines', 'warningFlags', 'prefixHeader',
                   'forcedIncludes', 'frameworks', 'libraries', 'package', 'packageSchemes', 'exportDylib',
                   'collectErrors', 'logosGenerator'}
    current_rejections = []
    unknown = sorted(set(config) - native_keys)
    if unknown:
        current_rejections.append('unknown keys: ' + ', '.join(unknown))
    if config.get('sdkVersion') not in {'16.4', '26.0'}:
        current_rejections.append('SDK is not supported by the native engine (supported: 16.4, 26.0)')
    if config.get('package') and not schemes:
        current_rejections.append('package requests require nonempty packageSchemes and validated control/filter inputs')
    if not config.get('exportDylib', True) or config.get('cpuArchitecture', 'arm64') != 'arm64':
        current_rejections.append('current engine requires arm64 dylib export; arm64e is not supported')
    if len(sources) > 512:
        current_rejections.append(f'{len(sources)} sources exceed current 512-source config cap')
    if logos:
        current_rejections.append(f'{len(logos)} Logos sources require optional linked/enabled preprocessor; availability is not checked by inventory')
    if config.get('sdkVersion') == '26.0' and any(Path(s).suffix.lower() in {'.cc', '.cpp', '.cxx', '.mm', '.xm'} for s in sources):
        current_rejections.append('SDK26 C++/Objective-C++ requires a separately validated SDK16.4 libc++ compatibility root in the app bundle')
    if config.get('optimization', '-O0') not in {'debug', '-O0', '-O1', '-O2', '-O3', '-Os', '-Oz'}:
        current_rejections.append('optimization value is outside current -O* enum or Dylix debug alias')
    if entries > 1024:
        current_rejections.append(f'{entries} project entries exceed current 1024-entry snapshot cap')
    if symlinks:
        current_rejections.append(f'{len(symlinks)} symlink(s) are rejected by current snapshotter')
    return {
        'projectRoot': str(root), 'manifest': str(manifest_path),
        'sdkVersion': config.get('sdkVersion'), 'deploymentTarget': config.get('deploymentTarget'),
        'cpuArchitecture': config.get('cpuArchitecture'), 'sourceCount': len(sources),
        'logosCount': len(logos), 'logosSources': logos,
        'sourceCountsByExtension': dict(sorted(Counter(Path(s).suffix.lower() for s in sources).items())),
        'declaredSourceBytes': sum((root / s).stat().st_size for s in sources),
        'sourceExtensions': sorted({Path(s).suffix.lower() for s in sources}),
        'packageSchemes': schemes, 'logosGenerator': config.get('logosGenerator'),
        'projectEntryCount': entries, 'projectRegularFileCount': files_count,
        'projectBytes': total_bytes, 'largestFile': largest_file, 'symlinkCount': len(symlinks),
        'currentOpenMinisRejections': current_rejections,
        'inventoryOnly': True, 'compiled': False,
    }


class FullPortContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.sdk = (DYLIX / 'App/SDKResources.m').read_text()
        cls.upstream = (DYLIX / 'App/main.m').read_text()
        cls.importer = (DYLIX / 'App/ArchiveImport.m').read_text()
        cls.studio = (DYLIX / 'App/Studio.m').read_text()
        cls.engine = ENGINE.read_text()
        cls.port_doc = (ROOT / 'docs/NATIVE_COMPILER_PORT_STATUS.md').read_text()

    def test_upstream_sdk_selection_and_sdksettings_verification(self):
        self.assertIn('@[@"16.4",@"26.0"]', self.sdk)
        self.assertIn('TMCPrepareSelectedSDK', self.sdk)
        self.assertIn('[settings[@"Version"] isEqual:version]', self.sdk)
        self.assertIn('@"SDK26"', self.sdk)
        self.assertIn('deploymentTarget', self.sdk)

    def test_upstream_sdk26_cpp_workaround_and_target_flags_are_explicit(self):
        self.assertIn('TMCPrepareSelectedSDK', self.upstream)
        self.assertIn('26.0', self.upstream)
        self.assertIn('C++ standard library headers: SDK 16.4 compatibility set for Clang 14', self.upstream)
        self.assertIn('TARGET_OS_IPHONE', self.upstream)
        self.assertIn('TARGET_OS_IOS', self.upstream)
        self.assertIn('System/Library/SubFrameworks', self.upstream)
        # This source-level presence is not a semantic/runtime compatibility proof.

    def test_upstream_logos_and_configuration_surface_exists(self):
        self.assertIn('logosGenerator', self.importer)
        self.assertIn('packageSchemes', self.importer)
        self.assertIn('rootless', self.importer)
        self.assertIn('rootful', self.importer)
        self.assertIn('roothide', self.importer)
        self.assertIn('logos/bin/logos.pl', self.upstream)
        self.assertIn('generator=', self.upstream)
        self.assertIn('projectSources[logosIndex] = generated', self.upstream)

    def test_package_signing_gate_is_integrated_fail_closed(self):
        package_linking = (DYLIX / 'App/PackageLinking.h').read_text()
        dylib_signature = (DYLIX / 'App/DylibSignature.h').read_text()
        self.assertIn('"-adhoc_codesign"', package_linking)
        self.assertIn('TMCValidateDylibSignature', dylib_signature)
        self.assertIn('页哈希不匹配', dylib_signature)
        self.assertIn('adhoc_codesign', self.engine)
        self.assertIn('MNCDebPackage', self.engine)
        self.assertIn('validateSignedDylib:', self.engine)
        self.assertIn('signature gate failed', self.engine)

    def test_native_compiler_sdk_and_conditional_feature_contract_is_explicit(self):
        self.assertIn('@[@"16.4", @"26.0"]', self.engine)
        self.assertIn('no SDK fallback is performed', self.engine)
        self.assertIn('SDK 26.0 C++/Objective-C++ requires the separately licensed and validated SDK 16.4 libc++ compatibility headers', self.engine)
        self.assertIn('packageSchemes', self.engine)
        self.assertIn('packageSchemes is required and nonempty when package is true', self.engine)
        self.assertIn('maximum = [key isEqual:@"sources"] ? 512 : 64', self.engine)
        self.assertIn('MNCLogosPreprocessSource', self.engine)
        self.assertIn('Logos sources require the optional enabled Perl/Logos integration', self.engine)
        self.assertIn('SDK26', self.port_doc)
        self.assertIn('尚未', self.port_doc)

    def test_app_deployment_target_is_not_the_build_sdk(self):
        project = (ROOT / 'src/ios/Minis.xcodeproj/project.pbxproj').read_text()
        self.assertGreaterEqual(project.count('IPHONEOS_DEPLOYMENT_TARGET = 16.0;'), 3)
        integration = (ROOT / 'scripts/native-compiler/test_integration.py').read_text()
        self.assertIn("self.assertEqual(settings['IPHONEOS_DEPLOYMENT_TARGET'], '16.0')", integration)
        self.assertIn('iPadOS18.7.8', self.port_doc)
        self.assertIn('未验证', self.port_doc)

    def test_synthetic_project_inventory_over_64_with_logos(self):
        # Representative scale/extension fixture only; NOT the YuMengDY project.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sources = []
            extensions = ['.m', '.mm', '.c', '.cpp', '.x', '.xm']
            for i in range(293):
                name = f'Sources/unit_{i:03d}{extensions[i % len(extensions)]}'
                path = root / name
                path.parent.mkdir(exist_ok=True)
                path.write_text('// fixture\n')
                sources.append(name)
            config = {
                'name': 'Fixture', 'productName': 'Fixture', 'sdkVersion': '26.0',
                'deploymentTarget': '15.0', 'cpuArchitecture': 'arm64',
                'package': True, 'packageSchemes': ['rootless', 'roothide'],
                'logosGenerator': 'internal', 'sources': sources,
            }
            (root / 'MobileCompiler.json').write_text(json.dumps(config), encoding='utf-8')
            result = inventory_project(root)
            self.assertEqual(result['sourceCount'], 293)
            self.assertEqual(result['logosCount'], 97)
            self.assertEqual(result['sdkVersion'], '26.0')
            self.assertEqual(set(result['packageSchemes']), SCHEMES - {'rootful'})
            self.assertTrue(result['inventoryOnly'])
            self.assertFalse(result['compiled'])

    def test_checked_in_yumengdy_manifest_inventory_if_present(self):
        if not YUMENGDY.is_dir():
            self.skipTest('YuMengDY working tree is not mounted')
        result = inventory_project(YUMENGDY)
        self.assertEqual(result['sourceCount'], 293)
        self.assertEqual(result['logosCount'], 170)
        self.assertEqual(result['sourceCountsByExtension'], {'.c': 2, '.m': 117, '.mm': 4, '.xm': 170})
        self.assertEqual(result['sdkVersion'], '26.0')
        self.assertEqual(result['deploymentTarget'], '15.0')
        self.assertEqual(result['cpuArchitecture'], 'arm64')
        self.assertEqual(result['logosGenerator'], 'internal')
        self.assertEqual(result['packageSchemes'], ['rootless'])
        self.assertEqual(result['projectEntryCount'], 543)
        self.assertEqual(result['projectRegularFileCount'], 496)
        self.assertEqual(result['projectBytes'], 5639020)
        self.assertFalse(result['compiled'])
        self.assertFalse(any('512-source config cap' in x for x in result['currentOpenMinisRejections']))
        self.assertFalse(any('1024-entry snapshot cap' in x for x in result['currentOpenMinisRejections']))
        self.assertFalse(any('SDK is not supported by the native engine' in x for x in result['currentOpenMinisRejections']))
        self.assertTrue(any('170 Logos sources require optional linked/enabled preprocessor' in x for x in result['currentOpenMinisRejections']))
        self.assertTrue(any('SDK26 C++/Objective-C++ requires a separately validated SDK16.4' in x for x in result['currentOpenMinisRejections']))
        self.assertFalse(any('package requests require' in x for x in result['currentOpenMinisRejections']))

    def test_inventory_rejects_path_escape_and_missing_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for source in ('../escape.m', 'missing.xm'):
                (root / 'MobileCompiler.json').write_text(json.dumps({'sources': [source]}))
                with self.assertRaises(ValueError):
                    inventory_project(root)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--project-root', type=Path, help='inventory an actual project manifest (no build)')
    args, unittest_args = parser.parse_known_args()
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(FullPortContractTests)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    if args.project_root:
        try:
            print(json.dumps(inventory_project(args.project_root), indent=2))
        except (ValueError, OSError, json.JSONDecodeError) as exc:
            print('YuMengDY inventory error: ' + str(exc), file=sys.stderr)
            return 2
    return 0 if result.wasSuccessful() else 1


if __name__ == '__main__':
    raise SystemExit(main())
