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
    // Kosongkan RAM saja tanpa menghapus disk cache agar tidak download ulang thumbnail terus-menerus
    [sharedCache setMemoryCapacity:0];
    [sharedCache setMemoryCapacity:6 * 1024 * 1024]; // Setel ulang batas RAM maksimal 6 MB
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
    Class sessionCls = [NSURLSession class];
    Method mData = class_getInstanceMethod(sessionCls, @selector(dataTaskWithRequest:completionHandler:));
    if (mData) {
        orig_dataTaskWithRequest = (NSURLSessionDataTask * (*)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *)))method_getImplementation(mData);
        method_setImplementation(mData, (IMP)hook_dataTaskWithRequest);
    }

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];

    [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        applyInitialOptimization();
    }];

    [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        flushMemoryOnly();
    }];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        applyInitialOptimization();
        [NSTimer scheduledTimerWithTimeInterval:60.0 repeats:YES block:^(NSTimer * _Nonnull timer) {
            if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive) {
                flushMemoryOnly();
            }
        }];
    });
}
