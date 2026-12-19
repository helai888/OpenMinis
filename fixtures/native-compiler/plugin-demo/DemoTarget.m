#import <Foundation/Foundation.h>

@interface MCDemoTarget : NSObject
@property(nonatomic, copy) NSString *statusText;
- (NSString *)status;
@end

@implementation MCDemoTarget
- (instancetype)init {
    self = [super init];
    if (self) { _statusText = @"fixture-ready"; }
    return self;
}

- (NSString *)status { return self.statusText; }
@end
