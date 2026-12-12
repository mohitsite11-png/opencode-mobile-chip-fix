#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `block` and returns the Objective-C exception it raised, or nil.
/// Swift can't catch an `NSException`; AVFAudio raises them for invalid
/// engine states (a 0 Hz or 0-channel I/O format), which would abort the app.
/// Use it only around a single framework call: Swift frames the exception
/// unwinds through don't run their cleanup.
FOUNDATION_EXPORT NSException *_Nullable OCCatchException(NS_NOESCAPE void (^block)(void));

NS_ASSUME_NONNULL_END
