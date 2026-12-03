#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

static void (*orig_setAnimationDuration)(id, SEL, NSTimeInterval);
static NSTimeInterval (*orig_animationDuration)(id, SEL);

// 1. Pangkas durasi animasi standar UIKit (buka chat, popup, keyboard, pindah tab) menjadi 40% dari aslinya
static void hook_setAnimationDuration(id self, SEL _cmd, NSTimeInterval duration) {
    if (duration > 0.05 && duration < 1.5) {
        duration = duration * 0.40;
    }
    orig_setAnimationDuration(self, _cmd, duration);
}

static NSTimeInterval hook_animationDuration(id self, SEL _cmd) {
    NSTimeInterval d = orig_animationDuration(self, _cmd);
    return (d > 0.05 && d < 1.5) ? (d * 0.40) : d;
}

static void boostAllWindows(void) {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            for (UIWindow *window in windowScene.windows) {
                // Speed 2.4x: sangat responsif tapi transisi scroll tetap mulus
                window.layer.speed = 2.4f;
                window.layer.drawsAsynchronously = YES;
            }
        }
    }
}

__attribute__((constructor))
static void initFastAnimTurbo(void) {
    // Hook durasi animasi UIView klasik agar transisi antar halaman langsung instan
    Class viewMeta = object_getClass([UIView class]);
    Method mSetDur = class_getClassMethod([UIView class], @selector(setAnimationDuration:));
    Method mGetDur = class_getClassMethod([UIView class], @selector(animationDuration));

    if (mSetDur && mGetDur) {
        orig_setAnimationDuration = (void (*)(id, SEL, NSTimeInterval))method_getImplementation(mSetDur);
        orig_animationDuration = (NSTimeInterval (*)(id, SEL))method_getImplementation(mGetDur);
        method_setImplementation(mSetDur, (IMP)hook_setAnimationDuration);
        method_setImplementation(mGetDur, (IMP)hook_animationDuration);
    }

    // Percepat juga kecepatan transaksi CoreAnimation global
    [CATransaction setAnimationDuration:0.12];

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];

    [nc addObserverForName:UIWindowDidBecomeKeyNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        boostAllWindows();
    }];

    [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        boostAllWindows();
    }];
}
