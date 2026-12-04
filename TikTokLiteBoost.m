#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <malloc/malloc.h>
#import <pthread.h>

static BOOL isPurgingTikTok = NO;
static NSTimeInterval lastTikTokCleanTimestamp = 0;

static BOOL isBatterySafe(void) {
    UIDevice *device = [UIDevice currentDevice];
    if (!device.batteryMonitoringEnabled) {
        device.batteryMonitoringEnabled = YES;
    }
    if ([NSProcessInfo processInfo].isLowPowerModeEnabled) {
        return NO;
    }
    float level = device.batteryLevel;
    if (level >= 0.0f && level <= 0.15f) {
        return NO;
    }
    return YES;
}

static void flushMemoryOnly(void) {
    NSURLCache *sharedCache = [NSURLCache sharedURLCache];
    [sharedCache removeAllCachedResponses];
    [sharedCache setMemoryCapacity:0];
    [sharedCache setMemoryCapacity:6 * 1024 * 1024];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        malloc_zone_pressure_relief(NULL, 0);
    });
}

static BOOL isProtectedAccountOrDraft(NSString *name) {
    NSString *lower = name.lowercaseString;
    if ([lower containsString:@"draft"] ||
        [lower containsString:@"publish"] ||
        [lower containsString:@"outbox"] ||
        [lower containsString:@"aweme_user"] ||
        [lower containsString:@"user_info"] ||
        [lower containsString:@"login"] ||
        [lower containsString:@"session"] ||
        [lower containsString:@"passport"] ||
        [lower containsString:@"account"] ||
        [lower containsString:@"token"] ||
        [lower containsString:@"auth"] ||
        [lower containsString:@"cookies"] ||
        [lower containsString:@"keychain"] ||
        [lower containsString:@"preferences"] ||
        [lower containsString:@"snapshots"] ||
        [lower hasSuffix:@".plist"]) {
        return YES;
    }
    return NO;
}

static void purgeDirectoryDeeply(NSFileManager *fm, NSString *rootDir, BOOL skipProtection) {
    if (rootDir.length == 0) return;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:rootDir isDirectory:&isDir] || !isDir) return;

    NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:rootDir];
    NSMutableArray *allPaths = [NSMutableArray array];
    NSString *relPath;
    while ((relPath = [enumerator nextObject])) {
        if (!skipProtection && isProtectedAccountOrDraft(relPath)) {
            [enumerator skipDescendants];
            continue;
        }
        [allPaths addObject:[rootDir stringByAppendingPathComponent:relPath]];
    }

    for (NSString *fullPath in [allPaths reverseObjectEnumerator]) {
        [fm removeItemAtPath:fullPath error:nil];
    }
}

static void purgeTikTokDeepCache(BOOL forceNow) {
    if (isPurgingTikTok || !isBatterySafe()) return;

    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (!forceNow && (now - lastTikTokCleanTimestamp < 300.0)) return;

    isPurgingTikTok = YES;
    lastTikTokCleanTimestamp = now;

    UIApplication *app = [UIApplication sharedApplication];
    __block UIBackgroundTaskIdentifier cleanTask = UIBackgroundTaskInvalid;
    cleanTask = [app beginBackgroundTaskWithName:@"TikTokDeepPurge" expirationHandler:^{
        if (cleanTask != UIBackgroundTaskInvalid) {
            [app endBackgroundTask:cleanTask];
            cleanTask = UIBackgroundTaskInvalid;
        }
        isPurgingTikTok = NO;
    }];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
        @autoreleasepool {
            NSFileManager *fm = [NSFileManager defaultManager];
            NSString *homeDir = NSHomeDirectory();
            NSString *cacheDir = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject];
            NSString *tmpDir = NSTemporaryDirectory();
            NSString *docsDir = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
            NSString *appSupportDir = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];

            // 1. Caches & tmp murni sampah (hapus total termasuk .sqlite cache)
            purgeDirectoryDeeply(fm, cacheDir, YES);
            purgeDirectoryDeeply(fm, tmpDir, YES);

            if (homeDir.length > 0) {
                purgeDirectoryDeeply(fm, [homeDir stringByAppendingPathComponent:@"Library/SplashBoard"], YES);
                purgeDirectoryDeeply(fm, [homeDir stringByAppendingPathComponent:@"Library/Logs"], YES);
                purgeDirectoryDeeply(fm, [homeDir stringByAppendingPathComponent:@"Library/WebKit/WebsiteData"], YES);
            }

            // 2. Documents & Application Support (lindungi sesi akun & draft, sapu bersih sisanya)
            NSArray *roots = @[docsDir ?: @"", appSupportDir ?: @""];
            for (NSString *root in roots) {
                if (root.length == 0) continue;
                NSArray *items = [fm contentsOfDirectoryAtPath:root error:nil];
                for (NSString *item in items) {
                    if (isProtectedAccountOrDraft(item)) continue;
                    NSString *fullPath = [root stringByAppendingPathComponent:item];
                    purgeDirectoryDeeply(fm, fullPath, NO);
                    [fm removeItemAtPath:fullPath error:nil];
                }
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            if (cleanTask != UIBackgroundTaskInvalid) {
                [app endBackgroundTask:cleanTask];
                cleanTask = UIBackgroundTaskInvalid;
            }
            isPurgingTikTok = NO;
        });
    });
}

static void applyInitialOptimization(void) {
    NSURLCache *sharedCache = [NSURLCache sharedURLCache];
    [sharedCache setMemoryCapacity:6 * 1024 * 1024];
    [sharedCache setDiskCapacity:20 * 1024 * 1024];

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
static void initTikTokLiteBoost(void) {
    [UIDevice currentDevice].batteryMonitoringEnabled = YES;
    NSURLCache *sharedCache = [NSURLCache sharedURLCache];
    [sharedCache setMemoryCapacity:6 * 1024 * 1024];
    [sharedCache setDiskCapacity:20 * 1024 * 1024];

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];

    [nc addObserverForName:UIWindowDidBecomeKeyNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        applyInitialOptimization();
    }];

    [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        applyInitialOptimization();
        purgeTikTokDeepCache(NO);
    }];

    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        pthread_set_qos_class_self_np(QOS_CLASS_BACKGROUND, 0);
        flushMemoryOnly();
        purgeTikTokDeepCache(YES);
    }];

    [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        flushMemoryOnly();
    }];
}
