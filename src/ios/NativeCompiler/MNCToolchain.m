// SPDX-License-Identifier: GPL-3.0-or-later
// Modified extraction of Dylix App/main.m ToolInvocation/runToolOutput,
// revision 38b95e3, Copyright (C) 2026 Dylix contributors. See NOTICE.md.
#import <Foundation/Foundation.h>
#import <TargetConditionals.h>
#import <dlfcn.h>
#import <pthread.h>
#import <stdbool.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#if defined(MINIS_NATIVE_COMPILER_ENABLED) && MINIS_NATIVE_COMPILER_ENABLED && !TARGET_OS_SIMULATOR && defined(__arm64__) && __has_include(<ios_system/ios_system.h>)
#import <ios_system/ios_system.h>
#define MNC_HAS_NATIVE_TLS 1
#else
#define MNC_HAS_NATIVE_TLS 0
#endif

// LLVM 14 ArrayRef<const char *> ABI: pointer + size; NOT a generic LLVM API.
typedef struct { const char *const *data; size_t size; } MNCArgv;
typedef int (*MNCCC1)(MNCArgv, const char *, void *);
typedef bool (*MNCLink)(MNCArgv, bool, void *, void *);
// TLS uses the pinned ios_system header and compiler-managed access only.
static void *iosHandle, *llvmHandle, *clangHandle, *lldHandle; // Never dlclose LLVM.
static MNCCC1 cc1Entry;
static MNCLink linkEntry;
static void *(*llvmOut)(void), *(*llvmErr)(void);
static void (*resetOptions)(void), (*removeHandler)(void);
static void (*switchSession)(const void *), (*closeSession)(const void *);
static void (*setStreams)(FILE *, FILE *, FILE *);
static int (*setEnvironment)(const char *, const char *, int), (*commandStatus)(void);

// These are the only deployment SDK releases this engine has reviewed. The
// per-app resource bundle may carry either one; projects must request the exact
// installed version rather than being silently compiled against another SDK.
static NSArray<NSString *> *MNCSupportedSDKVersions(void) { return @[@"16.4", @"26.0"]; }

static NSDictionary *MNCReadSDKSettings(NSString *sdk) {
    NSData *data = [NSData dataWithContentsOfFile:[sdk stringByAppendingPathComponent:@"SDKSettings.plist"]];
    id value = data ? [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:nil error:nil] : nil;
    if (![value isKindOfClass:NSDictionary.class]) {
        data = [NSData dataWithContentsOfFile:[sdk stringByAppendingPathComponent:@"SDKSettings.json"]];
        value = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    }
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

// SDK validation is metadata- and path-based. The build payload supplies one or
// both licensed SDK roots as NativeCompiler/SDK/<version>; legacy single-root
// bundles at NativeCompiler/SDK remain readable when the manifest has sdkVersion.
static BOOL MNCValidateSDK(NSString *sdkPath, NSString *version, NSMutableArray *missing) {
    if (![MNCSupportedSDKVersions() containsObject:version]) {
        [missing addObject:[NSString stringWithFormat:@"Unsupported bundled SDK version %@", version ?: @""]]; return NO;
    }
    NSDictionary *settings = MNCReadSDKSettings(sdkPath);
    id defaults = settings[@"DefaultProperties"];
    BOOL matches = [settings[@"Version"] isEqual:version] &&
        [settings[@"CanonicalName"] isEqual:[@"iphoneos" stringByAppendingString:version]] &&
        [defaults isKindOfClass:NSDictionary.class] && [defaults[@"PLATFORM_NAME"] isEqual:@"iphoneos"];
    if (!matches) [missing addObject:[NSString stringWithFormat:@"SDK/%@ SDKSettings Version/CanonicalName must identify iPhoneOS %@", version, version]];
    BOOL ready = matches;
    NSArray<NSString *> *required = @[@"usr/include/stdio.h", @"usr/include/c++/v1/vector", @"usr/lib/libSystem.tbd",
        @"usr/lib/libobjc.tbd", @"usr/lib/libc++.tbd", @"System/Library/Frameworks/Foundation.framework/Foundation.tbd",
        @"System/Library/Frameworks/Foundation.framework/Headers/Foundation.h"];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *relative in required) {
        BOOL directory = NO;
        if (![fm fileExistsAtPath:[sdkPath stringByAppendingPathComponent:relative] isDirectory:&directory] || directory) {
            [missing addObject:[NSString stringWithFormat:@"SDK/%@/%@", version, relative]]; ready = NO;
        }
    }
    BOOL frameworksDirectory = NO;
    NSString *frameworks = [sdkPath stringByAppendingPathComponent:@"System/Library/Frameworks"];
    if (![fm fileExistsAtPath:frameworks isDirectory:&frameworksDirectory] || !frameworksDirectory) {
        [missing addObject:[NSString stringWithFormat:@"SDK/%@/System/Library/Frameworks is required", version]]; ready = NO;
    }
    if ([version isEqual:@"26.0"]) {
        BOOL subframeworksDirectory = NO;
        NSString *subframeworks = [sdkPath stringByAppendingPathComponent:@"System/Library/SubFrameworks"];
        if (![fm fileExistsAtPath:subframeworks isDirectory:&subframeworksDirectory] || !subframeworksDirectory) {
            [missing addObject:@"SDK/26.0/System/Library/SubFrameworks is required for SDK26 framework lookup"]; ready = NO;
        }
    }
    return ready;
}

// Internal functions; caller MUST hold the MinisNativeCompiler class monitor.
NSDictionary *MNCPreflight(void) {
    NSBundle *bundle = NSBundle.mainBundle;
    NSString *root = [bundle.resourcePath stringByAppendingPathComponent:@"NativeCompiler"];
    NSString *headers = [root stringByAppendingPathComponent:@"ClangResource/include"];
    NSMutableArray *missing = [NSMutableArray array]; NSFileManager *fm = NSFileManager.defaultManager;
    NSData *json = [NSData dataWithContentsOfFile:[root stringByAppendingPathComponent:@"manifest.json"]];
    id value = json ? [NSJSONSerialization JSONObjectWithData:json options:0 error:nil] : nil;
    NSDictionary *manifest = [value isKindOfClass:NSDictionary.class] ? value : @{};
    if (![manifest[@"schemaVersion"] isEqual:@1] || ![manifest[@"llvmVersion"] isEqual:@"14.0.0"])
        [missing addObject:@"NativeCompiler/manifest.json: schemaVersion=1, llvmVersion=14.0.0"];

    NSString *manifestSDK = [manifest[@"sdkVersion"] isKindOfClass:NSString.class] ? manifest[@"sdkVersion"] : @"";
    id rawSDKVersions = manifest[@"sdkVersions"];
    BOOL hasSDKVersionList = [rawSDKVersions isKindOfClass:NSArray.class];
    NSMutableArray<NSString *> *declaredSDKVersions = [NSMutableArray array];
    BOOL sdkMappingValid = YES;
    if (hasSDKVersionList) {
        NSMutableSet *seen = [NSMutableSet set];
        for (id version in (NSArray *)rawSDKVersions) {
            if (![version isKindOfClass:NSString.class] || ![MNCSupportedSDKVersions() containsObject:version] || [seen containsObject:version]) {
                sdkMappingValid = NO; continue;
            }
            [seen addObject:version]; [declaredSDKVersions addObject:version];
        }
        if (declaredSDKVersions.count == 1 && ![manifestSDK isEqual:declaredSDKVersions.firstObject]) sdkMappingValid = NO;
        if (declaredSDKVersions.count != 1 && manifestSDK.length) sdkMappingValid = NO;
        if (!sdkMappingValid) [missing addObject:@"NativeCompiler/manifest.json sdkVersion/sdkVersions mapping is invalid"];
    } else if ([MNCSupportedSDKVersions() containsObject:manifestSDK]) {
        // Compatibility with older one-SDK manifests.
        [declaredSDKVersions addObject:manifestSDK];
    } else {
        [missing addObject:@"NativeCompiler/manifest.json must declare SDK 16.4 and/or 26.0"];
    }

    NSMutableDictionary<NSString *, NSString *> *sdkPaths = [NSMutableDictionary dictionary];
    for (NSString *version in declaredSDKVersions) {
        NSString *versioned = [root stringByAppendingPathComponent:[@"SDK/" stringByAppendingString:version]];
        BOOL directory = NO;
        if ([fm fileExistsAtPath:versioned isDirectory:&directory] && directory) sdkPaths[version] = versioned;
        else if (!hasSDKVersionList && declaredSDKVersions.count == 1) {
            NSString *legacy = [root stringByAppendingPathComponent:@"SDK"];
            if ([fm fileExistsAtPath:legacy isDirectory:&directory] && directory) sdkPaths[version] = legacy;
        }
    }
    NSMutableDictionary<NSString *, NSString *> *validSDKPaths = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *validSDKVersions = [NSMutableArray array];
    for (NSString *version in declaredSDKVersions) {
        NSString *path = sdkPaths[version];
        NSMutableArray *sdkErrors = [NSMutableArray array];
        if (path && MNCValidateSDK(path, version, sdkErrors)) {
            validSDKPaths[version] = path; [validSDKVersions addObject:version];
        } else if (sdkErrors.count) [missing addObjectsFromArray:sdkErrors];
        else [missing addObject:[NSString stringWithFormat:@"SDK/%@ resource directory is missing", version]];
    }
    if (!validSDKVersions.count) [missing addObject:@"No valid SDK resources found; provide licensed SDK 16.4 and/or 26.0"];
    NSString *selectedSDK = manifestSDK.length ? manifestSDK : (validSDKVersions.count == 1 ? validSDKVersions.firstObject : @"");
    NSString *sdk = selectedSDK.length ? (validSDKPaths[selectedSDK] ?: @"") : @"";

    for (NSString *relative in @[@"ClangResource/include/stddef.h", @"ClangResource/include/stdarg.h"]) {
        BOOL directory = NO;
        if (![fm fileExistsAtPath:[root stringByAppendingPathComponent:relative] isDirectory:&directory] || directory) [missing addObject:relative];
    }
#if TARGET_OS_SIMULATOR || !defined(__arm64__)
    [missing addObject:@"Requires an arm64 iOS device; Simulator is unsupported"];
#endif
#if !MNC_HAS_NATIVE_TLS
    [missing addObject:@"Enable MINIS_NATIVE_COMPILER_ENABLED=1 with pinned ios_system headers and link -framework ios_system (device arm64 only)"];
#endif
    NSMutableDictionary *paths = [NSMutableDictionary dictionary];
    for (NSString *name in @[@"ios_system", @"libLLVM", @"clang", @"lld"]) {
        NSString *path = [bundle.privateFrameworksPath stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.framework/%@", name, name]];
        if (!path || ![fm fileExistsAtPath:path]) [missing addObject:[NSString stringWithFormat:@"Frameworks/%@.framework/%@", name, name]];
        else paths[name] = path;
    }
    if (!missing.count) {
        void **handles[] = {&iosHandle, &llvmHandle, &clangHandle, &lldHandle};
        NSArray *names = @[@"ios_system", @"libLLVM", @"clang", @"lld"];
        for (NSUInteger i = 0; i < names.count; ++i) {
            if (!*handles[i]) *handles[i] = dlopen([paths[names[i]] fileSystemRepresentation], RTLD_NOW | RTLD_GLOBAL);
            if (!*handles[i]) { const char *reason = dlerror(); [missing addObject:reason ? @(reason) : @"Cannot load embedded framework"]; break; }
        }
        if (!missing.count) {
            cc1Entry = (MNCCC1)dlsym(clangHandle, "_Z8cc1_mainN4llvm8ArrayRefIPKcEES2_Pv");
            linkEntry = (MNCLink)dlsym(lldHandle, "_ZN3lld5macho4linkEN4llvm8ArrayRefIPKcEEbRNS1_11raw_ostreamES7_");
            llvmOut = (void *(*)(void))dlsym(llvmHandle, "_ZN4llvm4outsEv");
            llvmErr = (void *(*)(void))dlsym(llvmHandle, "_ZN4llvm4errsEv");
            resetOptions = (void (*)(void))dlsym(llvmHandle, "_ZN4llvm2cl25ResetAllOptionOccurrencesEv");
            removeHandler = (void (*)(void))dlsym(llvmHandle, "_ZN4llvm26remove_fatal_error_handlerEv");
            switchSession = (void (*)(const void *))dlsym(iosHandle, "ios_switchSession");
            closeSession = (void (*)(const void *))dlsym(iosHandle, "ios_closeSession");
            setStreams = (void (*)(FILE *, FILE *, FILE *))dlsym(iosHandle, "ios_setStreams");
            setEnvironment = (int (*)(const char *, const char *, int))dlsym(iosHandle, "ios_setenv");
            commandStatus = (int (*)(void))dlsym(iosHandle, "ios_getCommandStatus");
            if (!cc1Entry || !linkEntry || !llvmOut || !llvmErr || !resetOptions || !removeHandler || !switchSession || !closeSession ||
                !setStreams || !setEnvironment || !commandStatus)
                [missing addObject:@"Required pinned LLVM 14 / ios_system 3.0.5 reusable entry missing"];
        }
    }
    return @{ @"available": @(!missing.count), @"missing": missing, @"sdk": sdk, @"sdks": validSDKPaths, @"headers": headers,
             @"resources": root, @"llvmVersion": @"14.0.0", @"sdkVersion": validSDKVersions.count == 1 ? validSDKVersions.firstObject : @"",
             @"sdkVersions": validSDKVersions, @"supportedSDKVersions": MNCSupportedSDKVersions() };
}

typedef struct { int argc; char **argv; BOOL compile; FILE *input, *log; int status; } MNCCall;
static void MNCFinish(void *opaque) {
    MNCCall *call = opaque;
    if (call->status == -999) call->status = commandStatus();
    removeHandler(); fflush(call->log); closeSession(call);
}
static void *MNCWorker(void *opaque) {
    MNCCall *call = opaque;
    @autoreleasepool {
        switchSession(call); setStreams(call->input, call->log, call->log);
#if MNC_HAS_NATIVE_TLS
        thread_stdin = call->input; thread_stdout = call->log; thread_stderr = call->log;
#else
        call->status = 127; closeSession(call); return NULL;
#endif
        setEnvironment("SYSROOT", NSBundle.mainBundle.bundlePath.fileSystemRepresentation, 1);
        setEnvironment("APPDIR", NSBundle.mainBundle.bundlePath.fileSystemRepresentation, 1);
        pthread_cleanup_push(MNCFinish, call);
        resetOptions();
        if (call->compile) {
            // Pinned holzschu/llvm-project 14.0.0 driver.cpp ExecuteCC1Tool
            // calls cc1_main(makeArrayRef(ArgV).slice(1), ...), retaining '-cc1'.
            // Match Dylix and that fork's entry contract, not upstream guesses.
            MNCArgv args = {(const char *const *)(call->argv + 1), (size_t)call->argc - 1};
            call->status = cc1Entry(args, call->argv[0], (void *)cc1Entry);
        } else {
            MNCArgv args = {(const char *const *)call->argv, (size_t)call->argc};
            call->status = linkEntry(args, false, llvmOut(), llvmErr()) ? 0 : 1;
        }
        pthread_cleanup_pop(1); // Includes ios_system pthread_exit error paths.
    }
    return NULL;
}
int MNCInvoke(NSArray<NSString *> *arguments, FILE *input, FILE *log) {
    if (!cc1Entry || !linkEntry || arguments.count < 3) return 127;
    MNCCall call = {.argc = (int)arguments.count, .compile = [arguments[0] isEqual:@"clang"], .input = input, .log = log, .status = -999};
    call.argv = calloc(arguments.count + 1, sizeof(char *)); if (!call.argv) return 71;
    for (NSUInteger i = 0; i < arguments.count; ++i) {
        call.argv[i] = strdup(arguments[i].UTF8String);
        if (!call.argv[i]) { for (NSUInteger j = 0; j < i; ++j) free(call.argv[j]); free(call.argv); return 71; }
    }
    pthread_attr_t attributes; int status = pthread_attr_init(&attributes);
    if (!status) {
        status = pthread_attr_setstacksize(&attributes, 16 * 1024 * 1024);
        pthread_t worker;
        if (!status) status = pthread_create(&worker, &attributes, MNCWorker, &call);
        pthread_attr_destroy(&attributes);
        if (!status) { int joined = pthread_join(worker, NULL); status = joined ? joined : call.status; }
    }
    for (NSUInteger i = 0; i < arguments.count; ++i) free(call.argv[i]); free(call.argv); return status;
}
