// SPDX-License-Identifier: GPL-3.0-or-later
// NativeCompiler optional Logos preprocessing API.
// Add this file to the app target only when MINIS_NATIVE_LOGOS_ENABLED=1.
#import <Foundation/Foundation.h>
#include <stdio.h>

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSString *const MNCLogosErrorDomain;

/// Capability preflight for embedded Perl 5.34 and vendored Theos Logos.
/// `available` means only that required resources and symbols are present.
FOUNDATION_EXPORT NSDictionary<NSString *, id> *MNCLogosPreflight(void);

/// Run the pinned Logos frontend in-process (no shell or subprocess). Source
/// must be a project-relative .x/.xm in the immutable staging tree. Output is
/// a unique .m/.mm file in buildDirectory. generator is nil or one of
/// internal, MobileSubstrate, libhooker. Call off-main-thread, serialized with
/// all other Perl/stdio users. Returns nil and NSError on any failure.
FOUNDATION_EXPORT NSString * _Nullable MNCLogosPreprocessSource(
    NSString *stagedProjectRoot,
    NSString *sourceRelativePath,
    NSString *buildDirectory,
    NSUInteger sourceIndex,
    NSString * _Nullable generator,
    FILE *log,
    NSError * _Nullable * _Nullable error);
NS_ASSUME_NONNULL_END
