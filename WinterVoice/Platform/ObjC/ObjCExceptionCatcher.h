#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// The error domain for an Objective-C exception caught by
/// `ObjCExceptionCatcher`; `localizedDescription` carries its reason.
FOUNDATION_EXPORT NSErrorDomain const WVObjCExceptionErrorDomain;

/// Swift cannot catch an `NSException`. One raised inside a Swift async job
/// unwinds past the job's frame without restoring the concurrency runtime's
/// executor tracking, so the next `@MainActor` isolation check reads a dead
/// stack frame and crashes. AppKit swallows the exception itself, so the
/// crash lands later, somewhere unrelated, such as a SwiftUI body.
/// Wrap Objective-C APIs documented to raise (AVAudioEngine taps and
/// format checks) in `run` so the exception becomes a thrown Swift error.
@interface ObjCExceptionCatcher : NSObject

+ (BOOL)runBlock:(NS_NOESCAPE void (^)(void))block
           error:(NSError * _Nullable * _Nullable)error NS_SWIFT_NAME(run(_:));

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
