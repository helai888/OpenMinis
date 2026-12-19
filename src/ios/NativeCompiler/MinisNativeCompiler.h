// SPDX-License-Identifier: GPL-3.0-or-later
// Foundation service extracted/adapted from Dylix 38b95e3; see NOTICE.md.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSString *const MinisNativeCompilerErrorDomain;

@interface MinisNativeCompiler : NSObject
/// JSON-safe dictionary. `available` means preflight passed, NOT a verified build.
+ (NSDictionary<NSString *, id> *)capabilities;
/// Synchronous; invoke OFF the main thread. Calls serialize across this service.
/// Inputs: native, app-authorized absolute paths, not iSH guest paths.
/// A unique build-UUID directory is created under outputRoot; no existing output
/// is replaced. A non-nil report is returned even for normal build failures.
/// nil means setup/report persistence failed (inspect NSError). Normal build
/// failures return a report with success=false and an error dictionary, leaving
/// NSError nil; Swift callers must inspect success even when try succeeds.
+ (nullable NSDictionary<NSString *, id> *)buildProjectAtPath:(NSString *)projectRoot
                                           outputDirectory:(NSString *)outputRoot
                                                     error:(NSError * _Nullable * _Nullable)error;
@end
NS_ASSUME_NONNULL_END
