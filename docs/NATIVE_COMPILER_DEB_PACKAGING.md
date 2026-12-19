# Native compiler Debian packaging contract

This is an additive Foundation-only package component for the Minis native compiler port. It was compared against Dylix revision `38b95e3c7a6315b6fab30d4a265132bc5dc24c4a`, notably `App/DebPackage.m`, `PackageLinking.h`, and `DylibSignature.h`. It does not import Dylix UIKit/app code or its `libarchive` dependency. GPL-3.0-or-later provenance follows `NativeCompiler/NOTICE.md`.

## Files and public API

- `src/ios/NativeCompiler/Package/MNCDebPackage.h`
- `src/ios/NativeCompiler/Package/MNCDebPackage.m`
- `src/ios/NativeCompiler/Tests/Package/MNCDebPackageTests.m` (XCTest source; not registered in the project graph)
- `src/ios/NativeCompiler/Tests/Package/test_package_static.py` (portable static checks)

```objc
NSData *deb = [MNCDebPackage buildDylib:dylibData
                                  name:productName
                              bundleID:targetBundleID
                                scheme:MNCDebPackageSchemeRootless // Rootful / Roothide also available
                               control:@{
    @"Package": @"com.example.tweak", @"Name": @"Tweak",
    @"Version": @"1.0", @"Maintainer": @"Developer <dev@example.invalid>",
    @"Description": @"Built on device", @"Depends": @"mobilesubstrate"
}
                           filterPlist:filterPlistData
                             resources:@[]
                                 error:&error];
```

A non-nil return is a complete `.deb` byte buffer; nil is failure. Call off the main thread and persist the returned bytes to a fresh, app-private output path. Do not accept a package path or read arbitrary files through this API; resource payloads are caller-provided `NSData` with explicit relative install destinations (`{ path, data, executable? }`). The function does no filesystem access, command execution, extraction, installation, signing, injection, or execution of the dylib.

## Supported formats and safety

- Debian `ar` container (`debian-binary`, `control.tar.gz`, `data.tar.gz`), USTAR archives, gzip produced with in-process zlib (`deflateInit2` gzip wrapper); no `ar`, `tar`, `gzip`, `dpkg-deb`, shell, or libarchive subprocess/library use.
- Validates a thin little-endian ARM64 `MH_DYLIB` and a single ad-hoc SHA-256 CodeDirectory, including page hashes, from the input. This is integrity verification only: it is not signing, trust-cache admission, device acceptance, or proof of usability.
- Scheme architecture/path layout follows Dylix: rootless `iphoneos-arm64` installs under `./var/jb/Library/MobileSubstrate/DynamicLibraries`; rootful `iphoneos-arm` and roothide `iphoneos-arm64e` install under `./Library/MobileSubstrate/DynamicLibraries`. The Mach-O `LC_ID_DYLIB` and `LC_RPATH` must already match the selected scheme; roothide rejects legacy `/var/jb`/Substrate references. **Packaging does not rewrite load commands or adapt a binary to a scheme.**
- Required scalar control fields: `Package`, `Name`, `Version`, `Maintainer`, `Description`. Optional: `Depends`, `Section`, `Priority`. `Architecture` is set by the scheme; unknown fields, newlines, invalid package/version values, and invalid bundle identifiers fail closed. Multiline Debian control descriptions are unsupported.
- Resource records remain caller-provided `{ path, data, executable? }` dictionaries: `path` is the final package archive path and `data` is `NSData`. The package API does not access project files. The `MinisNativeCompiler` adapter reads only files from its validated, immutable project snapshot: all regular files below `layout/` map to paths below the package root, and explicit `resources: [{ "source": "project-relative/file", "destination": "Library/.../file" }]` mappings can add individual files or recursively map directories. Destinations must be safe and unique; the archive builder rejects duplicate paths, traversal, type conflicts, links and special files. The engine applies bounded file/count/total limits. Project resources must be trusted; the API itself remains filesystem-free.
- Accepted script destinations are exactly `DEBIAN/{preinst,postinst,prerm,postrm,config,extrainst_}`. The first four are Debian lifecycle maintainer scripts, `config` is the debconf configuration script, and `extrainst_` is retained for Dylix compatibility. The supported non-script control resources are exactly `DEBIAN/{triggers,conffiles}`. All eight are normalized to `./<name>` entries in `control.tar.gz` as required by Debian package layout; they are not emitted under a `DEBIAN/` archive directory or into `data.tar.gz`. `DEBIAN/control` is generated and cannot be supplied or overridden, and all other `DEBIAN/` paths fail closed. The six script entries are emitted mode `0755`; `triggers` and `conffiles` are mode `0644`. Contradictory explicit `executable` flags are rejected. Resource path traversal, duplicate destinations, file/directory collisions, and unknown resource fields fail closed; symlinks cannot be represented by this filesystem-free `NSData` API. Maintainer script contents are opaque bytes: the packager never parses, interprets, or executes them. The allowlist protects archive layout and generated control metadata; it does **not** prove a script's behavior safe. Package authors must review script content because package managers may execute these hooks during install/removal. Never pass untrusted hook bytes.
- Filter plist must be a valid plist containing nonempty `Filter` dictionary; if it has `Filter.Bundles`, the requested bundle identifier must be present. At most 1 MiB.
- Limits: 64 MiB per file, 128 MiB total uncompressed file data, 512 package resource entries including the dylib/plist. Result and intermediate tar/gzip buffers are memory resident; the peak can be several times the uncompressed size. Callers should apply a smaller app-specific cap if appropriate.

## Build integration contract

`MinisNativeCompiler` connects explicit `package: true` requests to this builder. `packageSchemes` must be a unique nonempty subset of `rootless`, `rootful`, and `roothide`; each scheme gets its own linked output and package. The staged project must contain bounded UTF-8 root-level `control` and exactly one root-level plist. The adapter accepts only known Dylix control fields, requires the five package fields, validates optional `Architecture`, and filters the known `Author`/`Architecture` fields before calling this API; unknown fields, folded/newline values, path escapes, symlinks, and oversized metadata fail before compilation. Full filter bytes are preserved; at least one ASCII bundle identifier in `Filter.Bundles` is selected as the API bundleID while other filter entries (including non-ASCII bundle values) remain intact.

Runtime resources are now collected from validated inputs: project files under root `layout/` retain their relative install destinations; additional files or directories may be mapped through the bounded `resources` array (`source` project-relative, `destination` package-relative). The engine carries the snapshot's executable mode into ordinary package resources, marks allowlisted Debian maintainer scripts executable, and the package builder enforces entry/size/collision/path constraints. `DEBIAN/control` remains generated from root control metadata and cannot be overridden. A successful archive includes the generated dylib, filter plist, control and the resource files actually declared or staged; the project author remains responsible for declaring all runtime files the plugin needs.

`MNCDebPackage.m` is registered in the Minis app target and uses in-process zlib. The XCTest source remains a portable Apple-platform test fixture and is not claimed to have run here. Package installation, injection, trust-cache admission, and execution of generated code are not included.
## Verification status

`test_package_static.py` checks source-level limits, scheme labels and absence of process-launch calls. `MNCDebPackageTests.m` creates a synthetic signed Mach-O test fixture in memory and checks ar member framing, gzip/tar contents, all three schemes, traversal rejection and control injection rejection when run under XCTest. Static source syntax can be checked using the Dylix iPhoneOS SDK headers and Clang. No XCTest run, Xcode app build, device package manager install, trust-cache test, or runtime injection has been performed here.
