#import "CompilerOffload.h"
#import "NativeOffloadUtils.h"
#include "kernel/native_offload.h"
#if __has_include("MinisNativeCompiler.h")
#import "MinisNativeCompiler.h"
#else
// Exact engine contract; the implementation must be linked, not discovered
// dynamically or silently substituted with a Remote/MCP implementation.
@interface MinisNativeCompiler : NSObject
+ (NSDictionary *)capabilities;
+ (NSDictionary *)buildProjectAtPath:(NSString *)projectRoot
                    outputDirectory:(NSString *)outputRoot error:(NSError **)error;
@end
#endif
#if __has_include("Minis-Swift.h")
#import "Minis-Swift.h"
#elif __has_include("MinisApp-Swift.h")
#import "MinisApp-Swift.h"
#else
@interface CompilerOffloadBridge : NSObject
+ (void)executeWithAction:(NSString *)action project:(NSString * _Nullable)project
               fsContext:(uint64_t)fsContext completion:(void (^)(NSDictionary *))completion;
@end
#endif

NSDictionary *compiler_offload_capabilities(void) { return [MinisNativeCompiler capabilities]; }
NSDictionary *compiler_offload_build(NSString *projectRoot, NSString *outputRoot, NSError **error) {
    return [MinisNativeCompiler buildProjectAtPath:projectRoot outputDirectory:outputRoot error:error];
}

static NSString *const help =
    @"minis-compiler - In-process native iOS compiler (no Remote/MCP)\n"
     "  minis-compiler status [--compact] [-q]\n"
     "  minis-compiler build --project /var/minis/workspace/<project> [--compact] [-q]\n"
     "Build accepts a directory in the calling session's workspace only.\n"
     "Every build requires in-app confirmation. Trusted source only: the compiler\n"
     "runs inside Minis and may read its files; it is NOT a security sandbox.\n"
     "Builds are serialized off the main thread. Reports/logs/artifacts are written\n"
     "under /var/minis/workspace/.minis-compiler/<build-id>/. Nothing is executed,\n"
     "installed or injected. Missing bundled toolchain is reported as unavailable.\n"
     "No output override, arbitrary compiler flags, plugins or scripts are accepted.\n";

// BEGIN KnownOptions
static NSArray<NSString *> *known_options(void) { return @[@"--project="]; }
// END KnownOptions

static int compiler_handler(int argc, char **argv, int stdin_fd, int stdout_fd, int stderr_fd) {
    @autoreleasepool {
        (void)stdin_fd;
        BOOL compact = noff_has_flag(argc, argv, "--compact");
        BOOL quiet = noff_has_flag(argc, argv, "-q") || noff_has_flag(argc, argv, "--quiet");
        NSString *action = argc > 1 ? @(argv[1]) : @"unknown";
        int bad = noff_reject_unknown_options(argc, argv, @"minis-compiler", action,
                                               known_options(), stdout_fd, compact, quiet);
        if (bad >= 0) return bad;
        if (argc == 2 && (noff_has_flag(argc, argv, "--help") || noff_has_flag(argc, argv, "-h"))) {
            noff_emit_help(stderr_fd, help);
            return NOFF_EXIT_SUCCESS;
        }
        NSString *project = nil;
        BOOL valid = [action isEqualToString:@"status"] || [action isEqualToString:@"build"];
        for (int i = 2; i < argc && valid; i++) {
            NSString *arg = @(argv[i]);
            if ([arg isEqualToString:@"--project"] && [action isEqualToString:@"build"] && !project && i + 1 < argc) {
                project = @(argv[++i]);
                valid = [project hasPrefix:@"/"];
            } else if (![@[@"--compact", @"--quiet", @"-q", @"--json"] containsObject:arg]) {
                valid = NO;
            }
        }
        if (!valid || ([action isEqualToString:@"build"] && !project)) {
            noff_emit_json(stdout_fd, noff_json_error(@"minis-compiler", action, NOFF_ERR_INVALID_ARGS,
                @"Use status, or build --project /var/minis/workspace/<project>; no other inputs are supported."), compact, quiet);
            return NOFF_EXIT_INVALID_ARGS;
        }
        // Capture task-local context BEFORE hopping to Swift/another queue.
        uint64_t context = noff_current_fs_context();
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block NSDictionary *response = nil;
        [CompilerOffloadBridge executeWithAction:action project:project fsContext:context completion:^(NSDictionary *value) {
            response = value;
            dispatch_semaphore_signal(done);
        }];
        // Only the guest exec worker waits. The compiler cannot be safely killed
        // in-process; do not time out and pretend its still-running work stopped.
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        noff_emit_json(stdout_fd, response, compact, quiet);
        if ([response[@"ok"] boolValue]) return NOFF_EXIT_SUCCESS;
        NSString *code = response[@"error"][@"code"];
        if ([code isEqualToString:NOFF_ERR_AUTHORIZATION_DENIED]) return NOFF_EXIT_AUTH_DENIED;
        if ([code isEqualToString:NOFF_ERR_NOT_AVAILABLE] || [code isEqualToString:@"busy"]) return NOFF_EXIT_NOT_AVAILABLE;
        if ([code isEqualToString:NOFF_ERR_INVALID_ARGS]) return NOFF_EXIT_INVALID_ARGS;
        return NOFF_EXIT_ERROR;
    }
}
void compiler_offload_register(void) {
    int result = native_offload_add_handler("minis-compiler", compiler_handler);
    if (result == 0) noff_ensure_guest_stub("/usr/local/bin/minis-compiler");
    else NSLog(@"NativeOffloads: minis-compiler registration failed (%d)", result);
}
