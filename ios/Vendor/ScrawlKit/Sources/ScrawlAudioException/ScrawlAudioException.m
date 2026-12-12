#import "ScrawlAudioException.h"

BOOL ScrawlAudioTry(NS_NOESCAPE void (^operation)(void)) {
  @try {
    operation();
    return YES;
  } @catch (NSException *exception) {
    return NO;
  }
}
