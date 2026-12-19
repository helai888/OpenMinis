// Add to an XCTest target on Apple platforms; no fixture binary is checked in.
#import <XCTest/XCTest.h>
#import <mach-o/loader.h>
#import <CommonCrypto/CommonDigest.h>
#import <zlib.h>
#import "../../Package/MNCDebPackage.h"

static void BE(uint8_t*p,uint32_t v){p[0]=v>>24;p[1]=v>>16;p[2]=v>>8;p[3]=v;}
static NSData *SignedFixture(NSString *install, NSString *rpath) {
    NSMutableData *d=[NSMutableData dataWithLength:sizeof(struct mach_header_64)];
    struct mach_header_64 h={0};h.magic=MH_MAGIC_64;h.cputype=CPU_TYPE_ARM64;h.cpusubtype=CPU_SUBTYPE_ARM64_ALL;h.filetype=MH_DYLIB;h.ncmds=3;memcpy(d.mutableBytes,&h,sizeof h);
    struct dylib_command id={0};id.cmd=LC_ID_DYLIB;id.dylib.name.offset=sizeof id;NSUInteger ids=(sizeof id+install.length+1+7)&~7;id.cmdsize=(uint32_t)ids;[d appendBytes:&id length:sizeof id];[d appendData:[install dataUsingEncoding:NSUTF8StringEncoding]];uint8_t zero=0;[d appendBytes:&zero length:1];while(d.length%8)[d appendBytes:&zero length:1];
    struct rpath_command rp={0};rp.cmd=LC_RPATH;rp.path.offset=sizeof rp;NSUInteger rps=(sizeof rp+rpath.length+1+7)&~7;rp.cmdsize=(uint32_t)rps;[d appendBytes:&rp length:sizeof rp];[d appendData:[rpath dataUsingEncoding:NSUTF8StringEncoding]];[d appendBytes:&zero length:1];while(d.length%8)[d appendBytes:&zero length:1];
    struct linkedit_data_command sc={0};sc.cmd=LC_CODE_SIGNATURE;sc.cmdsize=sizeof sc;sc.dataoff=4096;sc.datasize=96;[d appendBytes:&sc length:sizeof sc];
    h.sizeofcmds=(uint32_t)(d.length-sizeof h);memcpy(d.mutableBytes,&h,sizeof h);while(d.length<4096)[d appendBytes:&zero length:1];[d increaseLengthBy:96];uint8_t*b=d.mutableBytes+4096;BE(b,0xfade0cc0);BE(b+4,96);BE(b+8,1);BE(b+12,0);BE(b+16,20);uint8_t*cd=b+20;BE(cd,0xfade0c02);BE(cd+4,76);BE(cd+8,0x20001);BE(cd+12,2);BE(cd+16,44);BE(cd+20,0);BE(cd+24,0);BE(cd+28,1);BE(cd+32,4096);cd[36]=32;cd[37]=2;cd[39]=12;CC_SHA256(d.bytes,4096,cd+44);return d;
}
static NSData *Gunzip(NSData*input){z_stream z={0};z.next_in=(Bytef*)input.bytes;z.avail_in=(uInt)input.length;if(inflateInit2(&z,15+16)!=Z_OK)return nil;NSMutableData*out=[NSMutableData data];uint8_t buf[4096];int rc;do{z.next_out=buf;z.avail_out=sizeof buf;rc=inflate(&z,Z_NO_FLUSH);if(rc!=Z_OK&&rc!=Z_STREAM_END){inflateEnd(&z);return nil;}[out appendBytes:buf length:sizeof buf-z.avail_out];}while(rc!=Z_STREAM_END);inflateEnd(&z);return out;}
static NSDictionary *TarEntry(NSData *tar, NSString *wanted) {
    const uint8_t *b=tar.bytes;NSUInteger off=0;
    while(off+512<=tar.length){const uint8_t*h=b+off;if(h[0]==0)break;char name[101]={0},prefix[156]={0},full[260]={0},sizeText[13]={0},modeText[8]={0};memcpy(name,h,100);memcpy(prefix,h+345,155);if(prefix[0])snprintf(full,sizeof full,"%s/%s",prefix,name);else snprintf(full,sizeof full,"%s",name);memcpy(sizeText,h+124,12);memcpy(modeText,h+100,8);unsigned long long len=strtoull(sizeText,NULL,8);if(len>tar.length-off-512)return nil;if(strcmp(full,wanted.UTF8String)==0)return @{ @"data":[NSData dataWithBytes:h+512 length:(NSUInteger)len],@"mode":@((unsigned long)strtoull(modeText,NULL,8)) };NSUInteger step=512+((NSUInteger)len+511)/512*512;if(step>tar.length-off)return nil;off+=step;}
    return nil;
}
static NSDictionary *ArMembers(NSData *deb) {
    if(deb.length<8||memcmp(deb.bytes,"!<arch>\n",8)!=0)return nil;const uint8_t*b=deb.bytes;NSUInteger off=8;NSMutableDictionary*out=[NSMutableDictionary dictionary];
    while(off<deb.length){if(off+60>deb.length)return nil;char name[17]={0},sizeText[11]={0};memcpy(name,b+off,16);memcpy(sizeText,b+off+48,10);unsigned long long len=strtoull(sizeText,NULL,10);if(len>deb.length-off-60)return nil;NSString*n=[[NSString stringWithUTF8String:name] stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" /"]];out[n]=[NSData dataWithBytes:b+off+60 length:(NSUInteger)len];NSUInteger step=60+(NSUInteger)len+((NSUInteger)len&1);if(step>deb.length-off)return nil;off+=step;}
    return off==deb.length?out:nil;
}
static NSDictionary *Metadata(void){return @{ @"Package":@"com.test.demo",@"Name":@"Demo",@"Version":@"1.0",@"Maintainer":@"Test <test@example.invalid>",@"Description":@"Package fixture",@"Depends":@"mobilesubstrate"};}
static NSData *Filter(void){return [NSPropertyListSerialization dataWithPropertyList:@{@"Filter":@{@"Bundles":@[@"com.example.target"]}} format:NSPropertyListXMLFormat_v1_0 options:0 error:nil];}
@interface MNCDebPackageTests:XCTestCase @end
@implementation MNCDebPackageTests
- (void)testAllThreeSchemesProduceArAndTarMembers {
    NSArray<NSString*>*ids=@[@"@rpath/Demo.dylib",@"@rpath/Demo.dylib",@"@loader_path/.jbroot/Library/MobileSubstrate/DynamicLibraries/Demo.dylib"];
    NSArray<NSString*>*rps=@[@"/var/jb/Library/Frameworks",@"/Library/Frameworks",@"@loader_path/.jbroot/Library/Frameworks"];
    NSArray<NSString*>*paths=@[@"./var/jb/Library/MobileSubstrate/DynamicLibraries/Demo.dylib",@"./Library/MobileSubstrate/DynamicLibraries/Demo.dylib",@"./Library/MobileSubstrate/DynamicLibraries/Demo.dylib"];
    for(NSUInteger s=0;s<3;s++){NSError*e=nil;NSData*bin=SignedFixture(ids[s],rps[s]);NSData*deb=[MNCDebPackage buildDylib:bin name:@"Demo" bundleID:@"com.example.target" scheme:(MNCDebPackageScheme)s control:Metadata() filterPlist:Filter() resources:@[] error:&e];XCTAssertNotNil(deb,@"%@",e);const uint8_t*b=deb.bytes;XCTAssertEqual(deb.length>8?memcmp(b,"!<arch>\n",8):1,0);NSUInteger off=8;NSMutableSet*members=[NSMutableSet set];for(int i=0;i<3;i++){XCTAssertLessThanOrEqual(off+60,deb.length);char name[17]={0};memcpy(name,b+off,16);char sizeText[11]={0};memcpy(sizeText,b+off+48,10);NSUInteger size=(NSUInteger)strtoull(sizeText,NULL,10);NSString*n=[[NSString stringWithUTF8String:name] stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" /"]];[members addObject:n];NSData*g=[deb subdataWithRange:NSMakeRange(off+60,size)];if([n hasSuffix:@".tar.gz"]){NSData*t=Gunzip(g);XCTAssertNotNil(t);BOOL found=NO;for(NSUInteger p=0;p+512<=t.length;){const uint8_t*h=(const uint8_t*)t.bytes+p;if(h[0]==0)break;char nm[101]={0},prefix[156]={0},full[260]={0};memcpy(nm,h,100);memcpy(prefix,h+345,155);if(prefix[0])snprintf(full,sizeof full,"%s/%s",prefix,nm);else snprintf(full,sizeof full,"%s",nm);if(strcmp(full,paths[s].UTF8String)==0)found=YES;char sz[13]={0};memcpy(sz,h+124,12);NSUInteger len=(NSUInteger)strtoull(sz,NULL,8);p+=512+((len+511)/512)*512;}if([n isEqual:@"data.tar.gz"])XCTAssertTrue(found); }off+=60+size+(size&1);}XCTAssertEqualObjects(members,([NSSet setWithArray:@[@"debian-binary",@"control.tar.gz",@"data.tar.gz"]]));}
}
- (void)testRejectsPathTraversalDuplicateAndControlInjection {
 NSData*bin=SignedFixture(@"@rpath/Demo.dylib",@"/var/jb/Library/Frameworks");NSError*e=nil;
 NSArray*traversal=@[@{@"path":@"../../escape",@"data":[NSData data]}];XCTAssertNil(([MNCDebPackage buildDylib:bin name:@"Demo" bundleID:@"com.example.target" scheme:MNCDebPackageSchemeRootless control:Metadata() filterPlist:Filter() resources:traversal error:&e]));XCTAssertNotNil(e);
 e=nil;NSArray*conflict=@[@{@"path":@"Library/x",@"data":[NSData data]},@{@"path":@"Library/x/y",@"data":[NSData data]}];XCTAssertNil([MNCDebPackage buildDylib:bin name:@"Demo" bundleID:@"com.example.target" scheme:MNCDebPackageSchemeRootless control:Metadata() filterPlist:Filter() resources:conflict error:&e]);XCTAssertNotNil(e);
 NSMutableDictionary*m=[Metadata() mutableCopy];m[@"Description"]=@"OK\nPackage: injected";e=nil;XCTAssertNil([MNCDebPackage buildDylib:bin name:@"Demo" bundleID:@"com.example.target" scheme:MNCDebPackageSchemeRootless control:m filterPlist:Filter() resources:@[] error:&e]);XCTAssertNotNil(e);
 e=nil;XCTAssertNil([MNCDebPackage buildDylib:[NSData dataWithBytes:"not-macho" length:9] name:@"Demo" bundleID:@"com.example.target" scheme:MNCDebPackageSchemeRootless control:Metadata() filterPlist:Filter() resources:@[] error:&e]);XCTAssertNotNil(e);
}
- (void)testMaintenanceScriptsAreInControlTarAndExecutable {
 NSData*bin=SignedFixture(@"@rpath/Demo.dylib",@"/var/jb/Library/Frameworks");NSError*e=nil;
 NSData*script=[@"#!/bin/sh\n# inert fixture; never executed\n" dataUsingEncoding:NSUTF8StringEncoding];NSData*triggers=[@"interest-noawait com.example.target\n" dataUsingEncoding:NSUTF8StringEncoding];NSData*conffiles=[@"/etc/example.conf\n" dataUsingEncoding:NSUTF8StringEncoding];
 NSArray*hooks=@[@"preinst",@"postinst",@"prerm",@"postrm",@"extrainst_",@"config"];NSMutableArray*resources=[NSMutableArray array];for(NSString*h in hooks)[resources addObject:@{@"path":[@"DEBIAN/" stringByAppendingString:h],@"data":script}];
 [resources addObject:@{@"path":@"DEBIAN/triggers",@"data":triggers}];[resources addObject:@{@"path":@"DEBIAN/conffiles",@"data":conffiles}];[resources addObject:@{@"path":@"Library/example.txt",@"data":[NSData dataWithBytes:"ordinary" length:8]}];
 NSData*deb=[MNCDebPackage buildDylib:bin name:@"Demo" bundleID:@"com.example.target" scheme:MNCDebPackageSchemeRootless control:Metadata() filterPlist:Filter() resources:resources error:&e];XCTAssertNotNil(deb,@"%@",e);
 NSDictionary*ar=ArMembers(deb);XCTAssertEqual(ar.count,3u);NSData*control=Gunzip(ar[@"control.tar.gz"]);NSData*data=Gunzip(ar[@"data.tar.gz"]);XCTAssertNotNil(control);XCTAssertNotNil(data);
 for(NSString*h in hooks){NSDictionary*entry=TarEntry(control,[NSString stringWithFormat:@"./%@",h]);XCTAssertNotNil(entry,@"missing control member %@",h);XCTAssertEqualObjects(entry[@"data"],script);XCTAssertEqual([entry[@"mode"] unsignedLongValue],0755u);XCTAssertNil(TarEntry(data,[NSString stringWithFormat:@"./%@",h]));}
 NSDictionary*trigger=TarEntry(control,@"./triggers");XCTAssertNotNil(trigger);XCTAssertEqualObjects(trigger[@"data"],triggers);XCTAssertEqual([trigger[@"mode"] unsignedLongValue],0644u);
 NSDictionary*conf=TarEntry(control,@"./conffiles");XCTAssertNotNil(conf);XCTAssertEqualObjects(conf[@"data"],conffiles);XCTAssertEqual([conf[@"mode"] unsignedLongValue],0644u);
 XCTAssertNotNil(TarEntry(control,@"./control"));XCTAssertNil(TarEntry(control,@"./DEBIAN/postinst"));XCTAssertNil(TarEntry(control,@"./DEBIAN/control"));XCTAssertNotNil(TarEntry(data,@"./Library/example.txt"));
}
- (void)testRejectsUnsupportedDebianPathsAndSymlinkResourceShape {
 NSData*bin=SignedFixture(@"@rpath/Demo.dylib",@"/var/jb/Library/Frameworks");
 NSArray*badPaths=@[@"DEBIAN/control",@"DEBIAN/not-a-hook",@"DEBIAN/postinst/child",@"DEBIAN/../../escape",@"DEBIAN/./preinst"];
 for(NSString*p in badPaths){NSError*e=nil;NSArray*r=@[@{@"path":p,@"data":[NSData data]}];XCTAssertNil(([MNCDebPackage buildDylib:bin name:@"Demo" bundleID:@"com.example.target" scheme:MNCDebPackageSchemeRootless control:Metadata() filterPlist:Filter() resources:r error:&e]),@"accepted %@",p);XCTAssertNotNil(e,@"missing error for %@",p);}
 NSError*e=nil;NSArray*duplicate=@[@{@"path":@"DEBIAN/preinst",@"data":[NSData data]},@{@"path":@"DEBIAN/preinst",@"data":[NSData data]}];XCTAssertNil(([MNCDebPackage buildDylib:bin name:@"Demo" bundleID:@"com.example.target" scheme:MNCDebPackageSchemeRootless control:Metadata() filterPlist:Filter() resources:duplicate error:&e]));XCTAssertNotNil(e);
 e=nil;NSArray*symlink=@[@{@"path":@"DEBIAN/postinst",@"data":[NSData data],@"symlink":@"../../escape"}];XCTAssertNil(([MNCDebPackage buildDylib:bin name:@"Demo" bundleID:@"com.example.target" scheme:MNCDebPackageSchemeRootless control:Metadata() filterPlist:Filter() resources:symlink error:&e]));XCTAssertNotNil(e);
 e=nil;NSArray*nonExecutableHook=@[@{@"path":@"DEBIAN/postinst",@"data":[NSData data],@"executable":@NO}];XCTAssertNil(([MNCDebPackage buildDylib:bin name:@"Demo" bundleID:@"com.example.target" scheme:MNCDebPackageSchemeRootless control:Metadata() filterPlist:Filter() resources:nonExecutableHook error:&e]));XCTAssertNotNil(e);
 e=nil;NSArray*executableMetadata=@[@{@"path":@"DEBIAN/triggers",@"data":[NSData data],@"executable":@YES}];XCTAssertNil(([MNCDebPackage buildDylib:bin name:@"Demo" bundleID:@"com.example.target" scheme:MNCDebPackageSchemeRootless control:Metadata() filterPlist:Filter() resources:executableMetadata error:&e]));XCTAssertNotNil(e);
}
@end
