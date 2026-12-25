// 注入测试应用：Sparkle 定时检查的间隔下限从 1 小时改成 10 秒，别的不动。
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

__attribute__((constructor)) static void install(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        Method method = class_getInstanceMethod(NSClassFromString(@"SPUUpdaterSettings"), NSSelectorFromString(@"minimumUpdateCheckInterval"));
        method_setImplementation(method, imp_implementationWithBlock(^NSTimeInterval(id settings) { return 10; }));
    });
}
