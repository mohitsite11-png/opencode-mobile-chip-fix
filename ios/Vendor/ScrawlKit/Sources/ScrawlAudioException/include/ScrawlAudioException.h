#import <Foundation/Foundation.h>

/// AVFAudio raises NSExceptions for hardware changes as well as NSError failures.
/// Keep exception details inside this boundary; they can include device information.
BOOL ScrawlAudioTry(NS_NOESCAPE void (^ _Nonnull operation)(void));
