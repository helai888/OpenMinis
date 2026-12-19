#!/usr/bin/env python3
"""Portable stdlib tests for the Compiler edition archive wrapper."""
import json
import plistlib
from pathlib import Path
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_compiler_app as build  # noqa: E402


class CompilerAppBuildTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.sdk16 = self.make_sdk("16.4")
        self.sdk26 = self.make_sdk("26.0")
        self.toolchain = self.root / "toolchain-fixture"
        self.output = self.root / "archives"

    def make_sdk(self, version):
        sdk = self.root / ("iPhoneOS" + version + ".sdk")
        for relative in (
            "usr/include/stdio.h", "usr/include/c++/v1/vector",
            "usr/lib/libSystem.tbd", "usr/lib/libobjc.tbd", "usr/lib/libc++.tbd",
            "System/Library/Frameworks/Foundation.framework/Foundation.tbd",
            "System/Library/Frameworks/Foundation.framework/Headers/Foundation.h",
        ):
            path = sdk / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("synthetic fixture\n")
        if version == "26.0":
            (sdk / "System/Library/SubFrameworks").mkdir(parents=True)
        metadata = {"Version": version, "CanonicalName": "iphoneos" + version,
                    "DefaultProperties": {"PLATFORM_NAME": "iphoneos"}}
        (sdk / "SDKSettings.plist").write_bytes(plistlib.dumps(metadata))
        return sdk

    def args(self, *extra, sdk16=None, sdk26=None, accept=True):
        values = []
        if sdk16 is not None:
            values += ["--sdk-16-4-root", str(sdk16)]
        else:
            values += ["--sdk-16-4-root", str(self.sdk16)]
        if sdk26 is not None:
            values += ["--sdk-26-0-root", str(sdk26)]
        values += ["--toolchain-root", str(self.toolchain), "--output-root", str(self.output)]
        if accept:
            values.append("--accept-sdk-license")
        values += list(extra)
        return build.parser().parse_args(values)

    @staticmethod
    def successful_check(*command, **kwargs):
        return SimpleNamespace(returncode=0, stdout='{"verified": true}', stderr="")

    def test_dry_run_validates_without_requiring_xcodebuild_or_creating_output(self):
        calls = []
        def runner(command, **kwargs):
            calls.append((command, kwargs))
            return self.successful_check()
        args = self.args("--dry-run")
        plan, code = build.execute(args, host_platform="linux",
                                   xcodebuild_lookup=lambda _name: self.fail("dry-run looked up Xcode"),
                                   runner=runner)
        self.assertEqual(code, 0)
        self.assertTrue(plan["ok"])
        self.assertEqual(plan["status"], "planned")
        self.assertFalse(plan["buildPerformed"])
        self.assertTrue(plan["dependenciesVerified"])
        self.assertEqual(plan["archiveKind"], "Xcode .xcarchive (not IPA)")
        self.assertFalse(plan["ipaProduced"])
        self.assertFalse(self.output.exists())
        self.assertEqual(len(calls), 1)
        checked = calls[0][0]
        self.assertEqual(checked[1], str(build.NATIVE_COMPILER))
        self.assertIn("check", checked)
        self.assertIn("--with-logos", checked)
        self.assertNotIn("provision", checked)
        self.assertNotIn("--download", checked)

    def test_missing_license_acknowledgment_fails_before_subprocess(self):
        args = self.args("--dry-run", accept=False)
        with mock.patch.object(build.subprocess, "run") as runner:
            with self.assertRaisesRegex(build.BuildError, "--accept-sdk-license"):
                build.execute(args, host_platform="linux")
            runner.assert_not_called()

    def test_default_sdk_uses_exact_xcode_lookup_and_fails_closed_off_macos(self):
        args = build.parser().parse_args(["--toolchain-root", str(self.toolchain),
                                          "--accept-sdk-license", "--dry-run"])
        with mock.patch.object(build.subprocess, "run") as runner:
            with self.assertRaisesRegex(build.BuildError, "automatic Xcode SDK discovery requires macOS"):
                build.execute(args, host_platform="linux")
            runner.assert_not_called()

    def test_sdk_declared_as_16_4_must_really_be_16_4(self):
        args = self.args("--dry-run", sdk16=self.sdk26)
        with mock.patch.object(build.subprocess, "run") as runner:
            with self.assertRaisesRegex(build.BuildError, "SDK path declared as 16.4"):
                build.execute(args, host_platform="linux")
            runner.assert_not_called()

    def test_pinned_logos_check_failure_stops_before_build(self):
        calls = []
        def runner(command, **kwargs):
            calls.append(command)
            return SimpleNamespace(returncode=1, stdout="", stderr="Perl framework absent")
        args = self.args("--dry-run")
        with self.assertRaisesRegex(build.BuildError, "provision explicitly first"):
            build.execute(args, host_platform="linux", runner=runner)
        self.assertEqual(len(calls), 1)
        self.assertIn("--with-logos", calls[0])
        self.assertNotIn("provision", calls[0])

    def test_real_build_uses_exact_compiler_edition_argv_and_verifies_archive(self):
        calls = []
        def runner(command, **kwargs):
            calls.append((command, kwargs))
            self.assertNotIn("shell", kwargs)
            if command[0] == sys.executable:
                self.assertEqual(command[2:4], ["check", "--with-logos"])
                return self.successful_check()
            self.assertEqual(command[0], "xcodebuild")
            archive = Path(command[command.index("-archivePath") + 1])
            (archive / "Info.plist").parent.mkdir(parents=True, exist_ok=True)
            (archive / "Info.plist").write_bytes(plistlib.dumps({"fixture": True}))
            (archive / "Products/Applications/Minis.app").mkdir(parents=True)
            return SimpleNamespace(returncode=0, stdout=None, stderr=None)

        args = self.args("--team", "ABCDE12345", sdk26=self.sdk26)
        result, code = build.execute(args, host_platform="darwin",
                                     xcodebuild_lookup=lambda name: "/Applications/Xcode.app/Contents/Developer/usr/bin/" + name,
                                     runner=runner)
        self.assertEqual(code, 0)
        self.assertEqual(result["status"], "succeeded")
        self.assertTrue(result["buildPerformed"])
        self.assertFalse(result["ipaProduced"])
        self.assertTrue(Path(result["archivePath"]).is_dir())
        self.assertEqual(len(calls), 2)
        command, kwargs = calls[1]
        self.assertEqual(command[:12], [
            "xcodebuild", "-project", "src/ios/Minis.xcodeproj", "-scheme", "Minis",
            "-configuration", "Release", "-destination", "generic/platform=iOS",
            "-archivePath", result["archivePath"], "archive",
        ])
        expected_settings = {
            "MINIS_NATIVE_COMPILER_ENABLED=YES",
            "MINIS_NATIVE_LOGOS_ENABLED=YES",
            "MINIS_NATIVE_COMPILER_SDK_16_4_ROOT=" + str(self.sdk16.resolve()),
            "MINIS_NATIVE_COMPILER_SDK_26_0_ROOT=" + str(self.sdk26.resolve()),
            "MINIS_NATIVE_COMPILER_TOOLCHAIN_ROOT=" + str(self.toolchain.resolve()),
            "MINIS_NATIVE_COMPILER_ACCEPT_SDK_LICENSE=YES",
            "DEVELOPMENT_TEAM=ABCDE12345",
        }
        self.assertTrue(expected_settings.issubset(set(command)))
        self.assertNotIn("CODE_SIGNING_IDENTITY", " ".join(command))
        self.assertNotIn("API_KEY", " ".join(command))
        self.assertEqual(kwargs["cwd"], str(build.ROOT))

    def test_real_build_rejects_non_macos_without_invoking_xcode(self):
        args = self.args()
        calls = []
        def runner(command, **kwargs):
            calls.append(command)
            return self.successful_check()
        with self.assertRaisesRegex(build.BuildError, "requires macOS and Xcode"):
            build.execute(args, host_platform="linux",
                          xcodebuild_lookup=lambda _name: self.fail("looked up Xcode"),
                          runner=runner)
        self.assertEqual(len(calls), 1)  # read-only native compiler preflight only

    def test_existing_uuid_output_is_never_overwritten(self):
        output_id = "00000000-0000-0000-0000-000000000001"
        existing = self.output / output_id
        existing.mkdir(parents=True)
        args = self.args()
        calls = []
        def runner(command, **kwargs):
            calls.append(command)
            return self.successful_check()
        with mock.patch.object(build.uuid, "uuid4", return_value=SimpleNamespace(__str__=lambda _self: output_id)):
            # uuid.uuid4() is stringified; provide a stable UUID-shaped object.
            class FakeUUID:
                def __str__(self):
                    return output_id
            with mock.patch.object(build.uuid, "uuid4", return_value=FakeUUID()):
                with self.assertRaisesRegex(build.BuildError, "Cannot reserve fresh archive"):
                    build.execute(args, host_platform="darwin", xcodebuild_lookup=lambda _: "/xcodebuild",
                                  runner=runner)
        self.assertEqual(len(calls), 1)  # only the read-only native compiler check ran
        self.assertTrue(existing.is_dir())


if __name__ == "__main__":
    unittest.main()
