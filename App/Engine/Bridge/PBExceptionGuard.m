#import "PBExceptionGuard.h"
NSString *_Nullable PBRunCatchingException(void (^block)(void)) {
    @try { block(); return nil; }
    @catch (NSException *e) {
        return [NSString stringWithFormat:@"%@: %@",
                e.name ?: @"NSException",
                e.reason ?: @"(no reason)"];
    }
}
