#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Optional Xcode phase. No downloads, and no Python/toolchain needed by default.
set -eu
APP="${TARGET_BUILD_DIR:?}/${WRAPPER_NAME:?}"
ENABLED="${MINIS_NATIVE_COMPILER_ENABLED:-NO}"
LOGOS_ENABLED="${MINIS_NATIVE_LOGOS_ENABLED:-NO}"
if { [ "$ENABLED" != YES ] && [ "$LOGOS_ENABLED" != YES ]; } || [ "${PLATFORM_NAME:-}" != iphoneos ]; then
    if [ ! -f "$APP/NativeCompiler/manifest.json" ]; then
        echo 'note: native compiler/Logos disabled or unavailable; no optional resources required'
        exit 0
    fi
fi
PYTHON="${MINIS_NATIVE_COMPILER_PYTHON:-python3}"
if ! command -v "$PYTHON" >/dev/null 2>&1; then
    echo 'error: optional native compiler embedding requires Python 3.9+; set MINIS_NATIVE_COMPILER_PYTHON' >&2
    exit 1
fi
SDK16_ROOT="${MINIS_NATIVE_COMPILER_SDK_16_4_ROOT:-}"
SDK26_ROOT="${MINIS_NATIVE_COMPILER_SDK_26_0_ROOT:-}"
LEGACY_SDK_ROOT="${MINIS_NATIVE_COMPILER_SDK_ROOT:-}"
# A compiler-enabled device build must resolve the exact supported SDK locally.
# `auto` means xcrun lookup only; it never chooses the newest SDK or downloads.
resolve_exact_sdk() {
    version="$1"
    name="iphoneos${version}"
    if ! command -v xcrun >/dev/null 2>&1; then
        echo "error: exact ${name}.sdk is required; xcrun is unavailable" >&2
        exit 1
    fi
    path="$(xcrun --sdk "$name" --show-sdk-path 2>/dev/null || true)"
    if [ -z "$path" ] || [ ! -d "$path" ]; then
        echo "error: exact ${name}.sdk is not installed; refusing SDK fallback" >&2
        exit 1
    fi
    printf '%s' "$path"
}
if [ "$ENABLED" = YES ] && [ "${PLATFORM_NAME:-}" = iphoneos ] && [ "${ARCHS:-}" = arm64 ]; then
    if [ -n "$LEGACY_SDK_ROOT" ] && { [ -n "$SDK16_ROOT" ] || [ -n "$SDK26_ROOT" ]; }; then
        echo 'error: use either MINIS_NATIVE_COMPILER_SDK_ROOT or versioned SDK root settings, not both' >&2
        exit 1
    fi
    if [ -z "$LEGACY_SDK_ROOT" ] && { [ -z "$SDK16_ROOT" ] || [ "$SDK16_ROOT" = auto ]; }; then
        SDK16_ROOT="$(resolve_exact_sdk 16.4)"
    fi
    if [ "$SDK26_ROOT" = auto ]; then
        SDK26_ROOT="$(resolve_exact_sdk 26.0)"
    fi
fi
SCRIPT="$SRCROOT/../../scripts/native-compiler/native_compiler.py"
set -- bundle --app "$APP" --enabled "$ENABLED" --logos-enabled "$LOGOS_ENABLED" --platform "${PLATFORM_NAME:-unknown}" --archs "${ARCHS:-}"
if [ "$ENABLED" = YES ] && [ "${PLATFORM_NAME:-}" = iphoneos ] && [ "${ARCHS:-}" = arm64 ]; then
    set -- "$@" --require-sdk
fi
if [ -n "${MINIS_NATIVE_COMPILER_TOOLCHAIN_ROOT:-}" ]; then
    set -- "$@" --install-root "$MINIS_NATIVE_COMPILER_TOOLCHAIN_ROOT"
fi
if [ -n "$LEGACY_SDK_ROOT" ]; then
    set -- "$@" --sdk-root "$LEGACY_SDK_ROOT"
fi
if [ -n "$SDK16_ROOT" ]; then
    set -- "$@" --sdk "16.4=$SDK16_ROOT"
fi
if [ -n "$SDK26_ROOT" ]; then
    set -- "$@" --sdk "26.0=$SDK26_ROOT"
fi
if [ "${MINIS_NATIVE_COMPILER_ACCEPT_SDK_LICENSE:-NO}" = YES ]; then
    set -- "$@" --accept-sdk-license
fi
exec "$PYTHON" "$SCRIPT" "$@"
