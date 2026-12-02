#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

static NSURLSessionDataTask * (*orig_dataTaskWithRequest)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *));

static BOOL isBlockedAnalyticsURL(NSURL *url) {
    NSString *host = url.host.lowercaseString;
    NSString *path = url.path.lowercaseString;
    if (!host) return NO;

    if ([host containsString:@"log-va."] ||
        [host containsString:@"log."] ||
        [host containsString:@"mon."] ||
        [host containsString:@"mcs."] ||
        [host containsString:@"analytics"] ||
        [path containsString:@"/service/2/app_log/"] ||
        [path containsString:@"/monitor/collect/"]) {
        return YES;
    }
    return NO;
}

static NSURLSessionDataTask * hook_dataTaskWithRequest(id self, SEL _cmd, NSURLRequest *request, void (^completionHandler)(NSData *, NSURLResponse *, NSError *)) {
    if (request.URL && isBlockedAnalyticsURL(request.URL)) {
        NSURLRequest *emptyReq = [NSURLRequest requestWithURL:[NSURL URLWithString:@"about:blank"]];
        return orig_dataTaskWithRequest(self, _cmd, emptyReq, completionHandler);
    }
    return orig_dataTaskWithRequest(self, _cmd, request, completionHandler);
}

static void flushMemoryOnly(void) {
    NSURLCache *sharedCache = [NSURLCache sharedURLCache];
    [sharedCache setMemoryCapacity:0];
    [sharedCache setMemoryCapacity:6 * 1024 * 1024];
}

// Sapu folder Caches & tmp otomatis jika total ukurannya tembus 500 MB
static void purgeDiskCacheIfOversized(void) {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *cacheDir = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject];
        NSString *tmpDir = NSTemporaryDirectory();
        NSArray *dirs = @[cacheDir ?: @"", tmpDir ?: @""];

        unsigned long long totalSize = 0;
        for (NSString *dir in dirs) {
            NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:dir];
            NSString *file;
            while ((file = [enumerator nextObject])) {
                NSDictionary *attrs = [fm attributesOfItemAtPath:[dir stringByAppendingPathComponent:file] error:nil];
                totalSize += [attrs fileSize];
            }
        }

        if (totalSize > 500ULL * 1024ULL * 1024ULL) {
            for (NSString *dir in dirs) {
                NSArray *contents = [fm contentsOfDirectoryAtPath:dir error:nil];
                for (NSString *item in contents) {
                    [fm removeItemAtPath:[dir stringByAppendingPathComponent:item] error:nil];
                }
            }
        }
    });
}

static void applyInitialOptimization(void) {
    NSURLCache *sharedCache = [NSURLCache sharedURLCache];
    [sharedCache setMemoryCapacity:6 * 1024 * 1024];
    [sharedCache setDiskCapacity:35 * 1024 * 1024];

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
static void initTikTokUltraBoost(void) {
    // 1. Langsung pasang hook & batasi cache di detik ke-0 (sebelum UI muncul)
    Class sessionCls = [NSURLSession class];
    Method mData = class_getInstanceMethod(sessionCls, @selector(dataTaskWithRequest:completionHandler:));
    if (mData) {
        orig_dataTaskWithRequest = (NSURLSessionDataTask * (*)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *)))method_getImplementation(mData);
        method_setImplementation(mData, (IMP)hook_dataTaskWithRequest);
    }

    NSURLCache *sharedCache = [NSURLCache sharedURLCache];
    [sharedCache setMemoryCapacity:6 * 1024 * 1024];
    [sharedCache setDiskCapacity:35 * 1024 * 1024];

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];

    // 2. Muluskan transisi saat jendela pertama kali muncul (mencegah patah-patah cold launch)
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
        purgeDiskCacheIfOversized();
    }];

    [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        flushMemoryOnly();
    }];

    // 3. Pengecekan berkala tiap 60 detik saat aktif scroll & bersihkan jika cache > 500 MB
    [NSTimer scheduledTimerWithTimeInterval:60.0 repeats:YES block:^(NSTimer * _Nonnull timer) {
        if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive) {
            flushMemoryOnly();
            purgeDiskCacheIfOversized();
        }
    }];
}
