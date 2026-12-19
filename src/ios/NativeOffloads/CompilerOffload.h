// Native in-process compiler CLI. There is deliberately no install/run/inject API.
#ifndef CompilerOffload_h
#define CompilerOffload_h
#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
void compiler_offload_register(void);
// C wrappers keep the engine's ObjC selector / NSError contract independent of
// Swift's automatic throwing-method name import. Called on a utility queue only.
NSDictionary *compiler_offload_capabilities(void);
NSDictionary * _Nullable compiler_offload_build(NSString *projectRoot,
                                                NSString *outputRoot,
                                                NSError * _Nullable * _Nullable error);
NS_ASSUME_NONNULL_END
#endif
