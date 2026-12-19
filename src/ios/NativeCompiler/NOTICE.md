# Dylix provenance and license notice

Dylix original code and modifications
Copyright (C) 2026 Dylix contributors
SPDX-License-Identifier: GPL-3.0-or-later

Source: https://github.com/yangokok886/dylix
Pinned source revision: `38b95e3c7a6315b6fab30d4a265132bc5dc24c4a`.

`MNCToolchain.m` is a modified extraction of `App/main.m`'s ToolInvocation,
invokeTool and runToolOutput (LLVM 14 cc1 and reusable Mach-O LLD entrypoints).
`MinisNativeCompiler.m` adapts CompilerController's per-source arguments,
Darwin unwind/frame-pointer defaults, Objective-C/C++ flags, and link-once
pipeline. The Foundation API, bounded read-only staging, strict config subset,
preflight, Mach-O checks, manifest/reporting and dynamic ios_system function binding with compiler-managed TLS
are local port modifications. This is not a transplant of Dylix's UIKit app,
Remote service, package signing, injection, Perl/Logos, AI or Git dependencies.
Modified port prepared for OpenMinis in 2026.

This adaptation is free software: you may redistribute it and/or modify it
under the GNU General Public License as published by the Free Software
Foundation, either version 3 of the License, or (at your option) any later
version. It is provided WITHOUT ANY WARRANTY; without even the implied warranty
of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. The complete GPL v3
text is already distributed in OpenMinis `LICENSE` at the repository root
(`../../../LICENSE` relative to this directory). Preserve this notice,
license text and corresponding source when redistributing covered code.

Separately provisioned components retain their licenses: LLVM/Clang/LLD are
Apache-2.0 with LLVM exceptions; ios_system is BSD-3-Clause. Preserve their full
notices when bundling frameworks. Dylix's dependencies.lock.json pins LLVM
14.0.0 / ios_system 3.0.5 asset SHA-256
`8fd21764e9988d54bb24e356cfbd3093bac6c66825fd073ee9d38360bec9d6b4`.
Dylix Resources/ClangInclude is a Clang 12/a-Shell compatibility header set;
keep its own provenance and license rather than labelling it LLVM 14 output.
No Apple SDK redistribution rights are granted by GPL or this notice.

Fork-specific cc1 evidence (read-only source inspection, not runtime proof):
https://github.com/holzschu/llvm-project/blob/14.0.0/clang/tools/driver/driver.cpp
ExecuteCC1Tool uses `cc1_main(makeArrayRef(ArgV).slice(1), ...)`, retaining
`-cc1`. This port matches that pinned fork and Dylix exactly.
