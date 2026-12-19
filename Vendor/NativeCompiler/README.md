# Native compiler vendor inventory

This directory is compiler-only, SDK-free vendoring for the optional Minis in-process arm64 dylib compiler. It is not the Dylix application, Remote service, or a complete iOS toolchain distribution.

## Pinned origins

- Dylix: https://github.com/yangokok886/dylix, revision `38b95e3c7a6315b6fab30d4a265132bc5dc24c4a`.
- `dependencies.lock.json`: byte-for-byte copy of that revision, including the original asset URL, size, SHA256, component versions and individual file hashes. Provisioning installs only libLLVM, ios_system, clang and lld; no Perl.
- `ClangResource/include`: unchanged copy of Dylix `Resources/ClangInclude`. Its original `SOURCE.json` identifies https://github.com/holzschu/a-Shell at `a2f5f20b77ea863cfffbbf4f8011f982eb607ea1`, `Resources/usr_old/lib/clang/12.0.0/include`. These are Clang 12 compatibility/intrinsic headers used by Dylix with LLVM 14, not headers relabeled as LLVM 14.
- `source-manifest.json`: SHA256 inventory of each copied source/license/lock file and external license URLs. Verify using `scripts/native-compiler/native_compiler.py check` after provisioning, or the static fixture tests without binaries.

## Original licenses/notices preserved

- `Notices/Dylix-GPL-3.0.txt`: unmodified Dylix GPLv3 text. The engine's extracted/modified implementation retains Dylix attribution and GPL-3.0-or-later headers.
- `Notices/Dylix-UPSTREAM-NOTICES.md`: unmodified upstream notice history, retained for provenance only. Its references to Dylix app UI, Logos, Perl, SDKs and other components do **not** imply those components ship in this integration.
- `Notices/{llvm,clang,lld}-LICENSE.txt`: official LLVM 14.0.0 component license copies, Apache-2.0 with LLVM exceptions and preserved historical notices. Exact download URLs and hashes are in `source-manifest.json`.
- `Notices/ClangResource-12-LICENSE.txt`: official Clang 12.0.0 license for the resource header generation era. Per-file copyright/license notices remain intact.
- `Notices/a-Shell-LICENSE.txt`: original a-Shell BSD-3-Clause license from the exact SOURCE.json revision.
- `Notices/ios_system-LICENSE.txt`: original BSD-3-Clause license from ios_system v3.0.5 tag revision `7658fcf551935b42d6bb5bedc9315d8f53f760c4`.

The pinned framework archive's own complete `LICENSES` directory is required/preserved during provisioning and copied into `NativeCompiler/Notices/ToolchainArchive` when embedding. Vendored standalone license copies supplement rather than replace those notices. No third-party code is claimed as original OpenMinis code. The main project LICENSE and THIRD_PARTY_LICENSES.md remain unchanged.

## Not included / redistribution boundary

No prebuilt compiler binary, Apple SDK, or SDK archive is checked into this directory. Apple SDK contents remain under Apple terms, **not GPL**; never include them in a source patch ZIP. Optional SDK bundling requires a separately supplied legitimately obtained iPhoneOS 16.4 SDK and explicit independent license review/acknowledgement. Do not infer redistribution permission from Dylix's checkout.

Build instructions and unperformed validation stages: `docs/NATIVE_COMPILER_BUILD.md`.
