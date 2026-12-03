#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <malloc/malloc.h>

static void flushMemoryOnly(void) {
    NSURLCache *sharedCache = [NSURLCache sharedURLCache];
    [sharedCache setMemoryCapacity:0];
    [sharedCache setMemoryCapacity:6 * 1024 * 1024];
    malloc_zone_pressure_relief(NULL, 0);
}

// Hapus file satu per satu agar file yang terkunci tidak menggagalkan penghapusan file lain
static void cleanDirectoryContentsSafely(NSFileManager *fm, NSString *dirPath) {
    if (dirPath.length == 0) return;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:dirPath isDirectory:&isDir] || !isDir) return;

    NSArray *items = [fm contentsOfDirectoryAtPath:dirPath error:nil];
    for (NSString *item in items) {
        // Lindungi folder login, keychain, database akun, dan draft video
        NSString *lower = item.lowercaseString;
        if ([lower containsString:@"draft"] ||
            [lower containsString:@"login"] ||
            [lower containsString:@"session"] ||
            [lower containsString:@"passport"] ||
            [lower containsString:@"cookies"] ||
            [lower containsString:@"preferences"] ||
            [lower containsString:@"snapshots"]) {
            continue;
        }

        NSString *fullPath = [dirPath stringByAppendingPathComponent:item];
        [fm removeItemAtPath:fullPath error:nil];
    }
}

static unsigned long long folderSize(NSFileManager *fm, NSString *dirPath) {
    if (dirPath.length == 0) return 0;
    unsigned long long size = 0;
    NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:dirPath];
    NSString *file;
    while ((file = [enumerator nextObject])) {
        NSDictionary *attrs = [fm attributesOfItemAtPath:[dirPath stringByAppendingPathComponent:file] error:nil];
        size += [attrs fileSize];
    }
    return size;
}

static void purgeTikTokVideoCacheIfNeeded(void) {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *homeDir = NSHomeDirectory();
        NSString *cacheDir = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject];
        NSString *tmpDir = NSTemporaryDirectory();
        NSString *docsDir = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        NSString *appSupportDir = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];

        // Daftar folder tempat TikTok menumpuk cache video & feed
        NSArray *targetDirs = @[
            cacheDir ?: @"",
            tmpDir ?: @"",
            [docsDir stringByAppendingPathComponent:@"VideoCache"],
            [docsDir stringByAppendingPathComponent:@"aweme_cache"],
            [docsDir stringByAppendingPathComponent:@"TTVideoCache"],
            [appSupportDir stringByAppendingPathComponent:@"TTVideoCache"],
            [appSupportDir stringByAppendingPathComponent:@"VideoCache"],
            [appSupportDir stringByAppendingPathComponent:@"ByteDance"],
            [homeDir stringByAppendingPathComponent:@"Library/SplashBoard"]
        ];

        unsigned long long totalSize = 0;
        for (NSString *dir in targetDirs) {
            totalSize += folderSize(fm, dir);
        }

        // Bersihkan otomatis begitu tumpukan cache melewati 150 MB
        if (totalSize > 150ULL * 1024ULL * 1024ULL) {
            for (NSString *dir in targetDirs) {
                cleanDirectoryContentsSafely(fm, dir);
            }
        }
    });
}

static void applyInitialOptimization(void) {
    NSURLCache *sharedCache = [NSURLCache sharedURLCache];
    [sharedCache setMemoryCapacity:6 * 1024 * 1024];
    [sharedCache setDiskCapacity:25 * 1024 * 1024];

    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            for (UIWindow *window in windowScene.windows) {
                window.layer.drawsAsynchronously = YES;
                window.layer.shouldRasterize = NO;
            }
        }
    }
}

__attribute__((constructor))
static void initTikTokLiteBoost(void) {
    NSURLCache *sharedCache = [NSURLCache sharedURLCache];
    [sharedCache setMemoryCapacity:6 * 1024 * 1024];
    [sharedCache setDiskCapacity:25 * 1024 * 1024];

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
    }];

    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        flushMemoryOnly();
        purgeTikTokVideoCacheIfNeeded();
    }];

    [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        flushMemoryOnly();
    }];
}
