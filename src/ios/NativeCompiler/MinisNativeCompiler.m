// SPDX-License-Identifier: GPL-3.0-or-later
// Local Foundation port of Dylix CompilerController's per-source cc1 -> Mach-O
// LLD pipeline at 38b95e3. New staging/validation/reporting; see NOTICE.md.
#import "MinisNativeCompiler.h"
#import "Package/MNCDebPackage.h"
#import <CommonCrypto/CommonDigest.h>
#import <mach-o/loader.h>
#import <mach/machine.h>
#import <sys/stat.h>
#import <dirent.h>
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>
#import <stdio.h>
#import <string.h>

NSString *const MinisNativeCompilerErrorDomain = @"MinisNativeCompiler";
extern NSDictionary *MNCPreflight(void);
extern int MNCInvoke(NSArray<NSString *> *, FILE *, FILE *);
// The Logos resource source is optional in app builds. Weak imports keep the
// compiler usable when the opt-in resource graph is not linked; projects using
// .x/.xm then fail closed with an explicit preflight error.
extern NSDictionary<NSString *, id> *MNCLogosPreflight(void) __attribute__((weak_import));
extern NSString * _Nullable MNCLogosPreprocessSource(NSString *, NSString *, NSString *, NSUInteger,
                                                       NSString * _Nullable, FILE *, NSError * _Nullable * _Nullable)
    __attribute__((weak_import));
static NSDictionary *MNCLogosState(void) {
    if (!MNCLogosPreflight || !MNCLogosPreprocessSource)
        return @{ @"available": @NO, @"missing": @[@"Optional Logos preprocessor is not linked into this app build"] };
    return MNCLogosPreflight();
}
static const uint64_t MNCMaxFile = 64 * 1024 * 1024, MNCMaxTotal = 128 * 1024 * 1024;
static NSError *MNCError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:MinisNativeCompilerErrorDomain code:code
                          userInfo:@{NSLocalizedDescriptionKey: message ?: @"Native compiler failed"}];
}
static BOOL MNCFail(NSError **error, NSInteger code, NSString *message) {
    if (error) *error = MNCError(code, message); return NO;
}
static NSString *MNCHex(const unsigned char *bytes, NSUInteger count) {
    NSMutableString *hex = [NSMutableString stringWithCapacity:count * 2];
    for (NSUInteger i = 0; i < count; ++i) [hex appendFormat:@"%02x", bytes[i]];
    return hex;
}
static NSString *MNCHash(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    return MNCHex(digest, sizeof(digest));
}
static BOOL MNCJSON(id value, NSString *path, NSError **error) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:error];
    return data && [data writeToFile:path options:NSDataWritingAtomic error:error];
}
static BOOL MNCMatch(id value, NSString *pattern, NSUInteger limit) {
    if (![value isKindOfClass:NSString.class] || ![value length] || [value length] > limit) return NO;
    NSRange match = [value rangeOfString:pattern options:NSRegularExpressionSearch];
    return match.location == 0 && match.length == [value length];
}
static BOOL MNCRelative(id value, BOOL dot) {
    if (dot && [value isEqual:@"."]) return YES;
    if (![value isKindOfClass:NSString.class] || ![value length] || [value length] > 512 || [value isAbsolutePath]) return NO;
    if ([value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound || [value containsString:@"\\"]) return NO;
    for (NSString *part in [value componentsSeparatedByString:@"/"])
        if (!part.length || [part isEqual:@"."] || [part isEqual:@".."]) return NO;
    return YES;
}
static BOOL MNCInside(NSString *path, NSString *root) {
    return [path isEqual:root] || [path hasPrefix:[root stringByAppendingString:@"/"]];
}

// Descriptor-relative traversal rejects symlinks, hard links and nonregular
// inputs. It never opens a descendant through a mutable project pathname.
// Read-only staging is private to one build; the original project is not edited.
static BOOL MNCCopyTree(int source, NSString *destination, NSString *relative,
                       NSMutableArray *manifest, uint64_t *total, NSUInteger *items,
                       NSUInteger depth, NSError **error) {
    if (depth > 12) return MNCFail(error, 10, @"Project exceeds 12 directory levels");
    DIR *directory = fdopendir(dup(source));
    if (!directory) return MNCFail(error, 10, @"Cannot enumerate project directory");
    BOOL ok = YES;
    while (ok) {
        errno = 0; struct dirent *entry = readdir(directory);
        if (!entry) { if (errno) ok = MNCFail(error, 10, @"Project enumeration failed"); break; }
        NSString *name = [[NSString alloc] initWithUTF8String:entry->d_name];
        if (!name) { ok = MNCFail(error, 10, @"Project filenames must be UTF-8"); break; }
        if ([name isEqual:@"."] || [name isEqual:@".."]) continue;
        if ([name isEqual:@".git"] || [name isEqual:@".hg"] || [name isEqual:@".svn"] || [name isEqual:@".DS_Store"]) continue;
        if (++*items > 1024) { ok = MNCFail(error, 10, @"Project exceeds 1024 entries"); break; }
        NSString *path = relative.length ? [relative stringByAppendingPathComponent:name] : name;
        if (!MNCRelative(path, NO)) { ok = MNCFail(error, 10, @"Invalid project filename"); break; }
        struct stat before;
        if (fstatat(source, entry->d_name, &before, AT_SYMLINK_NOFOLLOW)) { ok = MNCFail(error, 10, @"Cannot stat project input"); break; }
        NSString *target = [destination stringByAppendingPathComponent:name];
        if (S_ISDIR(before.st_mode)) {
            int child = openat(source, entry->d_name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            if (child < 0 || mkdir(target.fileSystemRepresentation, 0700)) {
                if (child >= 0) close(child); ok = MNCFail(error, 10, @"Cannot stage project directory"); break;
            }
            ok = MNCCopyTree(child, target, path, manifest, total, items, depth + 1, error);
            close(child);
            if (ok && chmod(target.fileSystemRepresentation, 0555)) ok = MNCFail(error, 10, @"Cannot freeze staged directory");
            continue;
        }
        if (!S_ISREG(before.st_mode) || before.st_nlink != 1 || before.st_size < 0 || (uint64_t)before.st_size > MNCMaxFile) {
            ok = MNCFail(error, 10, @"Only regular, unlinked files up to 64 MiB are accepted (no symlinks)"); break;
        }
        int input = openat(source, entry->d_name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
        struct stat opened;
        if (input < 0 || fstat(input, &opened) || !S_ISREG(opened.st_mode) || opened.st_nlink != 1 ||
            opened.st_dev != before.st_dev || opened.st_ino != before.st_ino) {
            if (input >= 0) close(input); ok = MNCFail(error, 10, @"Project changed during snapshot"); break;
        }
        int output = open(target.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (output < 0) { close(input); ok = MNCFail(error, 10, @"Cannot create staged file"); break; }
        CC_SHA256_CTX hash; CC_SHA256_Init(&hash);
        uint8_t bytes[32768]; uint64_t length = 0;
        while (ok) {
            ssize_t count = read(input, bytes, sizeof(bytes));
            if (count < 0 && errno == EINTR) continue;
            if (count < 0) { ok = MNCFail(error, 10, @"Cannot read project input"); break; }
            if (!count) break;
            length += (uint64_t)count; *total += (uint64_t)count;
            if (length > MNCMaxFile || *total > MNCMaxTotal) { ok = MNCFail(error, 10, @"Project exceeds 8 MiB/file or 64 MiB total"); break; }
            CC_SHA256_Update(&hash, bytes, (CC_LONG)count);
            ssize_t offset = 0;
            while (offset < count) {
                ssize_t written = write(output, bytes + offset, (size_t)(count - offset));
                if (written < 0 && errno == EINTR) continue;
                if (written <= 0) { ok = MNCFail(error, 10, @"Cannot write staged input"); break; }
                offset += written;
            }
        }
        struct stat after;
        if (ok && (fstat(input, &after) || (uint64_t)before.st_size != length || after.st_size != before.st_size ||
                   after.st_mtimespec.tv_sec != before.st_mtimespec.tv_sec || after.st_mtimespec.tv_nsec != before.st_mtimespec.tv_nsec ||
                   after.st_ctimespec.tv_sec != before.st_ctimespec.tv_sec || after.st_ctimespec.tv_nsec != before.st_ctimespec.tv_nsec))
            ok = MNCFail(error, 10, @"Project input changed while being copied");
        if (ok && fchmod(output, 0444)) ok = MNCFail(error, 10, @"Cannot freeze staged input");
        close(input); if (close(output) && ok) ok = MNCFail(error, 10, @"Cannot close staged input");
        if (ok) {
            unsigned char digest[CC_SHA256_DIGEST_LENGTH]; CC_SHA256_Final(digest, &hash);
            [manifest addObject:@{@"path": path, @"bytes": @(length), @"mode": @(before.st_mode & 0777), @"sha256": MNCHex(digest, sizeof(digest))}];
        }
    }
    closedir(directory); return ok;
}

static NSData *MNCReadStagedFile(NSString *stage, NSString *relative, NSUInteger maximum, NSError **error) {
    if (!MNCRelative(relative, NO)) { MNCFail(error, 21, @"Package metadata path is not project-relative"); return nil; }
    NSString *path = [stage stringByAppendingPathComponent:relative]; struct stat info;
    if (lstat(path.fileSystemRepresentation, &info) || !S_ISREG(info.st_mode) || info.st_nlink != 1 || info.st_size < 0 || (uint64_t)info.st_size > maximum) {
        MNCFail(error, 21, [NSString stringWithFormat:@"Package metadata file is missing, nonregular, or exceeds %lu bytes", (unsigned long)maximum]); return nil;
    }
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:error];
    if (!data || data.length > maximum) { MNCFail(error, 21, @"Package metadata could not be read within its size limit"); return nil; }
    return data;
}

static NSString *MNCPackageRPath(NSString *scheme) {
    if ([scheme isEqual:@"rootful"]) return @"/Library/Frameworks";
    if ([scheme isEqual:@"roothide"]) return @"@loader_path/.jbroot/Library/Frameworks";
    return @"/var/jb/Library/Frameworks";
}
static NSString *MNCPackageInstallName(NSString *scheme, NSString *product) {
    if ([scheme isEqual:@"roothide"])
        return [NSString stringWithFormat:@"@loader_path/.jbroot/Library/MobileSubstrate/DynamicLibraries/%@.dylib", product];
    return [NSString stringWithFormat:@"@rpath/%@.dylib", product];
}
static MNCDebPackageScheme MNCDebScheme(NSString *scheme) {
    if ([scheme isEqual:@"rootful"]) return MNCDebPackageSchemeRootful;
    if ([scheme isEqual:@"roothide"]) return MNCDebPackageSchemeRoothide;
    return MNCDebPackageSchemeRootless;
}

static NSDictionary *MNCReadControl(NSString *stage, NSError **error) {
    NSData *data = MNCReadStagedFile(stage, @"control", 64 * 1024, error);
    if (!data) return nil;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text || [text containsString:@"\r"] || [text containsString:@"\0"]) {
        MNCFail(error, 21, @"control must be UTF-8 without CR/NUL or folded fields"); return nil;
    }
    NSSet *allowed = [NSSet setWithArray:@[@"Package", @"Name", @"Version", @"Maintainer", @"Author", @"Description", @"Depends", @"Section", @"Priority", @"Architecture"]];
    NSMutableDictionary *fields = [NSMutableDictionary dictionary]; NSArray *lines = [text componentsSeparatedByString:@"\n"];
    if ([lines.lastObject length] == 0) lines = [lines subarrayWithRange:NSMakeRange(0, lines.count - 1)];
    if (!lines.count || lines.count > 64) { MNCFail(error, 21, @"control must contain 1-64 bounded fields"); return nil; }
    for (NSString *line in lines) {
        if (!line.length || line.length > 4096 || [line hasPrefix:@" "] || [line hasPrefix:@"\t"]) {
            MNCFail(error, 21, @"control contains an empty, oversized, or folded field"); return nil;
        }
        NSRange colon = [line rangeOfString:@":"]; if (colon.location == NSNotFound || !colon.location) {
            MNCFail(error, 21, @"control fields must use Key: value syntax"); return nil;
        }
        NSString *key = [line substringToIndex:colon.location], *value = [[line substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (![allowed containsObject:key] || fields[key] || !value.length || [value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) {
            MNCFail(error, 21, @"control has an unknown, duplicate, empty, or unsafe field"); return nil;
        }
        fields[key] = value;
    }
    for (NSString *key in @[@"Package", @"Name", @"Version", @"Maintainer", @"Description"])
        if (![fields[key] isKindOfClass:NSString.class] || ![(NSString *)fields[key] length]) { MNCFail(error, 21, [NSString stringWithFormat:@"control is missing %@", key]); return nil; }
    NSString *architecture = fields[@"Architecture"];
    if (architecture && ![@[@"iphoneos-arm64", @"iphoneos-arm", @"iphoneos-arm64e"] containsObject:architecture]) {
        MNCFail(error, 21, @"control Architecture is not a supported iOS package architecture"); return nil;
    }
    [fields removeObjectForKey:@"Architecture"]; // MNCDebPackage selects it from the requested scheme.
    [fields removeObjectForKey:@"Author"]; // Known Dylix control metadata; MNCDebPackage intentionally does not emit it.
    return [fields copy];
}

static NSString *MNCReadFilterBundleID(NSString *stage, NSData **filterData, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager; NSArray *entries = [fm contentsOfDirectoryAtPath:stage error:error];
    NSMutableArray *plists = [NSMutableArray array];
    for (NSString *entry in entries) if ([entry.pathExtension.lowercaseString isEqual:@"plist"] && MNCRelative(entry, NO)) [plists addObject:entry];
    if (plists.count != 1) { MNCFail(error, 21, @"Package requests require exactly one root-level filter .plist"); return nil; }
    NSString *name = plists.firstObject; NSData *data = MNCReadStagedFile(stage, name, 1024 * 1024, error); if (!data) return nil;
    NSError *plistError = nil; id parsed = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:nil error:&plistError];
    NSDictionary *filter = [parsed isKindOfClass:NSDictionary.class] ? parsed[@"Filter"] : nil;
    NSArray *bundles = [filter isKindOfClass:NSDictionary.class] ? filter[@"Bundles"] : nil;
    if (![filter isKindOfClass:NSDictionary.class] || !filter.count || ![bundles isKindOfClass:NSArray.class] || !bundles.count || bundles.count > 64) {
        MNCFail(error, 21, plistError.localizedDescription ?: @"filter plist must contain a nonempty Filter.Bundles array"); return nil;
    }
    NSMutableArray *validBundles = [NSMutableArray array];
    for (id bundle in bundles) if (MNCMatch(bundle, @"^[A-Za-z0-9_-]+(\\.[A-Za-z0-9_-]+)+$", 255)) [validBundles addObject:bundle];
    if (!validBundles.count) {
        MNCFail(error, 21, @"filter plist must contain at least one valid bundle identifier"); return nil;
    }
    if (filterData) *filterData = data;
    return validBundles.firstObject;
}

static BOOL MNCAppendPackageResource(NSString *stage, NSString *source, NSString *destination,
                                     NSDictionary<NSString *, NSNumber *> *modes, NSMutableArray *resources,
                                     NSError **error) {
    if ([destination isEqual:@"DEBIAN/control"])
        return MNCFail(error, 21, @"DEBIAN/control is generated from the validated root control file and cannot be overridden");
    if (!MNCRelative(source, NO) || !MNCRelative(destination, NO))
        return MNCFail(error, 21, @"Package resource source/destination escaped the project or package root");
    if ([destination hasPrefix:@"DEBIAN/"]) {
        NSString *leaf = [destination substringFromIndex:7];
        if ([leaf containsString:@"/"] || ![@[@"preinst", @"postinst", @"prerm", @"postrm", @"extrainst_", @"config", @"triggers", @"conffiles"] containsObject:leaf])
            return MNCFail(error, 21, @"Unsupported DEBIAN maintenance resource");
    }
    NSData *data = MNCReadStagedFile(stage, source, MNCMaxFile, error);
    NSNumber *mode = modes[source];
    if (!data || !mode) return MNCFail(error, 21, @"Package resource is missing from the validated project snapshot");
    NSString *leaf = [destination hasPrefix:@"DEBIAN/"] ? [destination substringFromIndex:7] : @"";
    BOOL executable = [@[@"preinst", @"postinst", @"prerm", @"postrm", @"extrainst_", @"config"] containsObject:leaf]
        || (![destination hasPrefix:@"DEBIAN/"] && (mode.unsignedIntegerValue & 0111) != 0);
    [resources addObject:@{@"path": destination, @"data": data, @"executable": @(executable)}];
    return resources.count <= 510 ? YES : MNCFail(error, 21, @"Project package resources exceed the bounded archive entry limit");
}

static BOOL MNCAppendPackageResourceTree(NSString *stage, NSString *sourceRoot, NSString *destinationRoot,
                                         NSDictionary<NSString *, NSNumber *> *modes, NSMutableArray *resources,
                                         NSError **error) {
    if (!MNCRelative(sourceRoot, NO) || (destinationRoot.length && !MNCRelative(destinationRoot, NO)))
        return MNCFail(error, 21, @"Package resource root is not a safe relative path");
    NSString *root = [stage stringByAppendingPathComponent:sourceRoot]; struct stat info;
    if (lstat(root.fileSystemRepresentation, &info)) return MNCFail(error, 21, @"Declared package resource does not exist in the snapshot");
    if (S_ISREG(info.st_mode)) return MNCAppendPackageResource(stage, sourceRoot, destinationRoot, modes, resources, error);
    if (!S_ISDIR(info.st_mode)) return MNCFail(error, 21, @"Package resource is not a regular file or directory");
    NSDirectoryEnumerator *enumerator = [NSFileManager.defaultManager enumeratorAtPath:root];
    if (!enumerator) return MNCFail(error, 21, @"Cannot enumerate package resource directory");
    for (NSString *relative in enumerator) {
        NSString *full = [root stringByAppendingPathComponent:relative]; struct stat child;
        if (lstat(full.fileSystemRepresentation, &child)) return MNCFail(error, 21, @"Package resource changed during archive preparation");
        if (S_ISDIR(child.st_mode)) continue;
        if (!S_ISREG(child.st_mode) || child.st_nlink != 1) return MNCFail(error, 21, @"Package resources cannot contain links or special files");
        NSString *source = [sourceRoot stringByAppendingPathComponent:relative];
        NSString *destination = destinationRoot.length ? [destinationRoot stringByAppendingPathComponent:relative] : relative;
        if (!MNCAppendPackageResource(stage, source, destination, modes, resources, error)) return NO;
    }
    return YES;
}

static NSDictionary *MNCReadPackageInputs(NSString *stage, NSArray<NSDictionary *> *snapshot, NSDictionary *config, NSError **error) {
    NSDictionary *control = MNCReadControl(stage, error); if (!control) return nil;
    NSData *filter = nil; NSString *bundleID = MNCReadFilterBundleID(stage, &filter, error); if (!bundleID) return nil;
    NSMutableDictionary<NSString *, NSNumber *> *modes = [NSMutableDictionary dictionary];
    for (NSDictionary *entry in snapshot) if ([entry[@"path"] isKindOfClass:NSString.class] && [entry[@"mode"] isKindOfClass:NSNumber.class]) modes[entry[@"path"]] = entry[@"mode"];
    NSMutableArray *resources = [NSMutableArray array];
    NSString *layout = [stage stringByAppendingPathComponent:@"layout"];
    struct stat layoutInfo;
    if (!lstat(layout.fileSystemRepresentation, &layoutInfo)) {
        if (!S_ISDIR(layoutInfo.st_mode) || !MNCAppendPackageResourceTree(stage, @"layout", @"", modes, resources, error)) return nil;
    }
    for (NSDictionary *entry in config[@"resources"] ?: @[]) {
        if (!MNCAppendPackageResourceTree(stage, entry[@"source"], entry[@"destination"], modes, resources, error)) return nil;
    }
    return @{ @"control": control, @"filter": filter, @"bundleID": bundleID, @"resources": resources };
}

static NSDictionary *MNCConfig(NSString *stage, NSError **error) {
    NSData *data = [NSData dataWithContentsOfFile:[stage stringByAppendingPathComponent:@"MobileCompiler.json"] options:0 error:error];
    if (!data || data.length > 65536) { MNCFail(error, 20, @"MobileCompiler.json is required and must be <=64 KiB"); return nil; }
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:error];
    if (![parsed isKindOfClass:NSDictionary.class]) { MNCFail(error, 20, @"Configuration must be a JSON object"); return nil; }
    NSMutableDictionary *config = [parsed mutableCopy];
    NSSet *keys = [NSSet setWithArray:@[@"name", @"productName", @"sources", @"sdkVersion", @"deploymentTarget", @"cpuArchitecture", @"objcArc", @"cStandard", @"cxxStandard", @"optimization", @"includeDirectories", @"defines", @"warningFlags", @"prefixHeader", @"forcedIncludes", @"frameworks", @"weakFrameworks", @"libraries", @"package", @"packageSchemes", @"resources", @"exportDylib", @"collectErrors", @"logosGenerator"]];
    for (NSString *key in config) if (![keys containsObject:key]) {
        MNCFail(error, 20, [@"Unsupported configuration key: " stringByAppendingString:key]); return nil;
    }
    NSDictionary *defaults = @{@"productName": config[@"name"] ?: @"MinisLibrary", @"sdkVersion": @"16.4",
        @"deploymentTarget": @"15.0", @"cpuArchitecture": @"arm64", @"objcArc": @YES, @"package": @NO, @"packageSchemes": @[],
        @"exportDylib": @YES, @"collectErrors": @NO, @"cStandard": @"gnu11", @"cxxStandard": @"gnu++17", @"optimization": @"-O0"};
    for (NSString *key in defaults) if (!config[key]) config[key] = defaults[key];
    if ([config[@"optimization"] isEqual:@"debug"]) config[@"optimization"] = @"-O0"; // Dylix debug alias.
    if (!MNCMatch(config[@"productName"], @"^[A-Za-z_][A-Za-z0-9_-]*$", 80) ||
        (config[@"name"] && !MNCMatch(config[@"name"], @"^[A-Za-z_][A-Za-z0-9_-]*$", 80))) {
        MNCFail(error, 20, @"Invalid productName/name (use a simple identifier)"); return nil;
    }
    for (NSString *key in @[@"objcArc", @"package", @"exportDylib", @"collectErrors"]) {
        id value = config[key];
        if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID()) {
            MNCFail(error, 20, [key stringByAppendingString:@" must be a JSON boolean"]); return nil;
        }
    }
    NSArray *packageSchemes = config[@"packageSchemes"];
    if (![packageSchemes isKindOfClass:NSArray.class] || packageSchemes.count > 3) {
        MNCFail(error, 20, @"packageSchemes must be an array of at most three schemes"); return nil;
    }
    NSMutableSet *seenSchemes = [NSMutableSet set];
    for (id scheme in packageSchemes) {
        if (![scheme isKindOfClass:NSString.class] || ![@[@"rootless", @"rootful", @"roothide"] containsObject:scheme] || [seenSchemes containsObject:scheme]) {
            MNCFail(error, 20, @"packageSchemes must contain unique rootless, rootful, or roothide values"); return nil;
        }
        [seenSchemes addObject:scheme];
    }
    if ([config[@"package"] boolValue] && !packageSchemes.count) {
        MNCFail(error, 20, @"packageSchemes is required and nonempty when package is true"); return nil;
    }
    NSArray *packageResources = config[@"resources"] ?: @[];
    if (![packageResources isKindOfClass:NSArray.class] || packageResources.count > 256 || (packageResources.count && ![config[@"package"] boolValue])) {
        MNCFail(error, 20, @"resources must be an array of at most 256 entries and requires package: true"); return nil;
    }
    for (id item in packageResources) {
        if (![item isKindOfClass:NSDictionary.class] || [item count] != 2 || ![item[@"source"] isKindOfClass:NSString.class] || ![item[@"destination"] isKindOfClass:NSString.class]) {
            MNCFail(error, 20, @"Each resource must contain only project-relative source and package-relative destination strings"); return nil;
        }
        NSString *sourcePath = item[@"source"], *destination = item[@"destination"];
        BOOL directory = NO;
        struct stat inputInfo;
        NSString *full = [stage stringByAppendingPathComponent:sourcePath];
        if (!MNCRelative(sourcePath, NO) || lstat(full.fileSystemRepresentation, &inputInfo) ||
            (!S_ISREG(inputInfo.st_mode) && !S_ISDIR(inputInfo.st_mode)) || !MNCRelative(destination, NO) ||
            [destination isEqual:@"DEBIAN/control"] || [destination isEqual:@"DEBIAN"]) {
            MNCFail(error, 20, @"Resource source must be a regular project file/directory and destination a safe relative package path"); return nil;
        }
        directory = S_ISDIR(inputInfo.st_mode);
        (void)directory;
        if ([destination hasPrefix:@"DEBIAN/"]) {
            NSString *leaf = [destination substringFromIndex:7];
            if ([leaf containsString:@"/"] || ![@[@"preinst", @"postinst", @"prerm", @"postrm", @"extrainst_", @"config", @"triggers", @"conffiles"] containsObject:leaf]) {
                MNCFail(error, 20, @"Only explicitly supported DEBIAN maintenance resources are accepted"); return nil;
            }
        }
    }
    if (![config[@"exportDylib"] boolValue] || ![config[@"cpuArchitecture"] isEqual:@"arm64"] || ![@[@"16.4", @"26.0"] containsObject:config[@"sdkVersion"]]) {
        MNCFail(error, 20, @"Only an arm64 SDK 16.4 or 26.0 dylib is supported; arm64e is not supported"); return nil;
    }
    NSString *minimum = config[@"deploymentTarget"];
    NSString *sdkVersion = config[@"sdkVersion"];
    if (!MNCMatch(minimum, @"^[0-9]{1,2}\\.[0-9]{1,2}(\\.[0-9]{1,2})?$", 8) ||
        [minimum compare:@"15.0" options:NSNumericSearch] == NSOrderedAscending ||
        [minimum compare:sdkVersion options:NSNumericSearch] == NSOrderedDescending) {
        MNCFail(error, 20, [NSString stringWithFormat:@"deploymentTarget must be 15.0 through %@", sdkVersion]); return nil;
    }
    NSDictionary *choices = @{@"cStandard": @[@"c89", @"gnu89", @"c99", @"gnu99", @"c11", @"gnu11", @"c17", @"gnu17"],
        @"cxxStandard": @[@"c++98", @"gnu++98", @"c++11", @"gnu++11", @"c++14", @"gnu++14", @"c++17", @"gnu++17", @"c++20", @"gnu++20"],
        @"optimization": @[@"-O0", @"-O1", @"-O2", @"-O3", @"-Os", @"-Oz"]};
    for (NSString *key in choices) if (![choices[key] containsObject:config[key]]) {
        MNCFail(error, 20, [@"Unsupported value for " stringByAppendingString:key]); return nil;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *key in @[@"sources", @"includeDirectories", @"forcedIncludes", @"defines", @"warningFlags", @"frameworks", @"weakFrameworks", @"libraries"]) {
        id values = config[key] ?: @[];
        NSUInteger maximum = [key isEqual:@"sources"] ? 512 : 64;
        if (![values isKindOfClass:NSArray.class] || [values count] > maximum || ([key isEqual:@"sources"] && ![values count])) {
            MNCFail(error, 20, [NSString stringWithFormat:@"%@ must be an array, max %lu (sources cannot be empty)", key, (unsigned long)maximum]); return nil;
        }
        config[key] = values;
        NSMutableSet *seen = [NSMutableSet set];
        for (id value in values) {
            BOOL valid = [value isKindOfClass:NSString.class] && [value length] > 0 && [value length] <= 1024;
            if (valid && ([key isEqual:@"sources"] || [key isEqual:@"includeDirectories"] || [key isEqual:@"forcedIncludes"])) {
                valid = MNCRelative(value, [key isEqual:@"includeDirectories"]);
                BOOL directory = NO;
                valid = valid && [fm fileExistsAtPath:[stage stringByAppendingPathComponent:value] isDirectory:&directory] &&
                        (directory == [key isEqual:@"includeDirectories"]);
                if ([key isEqual:@"sources"]) {
                    valid = valid && [@[@"c", @"cc", @"cpp", @"cxx", @"m", @"mm", @"x", @"xm"] containsObject:[value pathExtension].lowercaseString] && ![seen containsObject:value];
                    [seen addObject:value];
                }
            } else if ([key isEqual:@"defines"]) valid = valid && MNCMatch(value, @"^[A-Za-z_][A-Za-z0-9_]*(=[^\\r\\n]*)?$", 1024) && [value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound;
        else if ([key isEqual:@"warningFlags"]) valid = valid && ([value isEqual:@"-w"] || MNCMatch(value, @"^-W[A-Za-z][A-Za-z0-9=-]*$", 128));
        else valid = valid && MNCMatch(value, @"^[A-Za-z_][A-Za-z0-9_+.-]*$", 80) && ![value containsString:@".."];
            if (!valid) { MNCFail(error, 20, [@"Invalid or missing entry in " stringByAppendingString:key]); return nil; }
        }
    }
    if (config[@"logosGenerator"] && ![config[@"logosGenerator"] isKindOfClass:NSString.class]) {
        MNCFail(error, 20, @"logosGenerator must be a supported string value"); return nil;
    }
    if (config[@"logosGenerator"] && ![@[@"internal", @"MobileSubstrate", @"libhooker"] containsObject:config[@"logosGenerator"]]) {
        MNCFail(error, 20, @"Unsupported logosGenerator (internal, MobileSubstrate, or libhooker)"); return nil;
    }
    if (config[@"prefixHeader"]) {
        NSString *prefix = config[@"prefixHeader"]; BOOL directory = NO;
        if (!MNCRelative(prefix, NO) || ![fm fileExistsAtPath:[stage stringByAppendingPathComponent:prefix] isDirectory:&directory] || directory) {
            MNCFail(error, 20, @"prefixHeader must be a regular project-relative file"); return nil;
        }
    }
    return config;
}

static NSDictionary *MNCArtifact(NSString *path, uint32_t type, NSError **error) {
    struct stat info;
    if (lstat(path.fileSystemRepresentation, &info) || !S_ISREG(info.st_mode) || info.st_nlink != 1 ||
        info.st_size < (off_t)sizeof(struct mach_header_64) || info.st_size > 128 * 1024 * 1024) {
        MNCFail(error, 40, @"Missing, nonregular or oversized tool output"); return nil;
    }
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:error];
    struct mach_header_64 header = {0};
    if (data.length >= sizeof(header)) [data getBytes:&header length:sizeof(header)];
    if (!data || data.length > 128 * 1024 * 1024 || header.magic != MH_MAGIC_64 || header.cputype != CPU_TYPE_ARM64 ||
        (header.cpusubtype & ~CPU_SUBTYPE_MASK) != CPU_SUBTYPE_ARM64_ALL || header.filetype != type ||
        header.ncmds > 65535 || (uint64_t)sizeof(header) + header.sizeofcmds > data.length) {
        MNCFail(error, 40, @"Tool output is missing, oversized, or not the expected arm64 Mach-O object/dylib"); return nil;
    }
    return @{@"path": path, @"bytes": @(data.length), @"sha256": MNCHash(data), @"architecture": @"arm64",
             @"filetype": type == MH_DYLIB ? @"MH_DYLIB" : @"MH_OBJECT"};
}

static NSArray<NSString *> *MNCFrameworkSearchPaths(NSString *sdk) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *relative in @[@"System/Library/Frameworks", @"System/Library/SubFrameworks",
                                  @"System/Cryptexes/OS/System/Library/Frameworks"]) {
        NSString *path = [sdk stringByAppendingPathComponent:relative]; BOOL directory = NO;
        if ([fm fileExistsAtPath:path isDirectory:&directory] && directory) [paths addObject:path];
    }
    return paths;
}

static NSArray<NSString *> *MNCLinkCommand(NSDictionary *config, NSDictionary *toolchain, NSArray<NSString *> *objects,
                                               NSString *run, NSString *scheme, NSString *outputName) {
    NSDictionary<NSString *, NSString *> *sdkRoots = toolchain[@"sdks"];
    NSString *sdk = sdkRoots[config[@"sdkVersion"]], *minimum = config[@"deploymentTarget"];
    NSMutableArray *link = [@[@"ld64.lld", @"-dylib", @"-arch", @"arm64", @"-platform_version", @"ios", minimum, config[@"sdkVersion"],
        @"-syslibroot", sdk, @"-L", [sdk stringByAppendingPathComponent:@"usr/lib"],
        @"-lSystem", @"-lobjc", @"-lc++", @"-framework", @"Foundation", @"-framework", @"UIKit",
        @"-undefined", @"dynamic_lookup"] mutableCopy];
    for (NSString *frameworkPath in MNCFrameworkSearchPaths(sdk)) [link addObjectsFromArray:@[@"-F", frameworkPath]];
    NSSet *weakFrameworks = [NSSet setWithArray:config[@"weakFrameworks"] ?: @[]];
    for (NSString *framework in config[@"frameworks"]) if (![weakFrameworks containsObject:framework]) [link addObjectsFromArray:@[@"-framework", framework]];
    for (NSString *framework in config[@"weakFrameworks"] ?: @[]) [link addObjectsFromArray:@[@"-weak_framework", framework]];
    for (NSString *library in config[@"libraries"]) [link addObject:[@"-l" stringByAppendingString:library]];
    // PackageLinking.h's contract: every export is ad-hoc signed and carries
    // scheme-specific load commands. MNCDebPackage never rewrites these.
    [link addObjectsFromArray:@[@"-rpath", MNCPackageRPath(scheme), @"-adhoc_codesign", @"-install_name", MNCPackageInstallName(scheme, config[@"productName"])] ];
    [link addObjectsFromArray:objects];
    [link addObjectsFromArray:@[@"-o", [run stringByAppendingPathComponent:outputName]]];
    return link;
}

static NSArray<NSArray<NSString *> *> *MNCCommands(NSDictionary *config, NSDictionary *toolchain,
                                                  NSDictionary<NSString *, NSString *> *logosOutputs,
                                                  NSString *stage, NSString *run) {
    NSDictionary<NSString *, NSString *> *sdkRoots = toolchain[@"sdks"];
    NSString *sdk = sdkRoots[config[@"sdkVersion"]], *minimum = config[@"deploymentTarget"];
    NSString *cxxSDK = [config[@"sdkVersion"] isEqual:@"26.0"] ? sdkRoots[@"16.4"] : sdk;
    NSMutableArray *commands = [NSMutableArray array], *objects = [NSMutableArray array];
    for (NSString *relative in config[@"sources"]) {
        NSString *originalSource = [stage stringByAppendingPathComponent:relative];
        NSString *source = logosOutputs[relative] ?: originalSource, *ext = source.pathExtension.lowercaseString;
        BOOL cpp = [@[@"cc", @"cpp", @"cxx", @"mm"] containsObject:ext];
        BOOL objc = [@[@"m", @"mm"] containsObject:ext];
        NSString *object = [run stringByAppendingPathComponent:[NSString stringWithFormat:@"source-%03lu.o", (unsigned long)objects.count]];
        NSMutableArray *args = [@[@"clang", @"-cc1", @"-triple", [@"arm64-apple-ios" stringByAppendingString:minimum],
            @"-emit-obj", @"-target-cpu", @"apple-a7", @"-target-feature", @"+neon", @"-target-feature", @"+fp-armv8",
            @"-target-abi", @"darwinpcs", @"-fgnuc-version=4.2.1", @"-mrelocation-model", @"pic", @"-pic-level", @"2",
            @"-fblocks", @"-mframe-pointer=non-leaf", @"-funwind-tables=1", @"-fdiagnostics-parseable-fixits",
            @"-isysroot", sdk, @"-resource-dir", [toolchain[@"resources"] stringByAppendingPathComponent:@"ClangResource"],
            @"-internal-isystem", toolchain[@"headers"], @"-internal-isystem", [sdk stringByAppendingPathComponent:@"usr/include"],
            @"-internal-isystem", [sdk stringByAppendingPathComponent:@"usr/include/libxml2"],
            @"-I", stage, @"-I", originalSource.stringByDeletingLastPathComponent,
            @"-ferror-limit", @"30", config[@"optimization"],
            @"-x", objc ? (cpp ? @"objective-c++" : @"objective-c") : (cpp ? @"c++" : @"c")] mutableCopy];
        if ([config[@"sdkVersion"] isEqual:@"26.0"]) {
            [args addObjectsFromArray:@[@"-D", @"TARGET_OS_IPHONE=1", @"-D", @"TARGET_OS_IOS=1",
                @"-D", @"TARGET_OS_MAC=1", @"-D", @"TARGET_OS_OSX=0", @"-D", @"TARGET_OS_MACCATALYST=0"]];
        }
        for (NSString *frameworkPath in MNCFrameworkSearchPaths(sdk)) [args addObjectsFromArray:@[@"-F", frameworkPath]];
        for (NSString *relativeInclude in config[@"includeDirectories"]) [args addObjectsFromArray:@[@"-I", [stage stringByAppendingPathComponent:relativeInclude]]];
        for (NSString *define in config[@"defines"]) [args addObjectsFromArray:@[@"-D", define]];
        [args addObjectsFromArray:config[@"warningFlags"]];
        if (config[@"prefixHeader"]) [args addObjectsFromArray:@[@"-include", [stage stringByAppendingPathComponent:config[@"prefixHeader"]]]];
        for (NSString *forced in config[@"forcedIncludes"]) [args addObjectsFromArray:@[@"-include", [stage stringByAppendingPathComponent:forced]]];
        if (objc) {
            if ([config[@"objcArc"] boolValue]) [args addObject:@"-fobjc-arc"];
            [args addObjectsFromArray:@[[@"-fobjc-runtime=ios-" stringByAppendingString:minimum], @"-fobjc-exceptions", @"-fexceptions"]];
        }
        if (cpp) {
            // LLVM 14's libc++ headers are taken from the validated 16.4
            // compatibility SDK when targeting 26.0; sysroot and framework
            // stubs remain selected from the requested SDK above.
            [args insertObjects:@[@"-internal-isystem", [cxxSDK stringByAppendingPathComponent:@"usr/include/c++/v1"]]
                       atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(2, 2)]];
            [args addObjectsFromArray:@[[@"-std=" stringByAppendingString:config[@"cxxStandard"]], @"-fcxx-exceptions", @"-fexceptions"]];
        } else [args addObject:[@"-std=" stringByAppendingString:config[@"cStandard"]]];
        [args addObjectsFromArray:@[source, @"-o", object]];
        [commands addObject:args]; [objects addObject:object];
    }
    NSArray *schemes = [config[@"packageSchemes"] count] ? config[@"packageSchemes"] : @[@"rootless"];
    for (NSUInteger index = 0; index < schemes.count; ++index) {
        NSString *scheme = schemes[index];
        NSString *suffix = index ? [NSString stringWithFormat:@".%@", scheme] : @"";
        NSString *outputName = [[config[@"productName"] stringByAppendingString:suffix] stringByAppendingString:@".dylib"];
        [commands addObject:MNCLinkCommand(config, toolchain, objects, run, scheme, outputName)];
    }
    return commands;
}

@implementation MinisNativeCompiler
+ (NSDictionary<NSString *,id> *)capabilities {
    @synchronized(MinisNativeCompiler.class) {
        NSDictionary *toolchain = MNCPreflight();
        NSDictionary *logos = MNCLogosState();
        NSArray *installedSDKs = toolchain[@"sdkVersions"] ?: @[];
        NSMutableDictionary *languageSDKs = [NSMutableDictionary dictionary];
        if ([installedSDKs containsObject:@"16.4"])
            languageSDKs[@"16.4"] = @[@"c", @"c++", @"objective-c", @"objective-c++"];
        if ([installedSDKs containsObject:@"26.0"]) {
            NSMutableArray *sdk26Languages = [@[@"c", @"objective-c"] mutableCopy];
            if ([installedSDKs containsObject:@"16.4"]) [sdk26Languages addObjectsFromArray:@[@"c++", @"objective-c++"]];
            languageSDKs[@"26.0"] = sdk26Languages;
        }
        return @{ @"available": toolchain[@"available"], @"missing": toolchain[@"missing"], @"toolchain": toolchain,
            @"execution": @"in-process Clang cc1 and LLD Mach-O (no remote)", @"languages": @[@"c", @"c++", @"objective-c", @"objective-c++"],
            @"languageSDKs": languageSDKs, @"architectures": @[@"arm64"],
            @"sdkVersions": installedSDKs, @"supportedSDKVersions": toolchain[@"supportedSDKVersions"] ?: @[],
            @"installedSDKVersions": installedSDKs, @"logos": @([logos[@"available"] boolValue]), @"logosPreflight": logos,
            @"limits": @{ @"sources": @512, @"entries": @1024, @"depth": @12, @"fileBytes": @(MNCMaxFile), @"totalBytes": @(MNCMaxTotal) },
            @"hermetic": @NO, @"executesArtifacts": @NO, @"packages": @YES,
            @"packageSchemes": @[@"rootless", @"rootful", @"roothide"],
            @"signing": @"ad-hoc link signing plus SHA-256 CodeDirectory page-hash verification"};
    }
}

+ (NSDictionary<NSString *,id> *)buildProjectAtPath:(NSString *)projectRoot
                                  outputDirectory:(NSString *)outputRoot error:(NSError **)error {
    if (error) *error = nil;
    if (NSThread.isMainThread) { MNCFail(error, 1, @"Call native compilation on a background thread"); return nil; }
    @synchronized(MinisNativeCompiler.class) {
        @autoreleasepool {
            if (![projectRoot isKindOfClass:NSString.class] || ![outputRoot isKindOfClass:NSString.class] ||
                !projectRoot.isAbsolutePath || !outputRoot.isAbsolutePath ||
                [projectRoot rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound ||
                [outputRoot rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) {
                MNCFail(error, 1, @"Use native authorized absolute paths"); return nil;
            }
            NSString *project = projectRoot.stringByStandardizingPath.stringByResolvingSymlinksInPath;
            NSString *output = outputRoot.stringByStandardizingPath.stringByResolvingSymlinksInPath;
            if ([project isEqual:@"/"] || [output isEqual:@"/"] || MNCInside(output, project)) {
                MNCFail(error, 1, @"Output must not equal or descend from project; neither root may be /"); return nil;
            }
            int source = open(project.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            if (source < 0) { MNCFail(error, 1, @"Cannot open project directory"); return nil; }
            NSFileManager *fm = NSFileManager.defaultManager;
            if (![fm createDirectoryAtPath:output withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:error]) { close(source); return nil; }
            output = output.stringByResolvingSymlinksInPath;
            if (MNCInside(output, project)) { close(source); MNCFail(error, 1, @"Resolved output overlaps project"); return nil; }
            NSString *run = [output stringByAppendingPathComponent:[@"build-" stringByAppendingString:NSUUID.UUID.UUIDString]];
            if (mkdir(run.fileSystemRepresentation, 0700)) { close(source); MNCFail(error, 1, @"Cannot create unique build directory"); return nil; }
            NSString *logPath = [run stringByAppendingPathComponent:@"build.log"], *reportPath = [run stringByAppendingPathComponent:@"report.json"];
            NSString *manifestPath = [run stringByAppendingPathComponent:@"manifest.json"], *stage = [run stringByAppendingPathComponent:@"project"];
            FILE *log = fopen(logPath.fileSystemRepresentation, "wx");
            if (!log) { close(source); MNCFail(error, 1, @"Cannot create build log"); return nil; }
            double started = NSDate.date.timeIntervalSince1970, uptime = NSProcessInfo.processInfo.systemUptime;
            NSError *failure = nil; NSDictionary *config = nil, *artifact = nil, *toolchain = nil, *packageInputs = nil;
            NSMutableDictionary *artifactsByScheme = [NSMutableDictionary dictionary], *signatureByScheme = [NSMutableDictionary dictionary];
            NSMutableArray *files = [NSMutableArray array], *results = [NSMutableArray array];
            uint64_t total = 0; NSUInteger items = 0; BOOL snapshotComplete = NO;
            if (mkdir(stage.fileSystemRepresentation, 0700)) MNCFail(&failure, 10, @"Cannot create staging directory");
            if (!failure) snapshotComplete = MNCCopyTree(source, stage, @"", files, &total, &items, 0, &failure);
            close(source);
            if (snapshotComplete && chmod(stage.fileSystemRepresentation, 0555)) { snapshotComplete = NO; MNCFail(&failure, 10, @"Cannot freeze staging root"); }
            [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"path"] compare:b[@"path"]]; }];
            NSDictionary *manifest = @{@"schemaVersion": @1, @"snapshotComplete": @(snapshotComplete && !failure),
                @"files": files, @"totalBytes": @(total), @"originalProject": project};
            NSError *writeError = nil;
            if (!MNCJSON(manifest, manifestPath, &writeError)) failure = writeError;
            if (!failure) config = MNCConfig(stage, &failure);
            if (!failure) {
                toolchain = MNCPreflight();
                if (![toolchain[@"available"] boolValue]) failure = MNCError(30, [toolchain[@"missing"] componentsJoinedByString:@"; "]);
                else if (![toolchain[@"sdkVersions"] containsObject:config[@"sdkVersion"]])
                    failure = MNCError(30, [NSString stringWithFormat:@"Requested iOS SDK %@ is not bundled and validated (available: %@); no SDK fallback is performed",
                        config[@"sdkVersion"], [toolchain[@"sdkVersions"] componentsJoinedByString:@", "]]);
                else if ([config[@"sdkVersion"] isEqual:@"26.0"] && ![toolchain[@"sdkVersions"] containsObject:@"16.4"] &&
                         [[config[@"sources"] filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSString *source, NSDictionary *bindings) {
                             (void)bindings;
                             return [@[@"cc", @"cpp", @"cxx", @"mm", @"xm"] containsObject:source.pathExtension.lowercaseString];
                         }]] count])
                    failure = MNCError(30, @"SDK 26.0 C++/Objective-C++ requires the separately licensed and validated SDK 16.4 libc++ compatibility headers");
            }
            if (!failure && [config[@"package"] boolValue]) packageInputs = MNCReadPackageInputs(stage, files, config, &failure);
            NSMutableDictionary<NSString *, NSString *> *logosOutputs = [NSMutableDictionary dictionary];
            if (!failure) {
                NSMutableArray<NSString *> *logosSources = [NSMutableArray array];
                for (NSString *sourcePath in config[@"sources"]) {
                    NSString *extension = sourcePath.pathExtension.lowercaseString;
                    if ([extension isEqual:@"x"] || [extension isEqual:@"xm"]) [logosSources addObject:sourcePath];
                }
                if (logosSources.count) {
                    NSDictionary *logosState = MNCLogosState();
                    if (![logosState[@"available"] boolValue]) {
                        NSArray *missing = [logosState[@"missing"] isKindOfClass:NSArray.class] ? logosState[@"missing"] : @[@"Logos preprocessor unavailable"];
                        failure = MNCError(30, [NSString stringWithFormat:@"Logos sources require the optional enabled Perl/Logos integration: %@", [missing componentsJoinedByString:@"; "]]);
                    } else {
                        for (NSUInteger index = 0; index < [config[@"sources"] count]; ++index) {
                            NSString *sourcePath = config[@"sources"][index];
                            NSString *extension = sourcePath.pathExtension.lowercaseString;
                            if (![extension isEqual:@"x"] && ![extension isEqual:@"xm"]) continue;
                            NSError *logosError = nil;
                            NSString *generated = MNCLogosPreprocessSource(stage, sourcePath, run, index,
                                                                           config[@"logosGenerator"], log, &logosError);
                            if (!generated) {
                                failure = logosError ?: MNCError(31, @"Logos preprocessing failed");
                                break;
                            }
                            logosOutputs[sourcePath] = generated;
                            [results addObject:@{@"stage": @"logos", @"source": sourcePath,
                                                 @"generatedSource": generated, @"outputValidated": @YES}];
                        }
                    }
                }
            }
            FILE *input = NULL;
            if (!failure) { input = fopen("/dev/null", "r"); if (!input) failure = MNCError(30, @"Cannot open empty compiler input stream"); }
            if (!failure) {
                NSArray *commands = MNCCommands(config, toolchain, logosOutputs, stage, run);
                NSUInteger sourceCount = [config[@"sources"] count];
                NSArray *linkSchemes = [config[@"packageSchemes"] count] ? config[@"packageSchemes"] : @[@"rootless"];
                for (NSUInteger index = 0; index < commands.count; ++index) {
                    BOOL compile = index < sourceCount;
                    if (!compile && failure) break; // Never link after any failed translation unit.
                    NSArray *args = commands[index];
                    NSData *encoded = [NSJSONSerialization dataWithJSONObject:args options:0 error:nil];
                    fprintf(log, "\nargv: %.*s\n", (int)encoded.length, (const char *)encoded.bytes); fflush(log);
                    double stepStart = NSProcessInfo.processInfo.systemUptime;
                    int status = MNCInvoke(args, input, log);
                    NSError *validationError = nil; NSDictionary *produced = nil;
                    if (!status) produced = MNCArtifact(args.lastObject, compile ? MH_OBJECT : MH_DYLIB, &validationError);
                    NSMutableDictionary *result = [@{@"stage": compile ? @"compile" : @"link", @"argv": args, @"exit": @(status),
                        @"outputValidated": @(produced != nil), @"durationSeconds": @(NSProcessInfo.processInfo.systemUptime - stepStart)} mutableCopy];
                    if (compile) result[@"source"] = config[@"sources"][index];
                    else result[@"scheme"] = linkSchemes[index - sourceCount];
                    if (validationError) result[@"error"] = validationError.localizedDescription;
                    [results addObject:result]; fprintf(log, "exit=%d; outputValidated=%s\n", status, produced ? "yes" : "no"); fflush(log);
                    if (status || !produced) {
                        failure = validationError ?: MNCError(compile ? 31 : 32, [NSString stringWithFormat:@"%@ failed (exit %d); inspect build.log", compile ? @"Clang cc1" : @"LLD Mach-O", status]);
                        if (!compile || ![config[@"collectErrors"] boolValue]) break;
                    } else if (!compile) {
                        NSString *scheme = linkSchemes[index - sourceCount];
                        artifactsByScheme[scheme] = produced;
                        if (!artifact) artifact = produced;
                    }
                }
            }
            if (input) fclose(input);
            NSArray *builtSchemes = [config[@"packageSchemes"] count] ? config[@"packageSchemes"] : @[@"rootless"];
            if (!failure && !artifact) failure = MNCError(40, @"Build did not produce a validated dylib");
            // This is the existing page-hash gate, run before any bytes reach
            // MNCDebPackage. A link flag alone is never treated as proof.
            if (!failure) for (NSString *scheme in builtSchemes) {
                NSDictionary *candidate = artifactsByScheme[scheme]; NSData *image = candidate ? [NSData dataWithContentsOfFile:candidate[@"path"]] : nil;
                NSError *signatureError = nil;
                if (!candidate || ![MNCDebPackage validateSignedDylib:image error:&signatureError]) {
                    failure = signatureError ?: MNCError(40, [NSString stringWithFormat:@"Missing signed artifact for %@", scheme]);
                    fprintf(log, "signature gate failed for %s: %s\n", scheme.UTF8String, failure.localizedDescription.UTF8String);
                    break;
                }
                signatureByScheme[scheme] = @YES;
            }
            NSMutableArray *packageReports = [NSMutableArray array];
            if (!failure && [config[@"package"] boolValue]) {
                NSDictionary *control = packageInputs[@"control"]; NSData *filter = packageInputs[@"filter"]; NSString *bundleID = packageInputs[@"bundleID"];
                for (NSString *scheme in builtSchemes) {
                    NSDictionary *candidate = artifactsByScheme[scheme]; NSData *image = [NSData dataWithContentsOfFile:candidate[@"path"]];
                    NSError *packageError = nil;
                    NSData *deb = [MNCDebPackage buildDylib:image name:config[@"productName"] bundleID:bundleID
                                                       scheme:MNCDebScheme(scheme) control:control filterPlist:filter resources:packageInputs[@"resources"] ?: @[] error:&packageError];
                    NSString *packagePath = [run stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@.deb", config[@"productName"], scheme]];
                    if (!deb || ![deb writeToFile:packagePath options:NSDataWritingAtomic error:&packageError]) {
                        failure = packageError ?: MNCError(41, [NSString stringWithFormat:@"Deb packaging failed for %@", scheme]);
                        fprintf(log, "package failed for %s: %s\n", scheme.UTF8String, failure.localizedDescription.UTF8String);
                        break;
                    }
                    [packageReports addObject:@{ @"scheme": scheme, @"dylib": candidate[@"path"], @"deb": packagePath,
                                                @"bytes": @(deb.length), @"signatureVerified": @YES,
                                                @"projectResourcesIncluded": @([packageInputs[@"resources"] count] > 0),
                                                @"projectResourceCount": @([packageInputs[@"resources"] count]),
                                                @"payloadScope": @"generated dylib + filter plist + control + validated project resources" }];
                    fprintf(log, "package generated for %s: %s (%lu bytes)\n", scheme.UTF8String, packagePath.UTF8String, (unsigned long)deb.length);
                }
            }
            BOOL packagesComplete = ![config[@"package"] boolValue] || packageReports.count == builtSchemes.count;
            BOOL success = !failure && artifact != nil && packagesComplete;
            fprintf(log, "\nBUILD %s; artifacts are never executed, installed, or injected\n", success ? "SUCCEEDED" : "FAILED");
            if (failure) fprintf(log, "%s\n", failure.localizedDescription.UTF8String);
            if (fclose(log)) { failure = MNCError(50, @"Cannot finalize build log"); success = NO; }
            NSMutableDictionary *report = [@{@"schemaVersion": @1, @"success": @(success), @"execution": @"in-process Clang cc1 / LLD Mach-O",
                @"origin": @"Dylix 38b95e3 (modified Foundation port)", @"buildDirectory": run, @"reportPath": reportPath,
                @"logPath": logPath, @"manifestPath": manifestPath, @"log_path": logPath, @"report_path": reportPath,
                @"manifest_path": manifestPath, @"build_directory": run, @"commands": results, @"snapshotComplete": @(snapshotComplete),
                @"startedAt": @(started), @"finishedAt": @(NSDate.date.timeIntervalSince1970),
                @"durationSeconds": @(NSProcessInfo.processInfo.systemUptime - uptime),
                @"artifactExecuted": @NO, @"signing": @"ad-hoc link signing; SHA-256 CodeDirectory page-hash gate before packaging", @"signatureVerified": @(success && signatureByScheme.count == builtSchemes.count),
                @"packageSchemes": builtSchemes, @"packages": packageReports, @"hermetic": @NO} mutableCopy];
            if (config) report[@"configuration"] = config;
            if (toolchain) report[@"toolchain"] = toolchain;
            if (artifact) report[@"artifact"] = artifact;
            if (artifactsByScheme.count) report[@"artifacts"] = artifactsByScheme;
            if (failure) report[@"error"] = @{@"domain": failure.domain, @"code": @(failure.code), @"message": failure.localizedDescription};
            // Normal failed builds are persisted reports, not Cocoa API failures.
            // Only inability to persist the report returns nil / sets NSError.
            if (!MNCJSON(report, reportPath, error)) return nil;
            return [report copy];
        }
    }
}
@end
