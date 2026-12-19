// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSString *const MNCDebPackageErrorDomain;

typedef NS_ENUM(NSInteger, MNCDebPackageScheme) {
    MNCDebPackageSchemeRootless = 0,
    MNCDebPackageSchemeRootful = 1,
    MNCDebPackageSchemeRoothide = 2,
};

/// Resource record: { path: package-relative install destination, data: NSData,
/// executable: NSNumber(bool, optional) }. No filesystem access occurs here.
/// Ordinary resources go to data.tar.gz. The only accepted DEBIAN paths are
/// DEBIAN/{preinst,postinst,prerm,postrm,extrainst_,config,triggers,conffiles};
/// these are normalized to ./<name> in control.tar.gz. The six script entries
/// use mode 0755, while triggers and conffiles use mode 0644. DEBIAN/control
/// is generated and cannot be overridden. The builder never executes or
/// interprets resource contents.
@interface MNCDebPackage : NSObject
/// Validate the exact signature gate used before packaging. This checks a thin
/// ARM64 MH_DYLIB with one ad-hoc SHA-256 CodeDirectory and every covered
/// page hash; it does not establish trust-cache admission or device usability.
+ (BOOL)validateSignedDylib:(NSData *)dylib
                       error:(NSError * _Nullable __autoreleasing *)error;
/// Returns a complete Debian ar archive in memory, or nil with NSError.
/// `control` fields are scalar values (Package/Name/Version/Maintainer/
/// Description required; Depends/Section/Priority optional); Architecture is
/// selected by `scheme`. `filterPlist` must serialize to a nonempty Filter dict.
/// Input dylib must be a thin signed ARM64 MH_DYLIB with a verified ad-hoc
/// SHA-256 CodeDirectory. This validates integrity, not device trust/admission.
+ (nullable NSData *)buildDylib:(NSData *)dylib
                           name:(NSString *)name
                       bundleID:(NSString *)bundleID
                         scheme:(MNCDebPackageScheme)scheme
                        control:(NSDictionary<NSString *, NSString *> *)control
                    filterPlist:(NSData *)filterPlist
                      resources:(NSArray<NSDictionary *> *)resources
                          error:(NSError * _Nullable __autoreleasing *)error;
@end
NS_ASSUME_NONNULL_END
