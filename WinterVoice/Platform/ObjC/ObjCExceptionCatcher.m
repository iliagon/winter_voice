#import "ObjCExceptionCatcher.h"

NSErrorDomain const WVObjCExceptionErrorDomain = @"WVObjCExceptionErrorDomain";

@implementation ObjCExceptionCatcher

+ (BOOL)runBlock:(NS_NOESCAPE void (^)(void))block
           error:(NSError * _Nullable * _Nullable)error {
    @try {
        block();
        return YES;
    } @catch (NSException *exception) {
        if (error) {
            NSMutableDictionary *info = [NSMutableDictionary dictionary];
            info[NSLocalizedDescriptionKey] = exception.reason ?: exception.name;
            info[@"WVExceptionName"] = exception.name;
            *error = [NSError errorWithDomain:WVObjCExceptionErrorDomain code:0 userInfo:info];
        }
        return NO;
    }
}

@end
