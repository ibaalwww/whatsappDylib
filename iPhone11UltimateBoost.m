#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <malloc/malloc.h>
#import <pthread.h>

static void (*orig_setAnimationDuration)(id, SEL, NSTimeInterval);
static NSTimeInterval (*orig_animationDuration)(id, SEL);
static instancetype (*orig_scrollInitWithFrame)(id, SEL, CGRect);
static instancetype (*orig_scrollInitWithCoder)(id, SEL, NSCoder *);

// 1. Pangkas durasi animasi UIView standar agar navigasi & keyboard instan
static void hook_setAnimationDuration(id self, SEL _cmd, NSTimeInterval duration) {
    if (duration > 0.05 && duration < 1.2) {
        duration = duration * 0.45;
    }
    orig_setAnimationDuration(self, _cmd, duration);
}

static NSTimeInterval hook_animationDuration(id self, SEL _cmd) {
    NSTimeInterval d = orig_animationDuration(self, _cmd);
    return (d > 0.05 && d < 1.2) ? (d * 0.45) : d;
}

// 2. Hilangkan jeda sentuhan jari pada semua UIScrollView / UITableView / UICollectionView
static void optimizeScrollView(UIScrollView *scrollView) {
    scrollView.delaysContentTouches = NO;
    scrollView.canCancelContentTouches = YES;
    scrollView.decelerationRate = UIScrollViewDecelerationRateFast;
}

static instancetype hook_scrollInitWithFrame(id self, SEL _cmd, CGRect frame) {
    UIScrollView *sv = orig_scrollInitWithFrame(self, _cmd, frame);
    if (sv) optimizeScrollView(sv);
    return sv;
}

static instancetype hook_scrollInitWithCoder(id self, SEL _cmd, NSCoder *coder) {
    UIScrollView *sv = orig_scrollInitWithCoder(self, _cmd, coder);
    if (sv) optimizeScrollView(sv);
    return sv;
}

// 3. Kuras memori RAM menganggur ke sistem iOS agar tidak kena force-close di RAM 4GB
static void deepMemoryRelief(void) {
    NSURLCache *sharedCache = [NSURLCache sharedURLCache];
    [sharedCache setMemoryCapacity:0];
    [sharedCache setMemoryCapacity:6 * 1024 * 1024];
    malloc_zone_pressure_relief(NULL, 0);
}

// 4. Bersihkan Library/Caches & tmp dengan aman jika > 250 MB (aman untuk database chat & sesi Watusi)
static void cleanSafeLibraryCacheIfNeeded(void) {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *cacheDir = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject];
        NSString *tmpDir = NSTemporaryDirectory();
        NSArray *targetDirs = @[cacheDir ?: @"", tmpDir ?: @""];

        unsigned long long totalSize = 0;
        for (NSString *dir in targetDirs) {
            if (dir.length == 0) continue;
            NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:dir];
            NSString *file;
            while ((file = [enumerator nextObject])) {
                NSDictionary *attrs = [fm attributesOfItemAtPath:[dir stringByAppendingPathComponent:file] error:nil];
                totalSize += [attrs fileSize];
            }
        }

        // Jalankan pembersihan hanya jika total cache menumpuk lebih dari 250 MB
        if (totalSize > 250ULL * 1024ULL * 1024ULL) {
            for (NSString *dir in targetDirs) {
                if (dir.length == 0) continue;
                NSArray *contents = [fm contentsOfDirectoryAtPath:dir error:nil];
                for (NSString *item in contents) {
                    // Lewati folder penting jika ada di dalam Caches
                    if ([item containsString:@"WebKit"] || [item containsString:@"Snapshots"]) {
                        continue;
                    }
                    [fm removeItemAtPath:[dir stringByAppendingPathComponent:item] error:nil];
                }
            }
        }
    });
}

static void boostAllWindows(void) {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    [CATransaction setAnimationDuration:0.12];

    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            for (UIWindow *window in windowScene.windows) {
                window.layer.speed = 2.2f;
                window.layer.drawsAsynchronously = YES;
                window.layer.shouldRasterize = NO;
            }
        }
    }
}

__attribute__((constructor))
static void initUltimateBoost(void) {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

    // Hook UIView animation duration
    Method mSetDur = class_getClassMethod([UIView class], @selector(setAnimationDuration:));
    Method mGetDur = class_getClassMethod([UIView class], @selector(animationDuration));
    if (mSetDur && mGetDur) {
        orig_setAnimationDuration = (void (*)(id, SEL, NSTimeInterval))method_getImplementation(mSetDur);
        orig_animationDuration = (NSTimeInterval (*)(id, SEL))method_getImplementation(mGetDur);
        method_setImplementation(mSetDur, (IMP)hook_setAnimationDuration);
        method_setImplementation(mGetDur, (IMP)hook_animationDuration);
    }

    // Hook UIScrollView touch delay
    Class svCls = [UIScrollView class];
    Method mSvFrame = class_getInstanceMethod(svCls, @selector(initWithFrame:));
    Method mSvCoder = class_getInstanceMethod(svCls, @selector(initWithCoder:));
    if (mSvFrame) {
        orig_scrollInitWithFrame = (instancetype (*)(id, SEL, CGRect))method_getImplementation(mSvFrame);
        method_setImplementation(mSvFrame, (IMP)hook_scrollInitWithFrame);
    }
    if (mSvCoder) {
        orig_scrollInitWithCoder = (instancetype (*)(id, SEL, NSCoder *))method_getImplementation(mSvCoder);
        method_setImplementation(mSvCoder, (IMP)hook_scrollInitWithCoder);
    }

    NSURLCache *sharedCache = [NSURLCache sharedURLCache];
    [sharedCache setMemoryCapacity:6 * 1024 * 1024];
    [sharedCache setDiskCapacity:30 * 1024 * 1024];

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

    [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        deepMemoryRelief();
    }];

    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        deepMemoryRelief();
        cleanSafeLibraryCacheIfNeeded();
    }];
}
