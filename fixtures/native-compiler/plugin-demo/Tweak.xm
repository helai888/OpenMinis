#import <Foundation/Foundation.h>

@interface MCDemoTarget : NSObject
- (NSString *)status;
@end

%hook MCDemoTarget

- (NSString *)status {
    NSString *original = %orig;
    return [original stringByAppendingString:@"+logos-hooked"];
}

%end
