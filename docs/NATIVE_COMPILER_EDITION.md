# OpenMinis Compiler edition archive

This optional wrapper builds an Xcode **`.xcarchive` only** with the local `minis-compiler` and Logos/Perl switches enabled. It does not produce an IPA, provision/download an Apple SDK, sign/install to a device, inject, or run generated code. The source app defaults remain disabled; use the explicit compiler-edition archive only after independently reviewing Apple SDK license terms.

Requirements: macOS with selected Xcode and `xcodebuild`; licensed iPhoneOS SDK 16.4 (required) and optionally SDK 26.0; the hash-verified Dylix toolchain provisioned with Logos/Perl; a working OpenMinis app build environment. SDK 26 C++/Objective-C++ compatibility depends on SDK 16.4 headers. A Team ID may be supplied to Xcode, but this does not create profiles or certify device installation.

First, validate dependencies and inspect the command without building:

```sh
python3 scripts/native-compiler/build_compiler_app.py \
  --sdk-16-4-root /absolute/path/iPhoneOS16.4.sdk \
  --toolchain-root /absolute/path/to/native-compiler/toolchain \
  --accept-sdk-license --dry-run
```

To make a real archive, remove `--dry-run`; optionally provide `--sdk-26-0-root /absolute/path/iPhoneOS26.0.sdk` and `--team ABCDE12345`. Each invocation reserves a unique output directory beneath `build/native-compiler/edition/`; existing directories are never replaced, and failed archives remain for diagnosis. Review Xcode output and verify `Minis.xcarchive/Products/Applications/Minis.app`. The wrapper reports JSON and makes no claim about a successful device install or runtime.

Portable guard tests (not an Xcode build):

```sh
python3 scripts/native-compiler/test_build_compiler_app.py
python3 scripts/native-compiler/test_compiler_edition.py
```

For the actual on-device project workflow after installing a suitably built app, see `NATIVE_COMPILER_AGENT_WORKFLOW.md`. The sample there compiles only when run in the enabled app and approved through its per-build confirmation UI.
