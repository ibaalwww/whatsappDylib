#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <malloc/malloc.h>
#import <pthread.h>

static void (*orig_setAnimationDuration)(id, SEL, NSTimeInterval);
static NSTimeInterval (*orig_animationDuration)(id, SEL);
static id (*orig_scrollInitWithFrame)(id, SEL, CGRect);
static id (*orig_scrollInitWithCoder)(id, SEL, NSCoder *);
static void (*orig_setDecelerationRate)(id, SEL, UIScrollViewDecelerationRate);
static BOOL isCleaningCache = NO;
static NSTimeInterval lastCacheCleanTimestamp = 0;

static BOOL isBatteryHealthy(void) {
    UIDevice *device = [UIDevice currentDevice];
    if (!device.batteryMonitoringEnabled) {
        device.batteryMonitoringEnabled = YES;
    }
    if ([NSProcessInfo processInfo].isLowPowerModeEnabled) {
        return NO;
    }
    float level = device.batteryLevel;
    if (level >= 0.0f && level <= 0.20f) {
        return NO;
    }
    return YES;
}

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

static void hook_setDecelerationRate(id self, SEL _cmd, UIScrollViewDecelerationRate rate) {
    if (orig_setDecelerationRate) {
        orig_setDecelerationRate(self, _cmd, 0.999);
    }
}

static void optimizeScrollView(UIScrollView *scrollView) {
    scrollView.delaysContentTouches = NO;
    scrollView.canCancelContentTouches = YES;
    if (orig_setDecelerationRate) {
        orig_setDecelerationRate(scrollView, @selector(setDecelerationRate:), 0.999);
    } else {
        scrollView.decelerationRate = 0.999;
    }
}

static id hook_scrollInitWithFrame(id self, SEL _cmd, CGRect frame) {
    UIScrollView *sv = orig_scrollInitWithFrame(self, _cmd, frame);
    if (sv) optimizeScrollView(sv);
    return sv;
}

static id hook_scrollInitWithCoder(id self, SEL _cmd, NSCoder *coder) {
    UIScrollView *sv = orig_scrollInitWithCoder(self, _cmd, coder);
    if (sv) optimizeScrollView(sv);
    return sv;
}

static void deepMemoryRelief(void) {
    NSURLCache *sharedCache = [NSURLCache sharedURLCache];
    [sharedCache setMemoryCapacity:0];
    [sharedCache setMemoryCapacity:10 * 1024 * 1024];
    malloc_zone_pressure_relief(NULL, 0);
}

static BOOL isProtectedItem(NSString *name) {
    NSString *lower = name.lowercaseString;
    if ([lower containsString:@"webkit"] ||
        [lower containsString:@"snapshots"] ||
        [lower containsString:@"preferences"] ||
        [lower containsString:@"keychain"] ||
        [lower containsString:@"cookies"] ||
        [lower containsString:@"login"] ||
        [lower containsString:@"session"] ||
        [lower containsString:@"passport"] ||
        [lower containsString:@"account"] ||
        [lower containsString:@"auth"] ||
        [lower containsString:@"draft"] ||
        [lower hasSuffix:@".sqlite"] ||
        [lower hasSuffix:@".sqlite-wal"] ||
        [lower hasSuffix:@".sqlite-shm"] ||
        [lower hasSuffix:@".db"] ||
        [lower hasSuffix:@".realm"] ||
        [lower hasSuffix:@".plist"]) {
        return YES;
    }
    return NO;
}

static void purgeFilesRecursively(NSFileManager *fm, NSString *rootDir) {
    if (rootDir.length == 0) return;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:rootDir isDirectory:&isDir] || !isDir) return;

    NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:rootDir];
    NSMutableArray *allPaths = [NSMutableArray array];
    NSString *relPath;
    while ((relPath = [enumerator nextObject])) {
        if (isProtectedItem(relPath)) {
            [enumerator skipDescendants];
            continue;
        }
        [allPaths addObject:[rootDir stringByAppendingPathComponent:relPath]];
    }

    for (NSString *fullPath in [allPaths reverseObjectEnumerator]) {
        [fm removeItemAtPath:fullPath error:nil];
    }
}

static unsigned long long computeDirectorySize(NSFileManager *fm, NSString *dir) {
    if (dir.length == 0) return 0;
    unsigned long long total = 0;
    NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:dir];
    NSString *file;
    while ((file = [enumerator nextObject])) {
        if (isProtectedItem(file)) {
            [enumerator skipDescendants];
            continue;
        }
        NSDictionary *attrs = [fm attributesOfItemAtPath:[dir stringByAppendingPathComponent:file] error:nil];
        if ([attrs[NSFileType] isEqualToString:NSFileTypeRegular]) {
            total += [attrs fileSize];
        }
    }
    return total;
}

static void cleanSafeLibraryCacheIfNeeded(void) {
    if (isCleaningCache || !isBatteryHealthy()) return;

    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - lastCacheCleanTimestamp < 1800.0) return;

    isCleaningCache = YES;
    lastCacheCleanTimestamp = now;

    UIApplication *app = [UIApplication sharedApplication];
    __block UIBackgroundTaskIdentifier cleanTask = UIBackgroundTaskInvalid;
    cleanTask = [app beginBackgroundTaskWithName:@"UltimateCacheClean" expirationHandler:^{
        if (cleanTask != UIBackgroundTaskInvalid) {
            [app endBackgroundTask:cleanTask];
            cleanTask = UIBackgroundTaskInvalid;
        }
        isCleaningCache = NO;
    }];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
        @autoreleasepool {
            NSFileManager *fm = [NSFileManager defaultManager];
            NSString *homeDir = NSHomeDirectory();
            NSString *cacheDir = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject];
            NSString *tmpDir = NSTemporaryDirectory();
            NSString *appSupportDir = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];

            NSMutableArray *targetDirs = [NSMutableArray array];
            if (cacheDir.length > 0) [targetDirs addObject:cacheDir];
            if (tmpDir.length > 0) [targetDirs addObject:tmpDir];
            if (homeDir.length > 0) {
                [targetDirs addObject:[homeDir stringByAppendingPathComponent:@"Library/SplashBoard"]];
                [targetDirs addObject:[homeDir stringByAppendingPathComponent:@"Library/Logs"]];
            }

            if (appSupportDir.length > 0) {
                NSArray *appSupItems = [fm contentsOfDirectoryAtPath:appSupportDir error:nil];
                for (NSString *sub in appSupItems) {
                    NSString *lower = sub.lowercaseString;
                    if ([lower containsString:@"cache"] ||
                        [lower containsString:@"tmp"] ||
                        [lower containsString:@"temp"] ||
                        [lower containsString:@"log"] ||
                        [lower containsString:@"crash"] ||
                        [lower containsString:@"sticker"] ||
                        [lower containsString:@"gif"] ||
                        [lower containsString:@"thumb"]) {
                        [targetDirs addObject:[appSupportDir stringByAppendingPathComponent:sub]];
                    }
                }
            }

            unsigned long long totalSize = 0;
            for (NSString *dir in targetDirs) {
                totalSize += computeDirectorySize(fm, dir);
            }

            if (totalSize > 350ULL * 1024ULL * 1024ULL) {
                for (NSString *dir in targetDirs) {
                    purgeFilesRecursively(fm, dir);
                }
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            if (cleanTask != UIBackgroundTaskInvalid) {
                [app endBackgroundTask:cleanTask];
                cleanTask = UIBackgroundTaskInvalid;
            }
            isCleaningCache = NO;
        });
    });
}

static void boostAllWindows(void) {
    if (isBatteryHealthy()) {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    } else {
        pthread_set_qos_class_self_np(QOS_CLASS_DEFAULT, 0);
    }
    [CATransaction setAnimationDuration:0.12];

    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            for (UIWindow *window in windowScene.windows) {
                window.layer.shouldRasterize = NO;
            }
        }
    }
}

__attribute__((constructor))
static void initUltimateBoost(void) {
    [UIDevice currentDevice].batteryMonitoringEnabled = YES;
    if (isBatteryHealthy()) {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    }

    Method mSetDur = class_getClassMethod([UIView class], @selector(setAnimationDuration:));
    Method mGetDur = class_getClassMethod([UIView class], @selector(animationDuration));
    if (mSetDur && mGetDur) {
        orig_setAnimationDuration = (void (*)(id, SEL, NSTimeInterval))method_getImplementation(mSetDur);
        orig_animationDuration = (NSTimeInterval (*)(id, SEL))method_getImplementation(mGetDur);
        method_setImplementation(mSetDur, (IMP)hook_setAnimationDuration);
        method_setImplementation(mGetDur, (IMP)hook_animationDuration);
    }

    Class svCls = [UIScrollView class];
    Method mSvFrame = class_getInstanceMethod(svCls, @selector(initWithFrame:));
    Method mSvCoder = class_getInstanceMethod(svCls, @selector(initWithCoder:));
    Method mSvDecel = class_getInstanceMethod(svCls, @selector(setDecelerationRate:));
    if (mSvDecel) {
        orig_setDecelerationRate = (void (*)(id, SEL, UIScrollViewDecelerationRate))method_getImplementation(mSvDecel);
        method_setImplementation(mSvDecel, (IMP)hook_setDecelerationRate);
    }
    if (mSvFrame) {
        orig_scrollInitWithFrame = (id (*)(id, SEL, CGRect))method_getImplementation(mSvFrame);
        method_setImplementation(mSvFrame, (IMP)hook_scrollInitWithFrame);
    }
    if (mSvCoder) {
        orig_scrollInitWithCoder = (id (*)(id, SEL, NSCoder *))method_getImplementation(mSvCoder);
        method_setImplementation(mSvCoder, (IMP)hook_scrollInitWithCoder);
    }

    NSURLCache *sharedCache = [NSURLCache sharedURLCache];
    [sharedCache setMemoryCapacity:10 * 1024 * 1024];
    [sharedCache setDiskCapacity:45 * 1024 * 1024];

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
        pthread_set_qos_class_self_np(QOS_CLASS_BACKGROUND, 0);
        // Lepas heap RAM menganggur ke sistem iOS agar tidak kena Jetsam kill (reload sendiri)
        malloc_zone_pressure_relief(NULL, 0);
        cleanSafeLibraryCacheIfNeeded();
    }];
}
