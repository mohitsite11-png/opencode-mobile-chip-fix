// The sync marker scripts/lab-compare.sh and scripts/record-moment.sh inject
// into the app under test (DYLD_INSERT_LIBRARIES, simulator only), so any
// build, old or new, shows the same marker and honours render-time slow motion
// without requiring new app code. The UI test drives it with Darwin
// notifications (`markSyncPoint()`, `markMoment()`, `setLabTimeScale()` in
// OpenCodeUITests/LabCompare.swift):
//
//   ai.opencode.lab-sync.arm     arm; the next touch-down the app receives flashes
//                                magenta in the same run loop turn, then posts
//                                ai.opencode.lab-sync.armed so the test knows
//   ai.opencode.lab-sync.now     flash magenta now (starts a segment / moment)
//   ai.opencode.lab-sync.end     flash green now: the end of the comparison / moment
//   ai.opencode.lab-sync.speed   set render-time animation speed from notify_get_state
//                                (scale * 10000, e.g. 2500 -> 0.25x), then posts
//                                ai.opencode.lab-sync.speed.applied
//
// A flash is a small rectangle in the status bar, between the clock and the
// Dynamic Island (which recordings paint black), for 0.1 s: a CALayer on the
// key window, so accessibility and the view hierarchy never see it. While
// recording a moment, a 2x2 grayscale vsync heartbeat inside the same cover
// region keeps Simulator's IOSurface dirty on every 60 Hz tick so simctl
// recordVideo never drops into sparse VFR during subtle fades.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import <notify.h>
#import <objc/runtime.h>

static BOOL armed;
static IMP originalSendEvent;
static CADisplayLink *heartbeatLink;
static CALayer *heartbeatLayer;
static CALayer *activeFlashLayer;
static int flashRemainingTicks;
static CFTimeInterval flashMinEndTime;
static CFTimeInterval wakeUntilTime;
static BOOL heartbeatPhase;
static double activeSpeed = 1.0;

typedef double (*LabSetTimeScaleC)(double);
typedef void **(*SwiftSharedAddressor)(void);
typedef __attribute__((swiftcall)) double (*SwiftSetScaleFn)(
    double requested, double mediaTime, double refTime, BOOL bypassAccessCheck,
    __attribute__((swift_context)) void *selfRef);

static UIWindow *keyWindow(void) {
  UIWindow *fallback = nil;
  BOOL highContrast = [NSUserDefaults.standardUserDefaults boolForKey:@"lab-increase-contrast"];
  for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
    if (![scene isKindOfClass:UIWindowScene.class]) continue;
    for (UIWindow *window in ((UIWindowScene *)scene).windows) {
      if (highContrast) window.traitOverrides.accessibilityContrast = UIAccessibilityContrastHigh;
      if (window.isKeyWindow) return window;
      if (!fallback && !window.hidden) fallback = window;
    }
  }
  return fallback;
}

static void applyLayerSpeedToWindow(UIWindow *window, double scale, CFTimeInterval mediaTime) {
  if (!window) return;
  CALayer *layer = window.layer;
  float target = (float)scale;
  if (fabsf(layer.speed - target) <= 1e-5f) return;
  CFTimeInterval localNow = [layer convertTime:mediaTime fromLayer:nil];
  layer.timeOffset = localNow;
  layer.beginTime = mediaTime;
  layer.speed = target;
}

static void applyTimeScale(double scale) {
  if (!(scale > 0.0 && scale <= 2.0)) scale = 1.0;
  activeSpeed = scale;
  LabSetTimeScaleC cfn = (LabSetTimeScaleC)dlsym(RTLD_DEFAULT, "opencode_lab_set_time_scale");
  if (cfn) {
    cfn(scale);
  } else {
    SwiftSharedAddressor sharedAddr = (SwiftSharedAddressor)dlsym(
        RTLD_DEFAULT, "$s8OpenCode18AnimationTimeScaleC6sharedACvau");
    SwiftSetScaleFn setScale = (SwiftSetScaleFn)dlsym(
        RTLD_DEFAULT, "$s8OpenCode18AnimationTimeScaleC03setE0_05mediaD003refD017bypassAccessCheckS2d_S2dSbtF");
    if (sharedAddr && setScale) {
      void **ptr = sharedAddr();
      if (ptr && *ptr) {
        setScale(scale, CACurrentMediaTime(), [NSDate timeIntervalSinceReferenceDate], YES, *ptr);
      }
    }
  }
  CFTimeInterval now = CACurrentMediaTime();
  for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
    if (![scene isKindOfClass:UIWindowScene.class]) continue;
    for (UIWindow *window in ((UIWindowScene *)scene).windows) {
      applyLayerSpeedToWindow(window, scale, now);
    }
  }
}

@interface OpenCodeLabVsyncHeartbeat : NSObject
@end

@implementation OpenCodeLabVsyncHeartbeat
+ (void)tick:(CADisplayLink *)link {
  UIWindow *window = keyWindow();
  if (!window) return;
  if (fabs(activeSpeed - 1.0) > 1e-5 && fabsf(window.layer.speed - (float)activeSpeed) > 1e-5f) {
    applyLayerSpeedToWindow(window, activeSpeed, CACurrentMediaTime());
  }
  CGSize size = window.bounds.size;
  if (!heartbeatLayer) {
    heartbeatLayer = [CALayer layer];
    heartbeatLayer.zPosition = FLT_MAX - 10;
  }
  if (heartbeatLayer.superlayer != window.layer) {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [window.layer addSublayer:heartbeatLayer];
    [CATransaction commit];
  }
  heartbeatPhase = !heartbeatPhase;
  CFTimeInterval now = CACurrentMediaTime();
  BOOL inWakeWindow = !activeFlashLayer && wakeUntilTime > 0 && now < wakeUntilTime;
  CGFloat gray = inWakeWindow
      ? (heartbeatPhase ? (4.0 / 255.0) : (32.0 / 255.0))
      : (heartbeatPhase ? (6.0 / 255.0) : (9.0 / 255.0));
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  heartbeatLayer.frame = inWakeWindow
      ? CGRectMake(size.width * 0.26, size.height * 0.016, size.width * 0.07, size.height * 0.016)
      : CGRectMake(size.width * 0.255, size.height * 0.018, 2.0, 2.0);
  heartbeatLayer.backgroundColor = [UIColor colorWithWhite:gray alpha:1.0].CGColor;
  if (activeFlashLayer) {
    if (activeFlashLayer.superlayer != window.layer) {
      [window.layer addSublayer:activeFlashLayer];
    }
    if (flashRemainingTicks > 0) flashRemainingTicks--;
    if (flashRemainingTicks <= 0 && now >= flashMinEndTime) {
      [activeFlashLayer removeFromSuperlayer];
      activeFlashLayer = nil;
    }
  }
  [CATransaction commit];
}
@end

static void startHeartbeatIfNeeded(void) {
  if (heartbeatLink) return;
  heartbeatLink = [CADisplayLink displayLinkWithTarget:OpenCodeLabVsyncHeartbeat.class selector:@selector(tick:)];
  if (@available(iOS 15.0, *)) {
    heartbeatLink.preferredFrameRateRange = CAFrameRateRangeMake(60, 60, 60);
  }
  [heartbeatLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

// Keep in step with MARKER_PROBE and MARKER_COVER in scripts/lab-compare.sh.
static void flashWithDuration(UIColor *color, int minTicks, double minSeconds) {
  startHeartbeatIfNeeded();
  UIWindow *window = keyWindow();
  if (!window) return;
  CGSize size = window.bounds.size;
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  if (!activeFlashLayer) {
    activeFlashLayer = [CALayer layer];
    activeFlashLayer.zPosition = FLT_MAX;
  }
  activeFlashLayer.frame = CGRectMake(size.width * 0.26, size.height * 0.016, size.width * 0.07, size.height * 0.016);
  activeFlashLayer.backgroundColor = color.CGColor;
  if (activeFlashLayer.superlayer != window.layer) {
    [window.layer addSublayer:activeFlashLayer];
  }
  flashRemainingTicks = minTicks;
  flashMinEndTime = CACurrentMediaTime() + minSeconds;
  wakeUntilTime = 0;
  [CATransaction commit];
}

static void flash(UIColor *color) {
  flashWithDuration(color, 6, 0.12);
}

// Test-only input scheduling for the keyboard-up Call Tray close matrix. This
// dylib is injected by lab-compare, never linked into the app. Invoke the real
// scrim's accessibility action, or focus the real text view, during the spring.
static int drawerAction = 0;
static UIView *drawerTarget(UIView *view, BOOL keyboard) {
  if (keyboard && [view isKindOfClass:UITextView.class] &&
      [view.accessibilityLabel isEqualToString:@"Message"]) return view;
  if (!keyboard && [view.accessibilityLabel isEqualToString:@"Close session list"]) return view;
  for (UIView *child in view.subviews) {
    UIView *found = drawerTarget(child, keyboard);
    if (found) return found;
  }
  return nil;
}

static void sendEvent(UIApplication *self, SEL _cmd, UIEvent *event) {
  if (armed && event.type == UIEventTypeTouches) {
    for (UITouch *touch in event.allTouches) {
      if (touch.phase == UITouchPhaseBegan) {
        armed = NO;
        flash(UIColor.magentaColor);
        break;
      }
    }
  }
  ((void (*)(UIApplication *, SEL, UIEvent *))originalSendEvent)(self, _cmd, event);
  if (drawerAction && event.type == UIEventTypeTouches) {
    for (UITouch *touch in event.allTouches) {
      if (touch.phase != UITouchPhaseEnded) continue;
      int action = drawerAction;
      drawerAction = 0;
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIView *target = drawerTarget(keyWindow(), action == 2);
        BOOL success = action == 2 ? [target becomeFirstResponder] : [target accessibilityActivate];
        NSLog(@"[lab-drawer-return] action=%d found=%d success=%d", action, target != nil, success);
      });
      break;
    }
  }
}

__attribute__((constructor)) static void install(void) {
  Method method = class_getInstanceMethod(UIApplication.class, @selector(sendEvent:));
  originalSendEvent = method_setImplementation(method, (IMP)sendEvent);
  int armToken = 0, nowToken = 0, endToken = 0, speedToken = 0;
  if ([NSProcessInfo.processInfo.environment[@"OPENCODE_LAB_DRAWER_KEYBOARD_MATRIX"] isEqualToString:@"1"]) {
    int interruptToken = 0, keyboardToken = 0;
    notify_register_dispatch("ai.opencode.lab-sync.drawer-interrupt", &interruptToken, dispatch_get_main_queue(), ^(int _) { drawerAction = 1; });
    notify_register_dispatch("ai.opencode.lab-sync.drawer-keyboard", &keyboardToken, dispatch_get_main_queue(), ^(int _) { drawerAction = 2; });
  }
  notify_register_dispatch("ai.opencode.lab-sync.arm", &armToken, dispatch_get_main_queue(), ^(int _) {
    startHeartbeatIfNeeded();
    wakeUntilTime = CACurrentMediaTime() + 0.65;
    armed = YES;
    notify_post("ai.opencode.lab-sync.armed");
  });
  notify_register_dispatch("ai.opencode.lab-sync.now", &nowToken, dispatch_get_main_queue(), ^(int _) {
    // The mark is spent: the touch that follows mustn't flash a second one.
    armed = NO;
    flash(UIColor.magentaColor);
  });
  notify_register_dispatch("ai.opencode.lab-sync.end", &endToken, dispatch_get_main_queue(), ^(int _) {
    flashWithDuration(UIColor.greenColor, 15, 0.25);
  });
  notify_register_dispatch("ai.opencode.lab-sync.speed", &speedToken, dispatch_get_main_queue(), ^(int t) {
    uint64_t raw = 0;
    notify_get_state(t, &raw);
    double scale = raw > 0 ? ((double)raw / 10000.0) : 1.0;
    startHeartbeatIfNeeded();
    applyTimeScale(scale);
    notify_post("ai.opencode.lab-sync.speed.applied");
  });
  NSString *envScale = NSProcessInfo.processInfo.environment[@"OPENCODE_LAB_TIME_SCALE"];
  if (envScale.length > 0 && envScale.doubleValue > 0) {
    activeSpeed = envScale.doubleValue;
  }
  [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
                                                  object:nil
                                                   queue:NSOperationQueue.mainQueue
                                              usingBlock:^(NSNotification *note) {
    if (fabs(activeSpeed - 1.0) > 1e-5) {
      applyTimeScale(activeSpeed);
    }
    if ([NSProcessInfo.processInfo.environment[@"OPENCODE_LAB_VSYNC_HEARTBEAT"] isEqualToString:@"1"]) {
      startHeartbeatIfNeeded();
    }
  }];
}
