// SPDX-License-Identifier: GPL-3.0-or-later
// Optional, in-process Perl/Logos integration for NativeCompiler.
// The bundled Perl framework and source resources are pinned in
// Vendor/NativeCompiler/dependencies.lock.json and Logos/resource-manifest.json.
#import "MNCLogosPreprocessor.h"
#import <TargetConditionals.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <limits.h>
#import <pthread.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

#ifndef MINIS_NATIVE_LOGOS_ENABLED
#define MINIS_NATIVE_LOGOS_ENABLED 0
#endif

NSString *const MNCLogosErrorDomain = @"MinisNativeCompiler.Logos";
typedef int (*MNCPerlMain)(int, char **);
#if MINIS_NATIVE_LOGOS_ENABLED && !TARGET_OS_SIMULATOR && defined(__arm64__)
static pthread_mutex_t MNCPerlMutex = PTHREAD_MUTEX_INITIALIZER;
static void *MNCPerlHandle;
static MNCPerlMain MNCPerlEntry;
#endif

static NSError *MNCLogosError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:MNCLogosErrorDomain code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"Logos preprocessing failed"}];
}
static BOOL MNCLogosFail(NSError **error, NSInteger code, NSString *message) {
    if (error) *error = MNCLogosError(code, message);
    return NO;
}
#if MINIS_NATIVE_LOGOS_ENABLED && !TARGET_OS_SIMULATOR && defined(__arm64__)
static BOOL MNCLogosRelative(NSString *path) {
    if (![path isKindOfClass:NSString.class] || !path.length || path.length > 512 || path.isAbsolutePath ||
        [path containsString:@"\\"] || [path rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) return NO;
    for (NSString *part in [path componentsSeparatedByString:@"/"])
        if (!part.length || [part isEqual:@"."] || [part isEqual:@".."] ) return NO;
    return YES;
}
static BOOL MNCPathInside(NSString *path, NSString *root) {
    return [path isEqualToString:root] || [path hasPrefix:[root stringByAppendingString:@"/"]];
}
#endif
static NSString *MNCLogosResourceRoot(void) {
    return [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"NativeCompiler"];
}
static NSString *MNCPerlFrameworkBinary(void) {
    return [[NSBundle.mainBundle.privateFrameworksPath stringByAppendingPathComponent:@"perl.framework"]
            stringByAppendingPathComponent:@"perl"];
}
#if MINIS_NATIVE_LOGOS_ENABLED && !TARGET_OS_SIMULATOR && defined(__arm64__)
static BOOL MNCLoadPerl(NSError **error) {
#if MINIS_NATIVE_LOGOS_ENABLED && !TARGET_OS_SIMULATOR && defined(__arm64__)
    if (MNCPerlEntry) return YES;
    NSString *path = MNCPerlFrameworkBinary();
    MNCPerlHandle = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    if (!MNCPerlHandle) {
        const char *why = dlerror();
        return MNCLogosFail(error, 30, [NSString stringWithFormat:@"Cannot load bundled Perl framework: %@", why ? @(why) : path]);
    }
    dlerror();
    // The pinned iOS Perl 5.34 framework exports its command-line main as
    // `_main` at the Mach-O level; Darwin dlsym lookup uses the C name "main".
    MNCPerlEntry = (MNCPerlMain)dlsym(MNCPerlHandle, "main");
    const char *why = dlerror();
    if (why || !MNCPerlEntry) return MNCLogosFail(error, 31, [NSString stringWithFormat:@"Pinned Perl framework lacks exported main: %@", why ? @(why) : @"symbol missing"]);
    return YES;
#else
    return MNCLogosFail(error, 32, @"Embedded Logos preprocessing is disabled or unsupported on this platform (requires opt-in arm64 iOS device build)");
#endif
}
#endif

NSDictionary<NSString *, id> *MNCLogosPreflight(void) {
    NSMutableArray<NSString *> *missing = [NSMutableArray array];
#if !MINIS_NATIVE_LOGOS_ENABLED
    [missing addObject:@"Optional Logos integration is disabled (MINIS_NATIVE_LOGOS_ENABLED=0)"];
#endif
#if TARGET_OS_SIMULATOR || !defined(__arm64__)
    [missing addObject:@"Perl/Logos requires an arm64 iOS device; Simulator and other architectures are unsupported"];
#endif
    NSString *root = MNCLogosResourceRoot();
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *required = @[
        @"Logos/logos/bin/logos.pl",
        @"Logos/logos/bin/lib/Logos/Generator.pm",
        @"Perl/strict.pm",
        @"Perl/warnings.pm"
    ];
    for (NSString *relative in required) {
        BOOL directory = NO;
        NSString *path = [root stringByAppendingPathComponent:relative];
        if (![fm fileExistsAtPath:path isDirectory:&directory] || directory)
            [missing addObject:[NSString stringWithFormat:@"NativeCompiler/%@", relative]];
    }
    BOOL isDirectory = NO;
    NSString *perl = MNCPerlFrameworkBinary();
    if (![fm fileExistsAtPath:perl isDirectory:&isDirectory] || isDirectory)
        [missing addObject:@"Frameworks/perl.framework/perl (pinned Perl 5.34.0 iOS arm64 framework)"];
#if MINIS_NATIVE_LOGOS_ENABLED && !TARGET_OS_SIMULATOR && defined(__arm64__)
    if (![missing count]) {
        NSError *loadError = nil;
        pthread_mutex_lock(&MNCPerlMutex);
        BOOL loaded = MNCLoadPerl(&loadError);
        pthread_mutex_unlock(&MNCPerlMutex);
        if (!loaded) [missing addObject:loadError.localizedDescription ?: @"Cannot resolve Perl main entry"];
    }
#endif
    return @{@"available": @(!missing.count), @"missing": missing,
             @"runtime": @"Perl 5.34.0 (Dylix pinned iOS arm64 framework)",
             @"logos": @"Theos Logos (Dylix revision 38b95e3)",
             @"sourceDirectory": [root stringByAppendingPathComponent:@"Logos/logos"],
             @"perlLibraryDirectory": [root stringByAppendingPathComponent:@"Perl"],
             @"execution": @"in-process Perl main; serialized; no shell"};
}

NSString *MNCLogosPreprocessSource(NSString *stagedProjectRoot,
                                   NSString *sourceRelativePath,
                                   NSString *buildDirectory,
                                   NSUInteger sourceIndex,
                                   NSString *generator,
                                   FILE *log,
                                   NSError **error) {
#if !MINIS_NATIVE_LOGOS_ENABLED || TARGET_OS_SIMULATOR || !defined(__arm64__)
    (void)stagedProjectRoot; (void)sourceRelativePath; (void)buildDirectory;
    (void)sourceIndex; (void)generator; (void)log;
    MNCLogosFail(error, 32, @"Embedded Logos preprocessing is disabled or unsupported on this platform");
    return nil;
#else
    if (NSThread.isMainThread) {
        MNCLogosFail(error, 10, @"Logos preprocessing must run off the main thread");
        return nil;
    }
    if (!MNCLogosRelative(sourceRelativePath) || sourceIndex >= 512) {
        MNCLogosFail(error, 11, @"Invalid staged source path or source index");
        return nil;
    }
    NSString *extension = sourceRelativePath.pathExtension.lowercaseString;
    if (![extension isEqual:@"x"] && ![extension isEqual:@"xm"]) {
        MNCLogosFail(error, 12, @"Only .x and .xm inputs are handled by the Logos preprocessor");
        return nil;
    }
    if (generator && ![@[@"internal", @"MobileSubstrate", @"libhooker"] containsObject:generator]) {
        MNCLogosFail(error, 13, @"Unsupported Logos generator (internal, MobileSubstrate, libhooker)");
        return nil;
    }
    char rootReal[PATH_MAX], buildReal[PATH_MAX], sourceReal[PATH_MAX];
    struct stat rootInfo, buildInfo, sourceInfo;
    if (lstat(stagedProjectRoot.fileSystemRepresentation, &rootInfo) || !S_ISDIR(rootInfo.st_mode) || S_ISLNK(rootInfo.st_mode) ||
        !realpath(stagedProjectRoot.fileSystemRepresentation, rootReal)) {
        MNCLogosFail(error, 14, @"Staged project directory is missing or unsafe");
        return nil;
    }
    if (lstat(buildDirectory.fileSystemRepresentation, &buildInfo) || !S_ISDIR(buildInfo.st_mode) || S_ISLNK(buildInfo.st_mode) ||
        !realpath(buildDirectory.fileSystemRepresentation, buildReal)) {
        MNCLogosFail(error, 15, @"Build directory is missing or unsafe");
        return nil;
    }
    NSString *joined = [[NSString stringWithUTF8String:rootReal] stringByAppendingPathComponent:sourceRelativePath];
    if (lstat(joined.fileSystemRepresentation, &sourceInfo) || !S_ISREG(sourceInfo.st_mode) || S_ISLNK(sourceInfo.st_mode) || sourceInfo.st_nlink != 1 ||
        !realpath(joined.fileSystemRepresentation, sourceReal) || !MNCPathInside(@(sourceReal), @(rootReal))) {
        MNCLogosFail(error, 16, @"Logos source must be a regular, unlinked file inside the staged project");
        return nil;
    }
    NSString *outExtension = [extension isEqual:@"x"] ? @"m" : @"mm";
    NSString *output = [[NSString stringWithUTF8String:buildReal]
                        stringByAppendingPathComponent:[NSString stringWithFormat:@"logos-%03lu.%@", (unsigned long)sourceIndex, outExtension]];
    int outputFD = open(output.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (outputFD < 0) {
        MNCLogosFail(error, 17, [NSString stringWithFormat:@"Cannot create unique Logos output: %s", strerror(errno)]);
        return nil;
    }

    NSString *root = MNCLogosResourceRoot();
    NSString *script = [root stringByAppendingPathComponent:@"Logos/logos/bin/logos.pl"];
    NSString *perlLib = [root stringByAppendingPathComponent:@"Perl"];
    NSString *source = @(sourceReal);
    NSMutableArray<NSString *> *arguments = [NSMutableArray arrayWithObjects:@"perl", script, nil];
    if (generator) [arguments addObjectsFromArray:@[@"-c", [@"generator=" stringByAppendingString:generator]]];
    [arguments addObject:source];

    BOOL ok = YES;
    int result = 127;
    int savedOut = -1, savedErr = -1;
    char *oldPerlLib = NULL;
    const char *oldValue = getenv("PERL5LIB");
    if (oldValue) oldPerlLib = strdup(oldValue);
    if (oldValue && !oldPerlLib) {
        close(outputFD); unlink(output.fileSystemRepresentation);
        MNCLogosFail(error, 19, @"Out of memory saving PERL5LIB");
        return nil;
    }
    pthread_mutex_lock(&MNCPerlMutex);
    @try {
        NSError *loadError = nil;
        if (!MNCLoadPerl(&loadError)) {
            if (error) *error = loadError;
            ok = NO;
        } else if (!setenv("PERL5LIB", perlLib.fileSystemRepresentation, 1)) {
            fflush(NULL);
            fflush(log ?: stderr);
            savedOut = dup(STDOUT_FILENO);
            savedErr = dup(STDERR_FILENO);
            if (savedOut < 0 || savedErr < 0 || dup2(outputFD, STDOUT_FILENO) < 0 ||
                dup2(fileno(log ?: stderr), STDERR_FILENO) < 0) {
                MNCLogosFail(error, 18, [NSString stringWithFormat:@"Cannot redirect Perl streams: %s", strerror(errno)]);
                ok = NO;
            } else {
                NSUInteger count = arguments.count;
                char **argv = calloc(count + 1, sizeof(char *));
                if (!argv) {
                    MNCLogosFail(error, 19, @"Out of memory preparing Perl argv");
                    ok = NO;
                } else {
                    for (NSUInteger i = 0; i < count; ++i) {
                        argv[i] = strdup(arguments[i].UTF8String);
                        if (!argv[i]) { ok = NO; break; }
                    }
                    if (ok) result = MNCPerlEntry((int)count, argv);
                    else MNCLogosFail(error, 19, @"Out of memory copying Perl argv");
                    for (NSUInteger i = 0; i < count; ++i) free(argv[i]);
                    free(argv);
                }
            }
        } else {
            MNCLogosFail(error, 20, [NSString stringWithFormat:@"Cannot set PERL5LIB: %s", strerror(errno)]);
            ok = NO;
        }
    } @finally {
        fflush(NULL);
        if (savedOut >= 0) { dup2(savedOut, STDOUT_FILENO); close(savedOut); }
        if (savedErr >= 0) { dup2(savedErr, STDERR_FILENO); close(savedErr); }
        clearerr(stdout); clearerr(stderr);
        if (oldPerlLib) { setenv("PERL5LIB", oldPerlLib, 1); free(oldPerlLib); }
        else unsetenv("PERL5LIB");
        pthread_mutex_unlock(&MNCPerlMutex);
    }
    if (close(outputFD) && ok) {
        MNCLogosFail(error, 21, @"Cannot close Logos output file");
        ok = NO;
    }
    struct stat outputInfo;
    if (ok && (result != 0 || lstat(output.fileSystemRepresentation, &outputInfo) ||
               !S_ISREG(outputInfo.st_mode) || outputInfo.st_size <= 0 || chmod(output.fileSystemRepresentation, 0444))) {
        MNCLogosFail(error, result ? result : 22, [NSString stringWithFormat:@"Logos failed (exit=%d) or produced invalid output", result]);
        ok = NO;
    }
    if (!ok) { unlink(output.fileSystemRepresentation); return nil; }
    return output;
#endif
}
