#!/usr/bin/env python3
"""Fail-closed Xcode archive wrapper for the OpenMinis Compiler edition.

The wrapper opts the Minis app target into its in-process native compiler and
Logos support. It never provisions or downloads compiler assets, never runs
through a shell, and never installs or uploads an app.
"""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import uuid

ROOT = Path(__file__).resolve().parents[2]
PROJECT = "src/ios/Minis.xcodeproj"
NATIVE_COMPILER = ROOT / "scripts" / "native-compiler" / "native_compiler.py"
ARCHIVE_KIND = "Xcode .xcarchive (not IPA)"


class BuildError(Exception):
    """An expected fail-closed validation or build error."""


def parser():
    result = argparse.ArgumentParser(description=__doc__)
    result.add_argument("--sdk-16-4-root", default="auto",
                        help="Required licensed iPhoneOS 16.4 SDK root, or 'auto' for exact xcrun lookup on macOS")
    result.add_argument("--sdk-26-0-root", help="Optional, licensed iPhoneOS 26.0 SDK root")
    result.add_argument("--toolchain-root", default=str(ROOT / "build" / "native-compiler" / "toolchain"),
                        help="Existing pinned native compiler install (must include Logos/Perl)")
    result.add_argument("--accept-sdk-license", action="store_true",
                        help="Acknowledge prior independent review of Apple SDK terms")
    result.add_argument("--team", help="Optional 10-character Apple Development Team ID (not a secret)")
    result.add_argument("--output-root", default=str(ROOT / "build" / "native-compiler" / "edition"),
                        help="Parent directory for unique .xcarchive outputs")
    result.add_argument("--dry-run", action="store_true", help="Validate dependencies and print the exact plan; do not build")
    return result


def _absolute_existing_dir(raw, label):
    if raw is None or not str(raw).strip():
        raise BuildError(label + " is required")
    try:
        path = Path(raw).expanduser().resolve(strict=True)
    except (OSError, RuntimeError) as error:
        raise BuildError(label + " does not resolve: " + str(error))
    if not path.is_dir():
        raise BuildError(label + " is not a directory: " + str(path))
    return path


def _discover_xcode_sdk(version):
    """Resolve an exact installed iPhoneOS SDK through xcrun, never a fallback."""
    if sys.platform != "darwin":
        raise BuildError("automatic Xcode SDK discovery requires macOS; pass an explicit SDK root on macOS")
    sdk_name = "iphoneos" + version
    try:
        result = subprocess.run(["xcrun", "--sdk", sdk_name, "--show-sdk-path"],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                text=True, check=False)
    except OSError as error:
        raise BuildError("Could not invoke xcrun for " + sdk_name + ": " + str(error))
    raw = (result.stdout or "").strip()
    if result.returncode != 0 or not raw:
        detail = (result.stderr or "").strip()
        raise BuildError("Exact " + sdk_name + " is not installed; install/select an Xcode containing iPhoneOS" + version + ".sdk" + (": " + detail if detail else ""))
    return _absolute_existing_dir(raw, "xcrun " + sdk_name + " SDK")


def _resolve_sdk_root(raw, version):
    if raw is None:
        return None
    if str(raw).strip().lower() == "auto":
        return _discover_xcode_sdk(version)
    return _absolute_existing_dir(raw, "--sdk-" + version.replace(".", "-") + "-root")


def _check_sdk_roots(args):
    if not args.accept_sdk_license:
        raise BuildError("Explicit --accept-sdk-license is required after independent Apple SDK terms review")
    sdk16 = _resolve_sdk_root(args.sdk_16_4_root, "16.4")
    sdk26 = (_resolve_sdk_root(args.sdk_26_0_root, "26.0")
             if args.sdk_26_0_root else None)
    # Reuse the SDK contract implemented by native_compiler.py. This validates
    # exact SDK metadata, required headers/stubs and symlinks without installing
    # or copying SDK contents. SDK 26 C++ compatibility always has SDK 16.4.
    try:
        import importlib.util
        spec = importlib.util.spec_from_file_location("openminis_native_compiler", NATIVE_COMPILER)
        if spec is None or spec.loader is None:
            raise BuildError("Cannot load native_compiler.py SDK validator")
        native_compiler = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(native_compiler)
        native_compiler.check_sdk(sdk16, expected_version="16.4")
        if sdk26 is not None:
            native_compiler.check_sdk(sdk26, expected_version="26.0")
    except BuildError:
        raise
    except (OSError, ValueError, KeyError, ImportError) as error:
        raise BuildError("SDK validation failed: " + str(error))
    return sdk16, sdk26


def _check_toolchain(toolchain_root, runner):
    toolchain = Path(toolchain_root).expanduser().resolve()
    if not NATIVE_COMPILER.is_file():
        raise BuildError("Missing native compiler verifier: " + str(NATIVE_COMPILER))
    command = [sys.executable, str(NATIVE_COMPILER), "check", "--with-logos",
               "--install-root", str(toolchain)]
    try:
        result = runner(command, cwd=str(ROOT), stdout=subprocess.PIPE,
                        stderr=subprocess.PIPE, text=True, check=False)
    except OSError as error:
        raise BuildError("Could not run native_compiler.py check: " + str(error))
    if result.returncode != 0:
        detail = ((result.stdout or "") + (result.stderr or "")).strip()
        if len(detail) > 4000:
            detail = detail[-4000:]
        raise BuildError("Pinned compiler/Logos preflight failed; provision explicitly first. " + detail)
    return toolchain


def _archive_command(sdk16, sdk26, toolchain, archive_path, team):
    # Keep this as a list: paths/settings are passed literally, never shell-parsed.
    command = [
        "xcodebuild",
        "-project", PROJECT,
        "-scheme", "Minis",
        "-configuration", "Release",
        "-destination", "generic/platform=iOS",
        "-archivePath", str(archive_path),
        "archive",
        "MINIS_NATIVE_COMPILER_ENABLED=YES",
        "MINIS_NATIVE_LOGOS_ENABLED=YES",
        "MINIS_NATIVE_COMPILER_SDK_16_4_ROOT=" + str(sdk16),
        "MINIS_NATIVE_COMPILER_SDK_26_0_ROOT=" + (str(sdk26) if sdk26 else ""),
        "MINIS_NATIVE_COMPILER_TOOLCHAIN_ROOT=" + str(toolchain),
        "MINIS_NATIVE_COMPILER_ACCEPT_SDK_LICENSE=YES",
    ]
    if team:
        command.append("DEVELOPMENT_TEAM=" + team)
    return command


def execute(args, *, host_platform=None, xcodebuild_lookup=None, runner=None):
    """Validate and either return a dry-run plan or execute the archive build."""
    host_platform = sys.platform if host_platform is None else host_platform
    xcodebuild_lookup = shutil.which if xcodebuild_lookup is None else xcodebuild_lookup
    runner = subprocess.run if runner is None else runner

    if args.team and not re.fullmatch(r"[A-Z0-9]{10}", args.team):
        raise BuildError("--team must be a 10-character uppercase Apple Team ID")
    if not (ROOT / PROJECT / "project.pbxproj").is_file():
        raise BuildError("Expected Minis Xcode project is missing: " + str(ROOT / PROJECT))
    sdk16, sdk26 = _check_sdk_roots(args)
    toolchain = _check_toolchain(args.toolchain_root, runner)

    output_root = Path(args.output_root).expanduser().resolve()
    output_id = str(uuid.uuid4())
    output_dir = output_root / output_id
    archive_path = output_dir / "Minis.xcarchive"
    command = _archive_command(sdk16, sdk26, toolchain, archive_path, args.team)
    base = {
        "archiveKind": ARCHIVE_KIND,
        "ipaProduced": False,
        "outputDirectory": str(output_dir),
        "archivePath": str(archive_path),
        "sdkVersions": ["16.4"] + (["26.0"] if sdk26 else []),
        "toolchainRoot": str(toolchain),
        "logosEnabled": True,
        "provisioningPerformed": False,
    }
    if args.dry_run:
        return ({**base, "ok": True, "status": "planned", "buildPerformed": False,
                 "dependenciesVerified": True, "command": command}, 0)

    if host_platform != "darwin":
        raise BuildError("A real Compiler edition archive requires macOS and Xcode; --dry-run works without them")
    if not xcodebuild_lookup("xcodebuild"):
        raise BuildError("xcodebuild is unavailable; install/select Xcode before a real build")

    # Reserve a unique output directory atomically. Existing output is never
    # removed or overwritten; a failed build's directory is retained for review.
    try:
        output_dir.mkdir(parents=True, exist_ok=False)
    except OSError as error:
        raise BuildError("Cannot reserve fresh archive output directory " + str(output_dir) + ": " + str(error))

    try:
        result = runner(command, cwd=str(ROOT), stdout=sys.stderr,
                        stderr=sys.stderr, check=False)
    except OSError as error:
        raise BuildError("Could not invoke xcodebuild: " + str(error))
    if result.returncode != 0:
        return ({**base, "ok": False, "status": "build_failed", "buildPerformed": True,
                 "exitCode": result.returncode}, result.returncode or 1)

    app_path = archive_path / "Products" / "Applications" / "Minis.app"
    if not archive_path.is_dir() or not (archive_path / "Info.plist").is_file() or not app_path.is_dir():
        return ({**base, "ok": False, "status": "archive_verification_failed",
                 "buildPerformed": True, "error": "xcodebuild succeeded but the expected .xcarchive is incomplete"}, 1)
    return ({**base, "ok": True, "status": "succeeded", "buildPerformed": True,
             "archivedApp": str(app_path)}, 0)


def main(argv=None):
    try:
        args = parser().parse_args(argv)
        result, exit_code = execute(args)
    except BuildError as error:
        result = {"ok": False, "status": "preflight_failed", "buildPerformed": False,
                  "archiveKind": ARCHIVE_KIND, "ipaProduced": False, "error": str(error)}
        exit_code = 2
    except (OSError, ValueError) as error:
        result = {"ok": False, "status": "preflight_failed", "buildPerformed": False,
                  "archiveKind": ARCHIVE_KIND, "ipaProduced": False, "error": str(error)}
        exit_code = 2
    print(json.dumps(result, indent=2, sort_keys=True))
    return exit_code


if __name__ == "__main__":
    sys.exit(main())
