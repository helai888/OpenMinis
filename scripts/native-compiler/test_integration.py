#!/usr/bin/env python3
"""Static/fixture tests ONLY; these do not compile or run an iOS application."""
import contextlib
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import subprocess
import tarfile
import tempfile
import unittest
from unittest import mock

HERE = Path(__file__).resolve().parent

def module(name, filename):
    spec = importlib.util.spec_from_file_location(name, HERE / filename)
    result = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(result)
    return result

nc = module('native_compiler', 'native_compiler.py')
pbx = module('install_project', 'install_project.py')

class BuildIntegrationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='native-compiler-test-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def test_vendor_provenance(self):
        manifest = nc.verify_vendor()
        self.assertEqual(manifest['dylixRevision'], '38b95e3c7a6315b6fab30d4a265132bc5dc24c4a')
        self.assertEqual(manifest['headersUpstream']['commit'], 'a2f5f20b77ea863cfffbbf4f8011f982eb607ea1')
        self.assertEqual(nc.read_lock()['asset']['sha256'], '8fd21764e9988d54bb24e356cfbd3093bac6c66825fd073ee9d38360bec9d6b4')
        self.assertGreater(len(manifest['files']), 160)

    def test_logos_vendor_manifest_hashes(self):
        manifest = nc.verify_logos_vendor()
        self.assertEqual(manifest['dylixRevision'], '38b95e3c7a6315b6fab30d4a265132bc5dc24c4a')
        self.assertEqual(manifest['perl']['version'], '5.34.0')
        self.assertGreater(len(manifest['files']), 1400)
        self.assertEqual(manifest['perlFramework']['Vendor/perl.xcframework/ios-arm64/perl.framework/perl'],
                         '08a7d0d840d1254b64cebe1ad4e987606476fd5e469e8b42395c699a6f726e0b')
        self.assertFalse(any('PerlFramework' in path for path in manifest['files']))

    def test_project_graph_and_sources(self):
        text = pbx.PROJECT.read_text()
        objects = pbx.parse_project(text)['objects']
        target = objects['E51000040']
        self.assertIn(pbx.oid(2), target['buildPhases'])
        self.assertEqual(target['buildPhases'][-1], pbx.oid(2))
        for phase in target['buildPhases']:
            self.assertIn(phase, objects)
        source_phase = objects['E51000041']
        filenames = []
        for index in (11, 12, 14, 15, 17):
            build_id = pbx.oid(index + 20)
            self.assertEqual(source_phase['files'].count(build_id), 1)
            ref = objects[objects[build_id]['fileRef']]
            self.assertEqual(ref['sourceTree'], 'SOURCE_ROOT')
            self.assertTrue((nc.ROOT / 'src/ios' / ref['path']).is_file(), ref['path'])
            filenames.append(ref['name'])
        self.assertEqual(set(filenames), {'MinisNativeCompiler.m', 'MNCToolchain.m', 'CompilerOffload.m', 'CompilerOffloadBridge.swift', 'MNCLogosPreprocessor.m'})
        self.assertEqual(objects[pbx.oid(16)]['path'], 'NativeCompiler/Logos/MNCLogosPreprocessor.h')
        self.assertEqual(objects[pbx.oid(17)]['path'], 'NativeCompiler/Logos/MNCLogosPreprocessor.m')
        for obj in objects.values():
            if obj.get('isa') == 'PBXNativeTarget' and obj is not target:
                self.assertNotIn(pbx.oid(2), obj.get('buildPhases', []))
        configs = objects[target['buildConfigurationList']]['buildConfigurations']
        for config in configs:
            settings = objects[config]['buildSettings']
            self.assertEqual(settings['MINIS_NATIVE_COMPILER_ENABLED'], 'NO')
            self.assertEqual(settings['MINIS_NATIVE_LOGOS_ENABLED'], 'NO')
            self.assertEqual(settings['MINIS_NATIVE_COMPILER_SDK_16_4_ROOT'], '')
            self.assertEqual(settings['MINIS_NATIVE_COMPILER_SDK_26_0_ROOT'], '')
        self.assertEqual(pbx.install(text), text)

    def test_native_tls_build_setting_matrix(self):
        # Static evaluation of the exact conditional/indirection grammar we emit;
        # this is NOT xcodebuild -showBuildSettings or a framework link test.
        import re
        import shlex
        objects = pbx.parse_project(pbx.PROJECT.read_text())['objects']
        target = objects['E51000040']
        configs = objects[target['buildConfigurationList']]['buildConfigurations']
        conditional = 'MINIS_NATIVE_COMPILER_ACTIVE[sdk=iphoneos*][arch=arm64]'
        for config in configs:
            settings = objects[config]['buildSettings']
            self.assertEqual(settings['IPHONEOS_DEPLOYMENT_TARGET'], '16.0')
            self.assertEqual(settings['MINIS_NATIVE_COMPILER_ACTIVE'], 'NO')
            self.assertEqual(settings[conditional], '$(MINIS_NATIVE_COMPILER_ENABLED)')
            self.assertIn('$(inherited)', settings['GCC_PREPROCESSOR_DEFINITIONS'])
            for enabled in ('NO', 'YES'):
                for sdk in ('iphoneos26.2', 'iphonesimulator26.2', 'macosx26.2'):
                    for arch in ('arm64', 'x86_64', 'arm64e'):
                        with self.subTest(config=config, enabled=enabled, sdk=sdk, arch=arch):
                            values = dict(settings, SRCROOT=str(nc.ROOT / 'src/ios'))
                            values['MINIS_NATIVE_COMPILER_ENABLED'] = enabled
                            active = enabled if sdk.startswith('iphoneos') and arch == 'arm64' else 'NO'
                            values['MINIS_NATIVE_COMPILER_ACTIVE'] = active
                            def expand(value):
                                for _ in range(30):
                                    after = re.sub(r'\$\(([^$()]*)\)', lambda match: str(values.get(match.group(1), '')), value)
                                    if after == value:
                                        return after
                                    value = after
                                self.fail('Cyclic build-setting expansion')
                            definitions = [expand(v) for v in settings['GCC_PREPROCESSOR_DEFINITIONS']]
                            flags = shlex.split(' '.join(expand(v) for v in settings['OTHER_LDFLAGS']))
                            paths = [expand(v) for v in settings['FRAMEWORK_SEARCH_PATHS']]
                            if active == 'YES':
                                self.assertIn('MINIS_NATIVE_COMPILER_ENABLED=1', definitions)
                                self.assertEqual(flags[:2], ['-framework', 'ios_system'])
                                self.assertIn(str(nc.DEFAULT_INSTALL / 'Vendor/ios_system.xcframework/ios-arm64'), [str(Path(p).resolve()) for p in paths if p])
                            else:
                                self.assertIn('MINIS_NATIVE_COMPILER_ENABLED=0', definitions)
                                self.assertNotIn('ios_system', flags)
                                self.assertFalse(any('ios_system.xcframework' in p for p in paths))
                            self.assertIn('-lish_emu', flags)
        # Optional compile/link settings never leak to other targets.
        for identifier, obj in objects.items():
            if obj.get('isa') == 'XCBuildConfiguration' and identifier not in configs:
                self.assertFalse(any(k.startswith('MINIS_NATIVE_COMPILER_') for k in obj.get('buildSettings', {})))

    def test_native_logos_build_setting_matrix(self):
        import re
        import shlex
        objects = pbx.parse_project(pbx.PROJECT.read_text())['objects']
        target = objects['E51000040']
        configs = objects[target['buildConfigurationList']]['buildConfigurations']
        conditional = 'MINIS_NATIVE_LOGOS_ACTIVE[sdk=iphoneos*][arch=arm64]'
        for config in configs:
            settings = objects[config]['buildSettings']
            self.assertEqual(settings['MINIS_NATIVE_LOGOS_ENABLED'], 'NO')
            self.assertEqual(settings['MINIS_NATIVE_LOGOS_ACTIVE'], 'NO')
            self.assertEqual(settings[conditional], '$(MINIS_NATIVE_LOGOS_ENABLED)')
            for enabled in ('NO', 'YES'):
                for sdk in ('iphoneos26.2', 'iphonesimulator26.2', 'macosx26.2'):
                    for arch in ('arm64', 'x86_64', 'arm64e'):
                        with self.subTest(config=config, enabled=enabled, sdk=sdk, arch=arch):
                            values = dict(settings, SRCROOT=str(nc.ROOT / 'src/ios'))
                            values['MINIS_NATIVE_COMPILER_ACTIVE'] = 'NO'
                            values['MINIS_NATIVE_COMPILER_ENABLED'] = 'NO'
                            active = enabled if sdk.startswith('iphoneos') and arch == 'arm64' else 'NO'
                            values['MINIS_NATIVE_LOGOS_ENABLED'] = enabled
                            values['MINIS_NATIVE_LOGOS_ACTIVE'] = active
                            def expand(value):
                                for _ in range(30):
                                    after = re.sub(r'\$\(([^$()]*)\)', lambda m: str(values.get(m.group(1), '')), value)
                                    if after == value:
                                        return after
                                    value = after
                                self.fail('Cyclic Logos build-setting expansion')
                            macro = expand(settings['MINIS_NATIVE_LOGOS_CPP_DEFINITION'])
                            framework_dir = expand(settings['MINIS_NATIVE_LOGOS_FRAMEWORK_DIR'])
                            link_flags = shlex.split(expand(settings['MINIS_NATIVE_LOGOS_LINK_FLAGS']))
                            self.assertEqual(macro, 'MINIS_NATIVE_LOGOS_ENABLED=' + ('1' if active == 'YES' else '0'))
                            if active == 'YES':
                                self.assertEqual(link_flags, ['-framework', 'perl'])
                                self.assertEqual(Path(framework_dir).resolve(),
                                                 (nc.DEFAULT_INSTALL / 'Vendor/perl.xcframework/ios-arm64').resolve())
                            else:
                                self.assertEqual(link_flags, [])
                                self.assertEqual(framework_dir, '')
        for identifier, obj in objects.items():
            if obj.get('isa') == 'XCBuildConfiguration' and identifier not in configs:
                self.assertFalse(any(k.startswith('MINIS_NATIVE_LOGOS_') for k in obj.get('buildSettings', {})))

    def test_installer_migrates_previous_graph(self):
        import re
        current = pbx.PROJECT.read_text()
        legacy = re.sub(r'^\t{4}"?MINIS_NATIVE_COMPILER_[^\n]*;\n', '', current, flags=re.M)
        legacy = re.sub(r'^\t{5}"\$\(MINIS_NATIVE_COMPILER_(?:CPP_DEFINITION|FRAMEWORK_DIR|LINK_FLAGS)\)",\n', '', legacy, flags=re.M)
        self.assertEqual(pbx.install(legacy), current)
        self.assertEqual(pbx.install(current), current)

    def test_dry_run_never_downloads(self):
        output = io.StringIO()
        with mock.patch.object(nc.urllib.request, 'urlopen', side_effect=AssertionError('network')), contextlib.redirect_stdout(output):
            result = nc.main(['provision', '--dry-run'])
        self.assertEqual(result, 0)
        data = json.loads(output.getvalue())
        self.assertEqual(data['frameworks'], list(nc.NAMES))
        self.assertFalse(data['download'])
        self.assertNotIn('perl', data['frameworks'])

    def test_provision_requires_explicit_permission(self):
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(nc.main(['provision']), 1)

    def archive(self, rows):
        path = self.root / 'fixture.tar.gz'
        with tarfile.open(path, 'w:gz') as tar:
            for name, data, kind in rows:
                item = tarfile.TarInfo(name)
                item.type = kind
                if kind == tarfile.REGTYPE:
                    item.size = len(data)
                    tar.addfile(item, io.BytesIO(data))
                else:
                    item.linkname = '/tmp/escaped'
                    tar.addfile(item)
        return path

    def test_archive_rejects_unsafe_members(self):
        for name, kind in [('../escape', tarfile.REGTYPE), ('/Vendor/escape', tarfile.REGTYPE), ('Vendor/symlink', tarfile.SYMTYPE), ('Vendor/hardlink', tarfile.LNKTYPE), ('Vendor/device', tarfile.CHRTYPE), ('Resources/SDK/file', tarfile.REGTYPE)]:
            with self.subTest(name=name):
                path = self.archive([(name, b'x', kind)])
                with self.assertRaises(ValueError):
                    nc.safe_extract(path, self.root / 'bad')
        path = self.archive([('Vendor/a', b'x', tarfile.REGTYPE)] * 2)
        with self.assertRaises(ValueError):
            nc.safe_extract(path, self.root / 'bad')

    def fixture(self, with_logos=False):
        rows, files = [], {}
        names = nc.NAMES + ((nc.PERL_NAME,) if with_logos else ())
        for name in names:
            base = 'Vendor/' + name + '.xcframework'
            info = plistlib.dumps({'AvailableLibraries': [{'SupportedPlatform': 'ios', 'SupportedArchitectures': ['arm64'], 'LibraryIdentifier': 'ios-arm64', 'LibraryPath': name + '.framework'}]})
            for relative, data in [(base + '/Info.plist', info), (base + '/ios-arm64/' + name + '.framework/' + name, b'MACH-O-FIXTURE-NOT-EXECUTABLE')]:
                rows.append((relative, data, tarfile.REGTYPE))
                files[relative] = hashlib.sha256(data).hexdigest()
        rows.append(('LICENSES/fixture-LICENSE', b'Fixture notice, not actual toolchain', tarfile.REGTYPE))
        path = self.archive(rows)
        lock = {'schema': 1, 'files': files, 'asset': {'url': 'https://invalid.example/no-network', 'sha256': nc.digest(path), 'bytes': path.stat().st_size}}
        return path, lock

    def test_offline_provision_and_tamper(self):
        archive, lock = self.fixture()
        dest = self.root / 'installed'
        with mock.patch.object(nc, 'read_lock', return_value=lock), mock.patch.object(nc.urllib.request, 'urlopen', side_effect=AssertionError('network')), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(nc.main(['provision', '--archive', str(archive), '--install-root', str(dest)]), 0)
            self.assertEqual(len(nc.check_install(dest)), 4)
            self.assertTrue((dest / 'LICENSES/fixture-LICENSE').is_file())
            self.assertFalse((dest / 'Vendor/perl.xcframework').exists())
            binary = next((dest / 'Vendor').rglob('clang'))
            binary.write_bytes(b'tampered')
            with self.assertRaises(ValueError):
                nc.check_install(dest)

    def test_optional_perl_provision_and_verification(self):
        archive, lock = self.fixture(with_logos=True)
        dest = self.root / 'installed-with-logos'
        output = io.StringIO()
        with mock.patch.object(nc, 'read_lock', return_value=lock), \
             mock.patch.object(nc, 'verify_logos_vendor', return_value={}), \
             mock.patch.object(nc.urllib.request, 'urlopen', side_effect=AssertionError('network')), \
             contextlib.redirect_stdout(output):
            self.assertEqual(nc.main(['provision', '--archive', str(archive), '--install-root', str(dest), '--with-logos']), 0)
            self.assertEqual(nc.main(['check', '--install-root', str(dest), '--with-logos']), 0)
        self.assertIn('perl.framework', output.getvalue())
        perl = dest / 'Vendor/perl.xcframework/ios-arm64/perl.framework/perl'
        self.assertEqual(perl.read_bytes(), b'MACH-O-FIXTURE-NOT-EXECUTABLE')
        perl.write_bytes(b'tampered')
        with mock.patch.object(nc, 'read_lock', return_value=lock), \
             mock.patch.object(nc, 'verify_logos_vendor', return_value={}):
            with self.assertRaises(ValueError):
                nc.check_install(dest, with_logos=True)

    def test_check_with_logos_forwards_optional_validation(self):
        output = io.StringIO()
        with mock.patch.object(nc, 'check_install', return_value=[] ) as check_install, \
             contextlib.redirect_stdout(output):
            self.assertEqual(nc.main(['check', '--install-root', str(self.root / 'unused'), '--with-logos']), 0)
        self.assertTrue(check_install.call_args.kwargs['with_logos'])
        self.assertTrue(json.loads(output.getvalue())['logosResources'])

    def test_xcode_phase_forwards_logos_opt_in(self):
        fake_python = self.root / 'python-argv'
        fake_python.write_text('#!/bin/sh\nprintf \'%s\\n\' "$@"\n')
        fake_python.chmod(0o755)
        env = dict(os.environ, TARGET_BUILD_DIR=str(self.root), WRAPPER_NAME='Minis.app',
                   MINIS_NATIVE_COMPILER_ENABLED='YES', MINIS_NATIVE_LOGOS_ENABLED='YES',
                   MINIS_NATIVE_COMPILER_PYTHON=str(fake_python), PLATFORM_NAME='iphoneos',
                   MINIS_NATIVE_COMPILER_SDK_16_4_ROOT='/sdk/iphoneos16.4',
                   MINIS_NATIVE_COMPILER_SDK_26_0_ROOT='/sdk/iphoneos26.0',
                   MINIS_NATIVE_COMPILER_ACCEPT_SDK_LICENSE='YES',
                   ARCHS='arm64', SRCROOT=str(nc.ROOT / 'src/ios'))
        run = subprocess.run(['/bin/sh', str(HERE / 'xcode-phase.sh')], env=env,
                             capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn('--logos-enabled\nYES', run.stdout)
        self.assertIn('--sdk\n16.4=/sdk/iphoneos16.4', run.stdout)
        self.assertIn('--sdk\n26.0=/sdk/iphoneos26.0', run.stdout)
        self.assertIn('--accept-sdk-license', run.stdout)
        self.assertIn('--require-sdk', run.stdout)
        self.assertIn('bundle', run.stdout)

    def test_perl_mach_o_excluded_from_git_source_archives(self):
        binary = 'Vendor/NativeCompiler/PerlFramework/perl'
        attrs = subprocess.run(['git', 'check-attr', 'export-ignore', '--', binary],
                               cwd=nc.ROOT, capture_output=True, text=True, check=True)
        self.assertIn('export-ignore: set', attrs.stdout)
        ignored = subprocess.run(['git', 'check-ignore', '--quiet', binary], cwd=nc.ROOT)
        self.assertEqual(ignored.returncode, 0)

    def test_archive_hash_failure_leaves_no_install(self):
        archive, lock = self.fixture()
        lock['asset']['sha256'] = '0' * 64
        dest = self.root / 'not-installed'
        with mock.patch.object(nc, 'read_lock', return_value=lock), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(nc.main(['provision', '--archive', str(archive), '--install-root', str(dest)]), 1)
        self.assertFalse(dest.exists())

    def test_disabled_and_simulator_need_no_toolchain(self):
        with mock.patch.object(nc, 'check_install', side_effect=AssertionError('toolchain accessed')), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(nc.main(['bundle', '--app', str(self.root / 'Minis.app'), '--enabled', 'NO']), 0)
            self.assertEqual(nc.main(['bundle', '--app', str(self.root / 'Minis.app'), '--enabled', 'YES', '--platform', 'iphonesimulator', '--archs', 'arm64']), 0)

    def test_disabled_xcode_phase_needs_no_python(self):
        env = dict(os.environ, TARGET_BUILD_DIR=str(self.root), WRAPPER_NAME='Minis.app', MINIS_NATIVE_COMPILER_ENABLED='NO', MINIS_NATIVE_COMPILER_PYTHON='not-a-python')
        run = subprocess.run(['/bin/sh', str(HERE / 'xcode-phase.sh')], env=env, capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, run.stderr)

    def test_owned_payload_cleanup(self):
        app = self.root / 'Minis.app'
        owned = app / 'NativeCompiler'
        owned.mkdir(parents=True)
        (owned / 'manifest.json').write_text(json.dumps({'owner': 'OpenMinis.NativeCompiler', 'frameworks': [n + '.framework' for n in nc.NAMES]}))
        for name in nc.NAMES:
            (app / 'Frameworks' / (name + '.framework')).mkdir(parents=True)
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(nc.main(['bundle', '--app', str(app), '--enabled', 'NO']), 0)
        self.assertFalse(owned.exists())
        self.assertFalse(any((app / 'Frameworks').iterdir()))

    def test_dry_bundle_manifest(self):
        output = io.StringIO()
        paths = [self.root / (n + '.framework') for n in nc.NAMES]
        with mock.patch.object(nc, 'check_install', return_value=paths), contextlib.redirect_stdout(output):
            result = nc.main(['bundle', '--app', str(self.root / 'Minis.app'), '--enabled', 'YES', '--platform', 'iphoneos', '--archs', 'arm64', '--dry-run'])
        self.assertEqual(result, 0)
        data = json.loads(output.getvalue())
        self.assertEqual(data['schemaVersion'], 1)
        self.assertEqual(data['compilerEnabled'], True)
        self.assertEqual(data['logosEnabled'], False)
        self.assertEqual(data['sdkVersion'], '')
        self.assertIsNone(data['sdkDirectory'])
        self.assertFalse((self.root / 'Minis.app').exists())

    def test_sdk_fixture_matches_engine_manifest_contract(self):
        # Fabricated SDKs only; no Apple SDK is downloaded or copied.
        paths = [self.root / (n + '.framework') for n in nc.NAMES]

        def make_sdk(version):
            sdk = self.root / ('Fixture-' + version + '.sdk')
            required = ('usr/include/stdio.h', 'usr/include/c++/v1/vector',
                        'usr/lib/libSystem.tbd', 'usr/lib/libobjc.tbd',
                        'usr/lib/libc++.tbd',
                        'System/Library/Frameworks/Foundation.framework/Foundation.tbd',
                        'System/Library/Frameworks/Foundation.framework/Headers/Foundation.h')
            for relative in required:
                path = sdk / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text('fixture-not-Apple-content')
            if version == '26.0':
                (sdk / 'System/Library/SubFrameworks').mkdir(parents=True)
            (sdk / 'SDKSettings.plist').write_bytes(plistlib.dumps({
                'Version': version, 'CanonicalName': 'iphoneos' + version,
                'DefaultProperties': {'PLATFORM_NAME': 'iphoneos'}}))
            return sdk

        sdk16, sdk26 = make_sdk('16.4'), make_sdk('26.0')
        base = ['bundle', '--app', str(self.root / 'Minis.app'), '--enabled', 'YES',
                '--platform', 'iphoneos', '--archs', 'arm64', '--dry-run']
        with mock.patch.object(nc, 'check_install', return_value=paths):
            # Legacy --sdk-root remains valid and carries the SDK in the versioned tree.
            output = io.StringIO()
            args = base + ['--sdk-root', str(sdk16)]
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(nc.main(args), 1)  # acknowledgement is required
            with contextlib.redirect_stdout(output):
                self.assertEqual(nc.main(args + ['--accept-sdk-license']), 0)
            single = json.loads(output.getvalue())
            self.assertEqual(single['sdkVersion'], '16.4')
            self.assertEqual(single['sdkVersions'], ['16.4'])
            self.assertEqual(single['sdkDirectory'], 'NativeCompiler/SDK/16.4')

            # SDK 26.0 is independently supported as a single SDK.
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                self.assertEqual(nc.main(base + ['--sdk', '26.0=' + str(sdk26),
                                                  '--accept-sdk-license']), 0)
            sdk26_only = json.loads(output.getvalue())
            self.assertEqual(sdk26_only['sdkVersion'], '26.0')
            self.assertEqual(sdk26_only['sdkVersions'], ['26.0'])
            self.assertEqual(sdk26_only['sdkDirectory'], 'NativeCompiler/SDK/26.0')

            # Order-independent explicit roots produce engine-compatible manifest metadata.
            output = io.StringIO()
            dual_args = base + ['--sdk', '26.0=' + str(sdk26), '--sdk', '16.4=' + str(sdk16),
                                '--accept-sdk-license']
            with contextlib.redirect_stdout(output):
                self.assertEqual(nc.main(dual_args), 0)
            dual = json.loads(output.getvalue())
            self.assertEqual(dual['sdkVersions'], ['16.4', '26.0'])
            self.assertEqual(dual['sdkVersion'], '')
            self.assertIsNone(dual['sdkDirectory'])
            self.assertEqual(dual['sdkDirectories'], {
                '16.4': 'NativeCompiler/SDK/16.4', '26.0': 'NativeCompiler/SDK/26.0'})

            # A mismatched declaration and duplicate version both fail closed.
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(nc.main(base + ['--sdk', '16.4=' + str(sdk26),
                                                  '--accept-sdk-license']), 1)
                self.assertEqual(nc.main(base + ['--sdk-root', str(sdk16),
                                                  '--sdk', '16.4=' + str(sdk16),
                                                  '--accept-sdk-license']), 1)
                self.assertEqual(nc.main(base + ['--sdk', '17.0=' + str(sdk16),
                                                  '--accept-sdk-license']), 1)

        with self.assertRaises(ValueError):
            nc.check_sdk(sdk16 / 'does-not-exist')
        (sdk16 / 'escape').symlink_to(self.root / 'outside')
        with self.assertRaises(ValueError):
            nc.check_sdk(sdk16)
        (sdk16 / 'escape').unlink()
        settings = plistlib.loads((sdk26 / 'SDKSettings.plist').read_bytes())
        settings['CanonicalName'] = 'iphonesimulator26.0'
        (sdk26 / 'SDKSettings.plist').write_bytes(plistlib.dumps(settings))
        with self.assertRaises(ValueError):
            nc.check_sdk(sdk26)


if __name__ == '__main__':
    unittest.main(verbosity=2)
