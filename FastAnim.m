#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>

static const float kAnimationSpeedMultiplier = 1.6f; // 1.0 = normal, 1.6 = 60% lebih cepat

static void applySpeedToAllWindows(void) {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            for (UIWindow *window in windowScene.windows) {
                if (window.layer.speed != kAnimationSpeedMultiplier) {
                    window.layer.speed = kAnimationSpeedMultiplier;
                }
            }
        }
    }
}

__attribute__((constructor))
static void initFastAnimation(void) {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];

    // Terapkan otomatis setiap kali window baru aktif atau aplikasi dibuka kembali
    [nc addObserverForName:UIWindowDidBecomeKeyNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        applySpeedToAllWindows();
    }];

    [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        applySpeedToAllWindows();
    }];

    // Cadangan untuk aplikasi berat yang telat merender window utama saat startup
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        applySpeedToAllWindows();
    });
}
