#import <Foundation/Foundation.h>
#include <string.h>

@protocol KeyTaoVoiceClientID <NSObject>
@optional
- (NSString * _Nullable)uniqueClientIdentifierString;
@end

BOOL keytao_objc_try_catch(void (^ _Nonnull block)(void)) {
    @try {
        block();
        return YES;
    } @catch (NSException *exception) {
        NSLog(@"KeyTao: caught Objective-C exception from host call: %@ (%@)",
              exception.name, exception.reason ?: @"");
        return NO;
    }
}

BOOL keytao_objc_is_equal(const void * _Nonnull a, const void * _Nonnull b) {
    @try {
        id objA = (__bridge id)a;
        id objB = (__bridge id)b;
        return [objA isEqual:objB];
    } @catch (NSException *exception) {
        NSLog(@"KeyTao: caught Objective-C exception in isEqual:: %@ (%@)",
              exception.name, exception.reason ?: @"");
        return NO;
    }
}

char * _Nullable keytao_objc_copy_unique_client_id(const void * _Nonnull client) {
    @try {
        id obj = (__bridge id)client;
        if (![obj respondsToSelector:@selector(uniqueClientIdentifierString)]) {
            return NULL;
        }
        id result = [(id<KeyTaoVoiceClientID>)obj uniqueClientIdentifierString];
        if (![result isKindOfClass:[NSString class]]) {
            return NULL;
        }
        NSString *str = (NSString *)result;
        if (str.length == 0) {
            return NULL;
        }
        const char *utf8 = str.UTF8String;
        return utf8 ? strdup(utf8) : NULL;
    } @catch (NSException *exception) {
        NSLog(@"KeyTao: caught Objective-C exception in uniqueClientIdentifierString: %@ (%@)",
              exception.name, exception.reason ?: @"");
        return NULL;
    }
}
