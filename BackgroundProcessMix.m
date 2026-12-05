#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CallKit/CallKit.h>
#import <objc/runtime.h>
#import <mach/mach.h>
#import <pthread.h>
#import <stdlib.h>
#import <string.h>
#import <stdint.h>

typedef NS_ENUM(NSInteger, iBaalBgMode) {
    iBaalBgModeNotifBoost = 0,     // Default: 0 background overhead, APNs push native, fast wake on open
    iBaalBgModePocket3Min = 1,     // Optional: max 3 min lightweight task, zero audio loop
    iBaalBgModeExtended = 2,       // Optional: silent audio + task, auto-stops on TikTok/audio/heat/low battery/calls
    iBaalBgModeOffSleep = 3        // Full off for overnight sleep
};

static volatile iBaalBgMode g_bgMode = iBaalBgModeNotifBoost;
static volatile uint64_t g_cntBgTasks = 0;
static volatile uint64_t g_cntWakeBoosts = 0;
static volatile uint64_t g_cntAutoStops = 0;
static volatile uint64_t g_cntCallYields = 0;
static volatile uint64_t g_cntTrimRuns = 0;
static volatile uint64_t g_freedBytesTotal = 0;
static volatile uint64_t g_ramMB = 0;
static volatile NSInteger g_thermal = 0;
static volatile float g_batteryLevel = -1.0f;

static UIBackgroundTaskIdentifier g_bgTaskId = 0;
static CFTimeInterval g_bgSessionStart = 0.0;
static CFTimeInterval g_lastSweepTime = 0.0;
static CFTimeInterval g_lastAutoTrimTime = 0.0;
static dispatch_source_t g_bgGuardTimer = nil;
static AVAudioPlayer *g_silentPlayer = nil;
static CXCallObserver *g_callObserver = nil;

static void endBgTaskNow(void);
static void cancelGuardTimer(void);
static void stopSilentPlayer(void);

static void cleanAllBackgroundWork(void) {
    cancelGuardTimer();
    stopSilentPlayer();
    endBgTaskNow();
    g_bgSessionStart = 0.0;
}

static BOOL isAnyCallActiveNow(void) {
    if (g_callObserver) {
        for (CXCall *call in g_callObserver.calls) {
            if (!call.hasEnded) {
                return YES;
            }
        }
    }
    return NO;
}

static void handleCallActiveYield(void) {
    g_cntCallYields++;
    cleanAllBackgroundWork();
    AVAudioSession *sess = [AVAudioSession sharedInstance];
    NSError *err = nil;
    [sess setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:&err];
}

@interface iBaalCallMonitor : NSObject <CXCallObserverDelegate>
@end

@implementation iBaalCallMonitor
- (void)callObserver:(CXCallObserver *)callObserver callChanged:(CXCall *)call {
    if (!call.hasEnded) {
        if ([NSThread isMainThread]) {
            handleCallActiveYield();
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                handleCallActiveYield();
            });
        }
    }
}
@end

static iBaalCallMonitor *g_callMonitorDelegate = nil;

// Safe trim for Documents/AppGroup/Logs and Documents/AppGroup/Library/Caches
static NSArray<NSString *> *iBaalTrimSubpaths(void) {
    return @[
        @"Documents/AppGroup/Logs",
        @"Documents/AppGroup/Library/Caches"
    ];
}

static NSArray<NSString *> *iBaalTrimCandidateRoots(void) {
    NSMutableSet<NSString *> *roots = [NSMutableSet set];
    NSString *home = NSHomeDirectory();
    if (home.length > 0) {
        [roots addObject:home];
        NSString *parent = [home stringByDeletingLastPathComponent];
        if (parent.length > 0) {
            [roots addObject:parent];
            NSString *appGroupRoot = [[parent stringByAppendingPathComponent:@"AppGroup"] stringByStandardizingPath];
            if (appGroupRoot.length > 0) {
                [roots addObject:appGroupRoot];
            }
        }
    }
    NSArray<NSString *> *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if (docs.count > 0) {
        NSString *containerRoot = [docs.firstObject stringByDeletingLastPathComponent];
        if (containerRoot.length > 0) [roots addObject:containerRoot];
    }
    return roots.allObjects;
}

static BOOL iBaalIsSafeToTrimFile(NSString *path, NSDictionary<NSFileAttributeKey, id> *attrs, NSDate *cutoffDate) {
    NSString *fileType = attrs[NSFileType];
    if ([fileType isEqualToString:NSFileTypeSymbolicLink]) {
        return NO;
    }
    NSString *lowerName = [[path lastPathComponent] lowercaseString];
    if ([lowerName isEqualToString:@".nomedia"] || [lowerName isEqualToString:@"keep"]) {
        return NO;
    }
    if ([lowerName hasSuffix:@".sqlite"] || [lowerName hasSuffix:@".db"] ||
        [lowerName hasSuffix:@".wal"] || [lowerName hasSuffix:@".shm"] ||
        [lowerName hasSuffix:@".realm"]) {
        return NO;
    }
    NSDate *modDate = attrs[NSFileModificationDate] ?: attrs[NSFileCreationDate];
    if (modDate && cutoffDate && [modDate compare:cutoffDate] == NSOrderedDescending) {
        return NO;
    }
    return YES;
}

static uint64_t iBaalCleanDirContents(NSString *dirPath, NSInteger maxAgeMinutes) {
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:dirPath isDirectory:&isDir] || !isDir) {
        return 0;
    }

    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dirPath error:nil];
    if (!items || items.count == 0) return 0;

    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-(NSTimeInterval)(maxAgeMinutes * 60)];
    uint64_t freed = 0;

    for (NSString *item in items) {
        NSString *fullPath = [dirPath stringByAppendingPathComponent:item];
        NSDictionary<NSFileAttributeKey, id> *attrs = [fm attributesOfItemAtPath:fullPath error:nil];
        if (!attrs) continue;
        if (!iBaalIsSafeToTrimFile(fullPath, attrs, cutoff)) continue;

        NSString *ftype = attrs[NSFileType];
        if ([ftype isEqualToString:NSFileTypeRegular]) {
            uint64_t sz = [attrs[NSFileSize] unsignedLongLongValue];
            if ([fm removeItemAtPath:fullPath error:nil]) {
                freed += sz;
            }
        } else if ([ftype isEqualToString:NSFileTypeDirectory]) {
            NSDirectoryEnumerator *de = [fm enumeratorAtPath:fullPath];
            uint64_t subFreed = 0;
            for (NSString *rel in de) {
                NSString *subFull = [fullPath stringByAppendingPathComponent:rel];
                NSDictionary *subAttrs = de.fileAttributes;
                if ([subAttrs[NSFileType] isEqualToString:NSFileTypeRegular] &&
                    iBaalIsSafeToTrimFile(subFull, subAttrs, cutoff)) {
                    subFreed += [subAttrs[NSFileSize] unsignedLongLongValue];
                }
            }
            if ([fm removeItemAtPath:fullPath error:nil]) {
                freed += subFreed;
            }
        }
    }
    return freed;
}

static uint64_t iBaalMeasureTrimDirsBytes(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *roots = iBaalTrimCandidateRoots();
    NSArray<NSString *> *subpaths = iBaalTrimSubpaths();
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    uint64_t total = 0;

    for (NSString *root in roots) {
        for (NSString *sub in subpaths) {
            NSString *target = [[root stringByAppendingPathComponent:sub] stringByStandardizingPath];
            if ([seen containsObject:target]) continue;
            [seen addObject:target];

            BOOL isDir = NO;
            if (![fm fileExistsAtPath:target isDirectory:&isDir] || !isDir) continue;
            NSDirectoryEnumerator *de = [fm enumeratorAtPath:target];
            for (NSString *rel in de) {
                NSDictionary *attrs = de.fileAttributes;
                if ([attrs[NSFileType] isEqualToString:NSFileTypeRegular]) {
                    total += [attrs[NSFileSize] unsignedLongLongValue];
                }
            }
        }
    }
    return total;
}

static uint64_t iBaalTrimLogsAndCaches(BOOL forceNow) {
    CFTimeInterval now = CACurrentMediaTime();
    if (!forceNow && (now - g_lastAutoTrimTime) < 60.0) {
        return 0;
    }
    g_lastAutoTrimTime = now;

    NSArray<NSString *> *roots = iBaalTrimCandidateRoots();
    NSArray<NSString *> *subpaths = iBaalTrimSubpaths();
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    uint64_t freed = 0;

    for (NSString *root in roots) {
        for (NSString *sub in subpaths) {
            NSString *target = [[root stringByAppendingPathComponent:sub] stringByStandardizingPath];
            if ([seen containsObject:target]) continue;
            [seen addObject:target];
            freed += iBaalCleanDirContents(target, 15);
        }
    }

    @autoreleasepool {
        [[NSURLCache sharedURLCache] removeAllCachedResponses];
    }

    g_cntTrimRuns++;
    g_freedBytesTotal += freed;
    return freed;
}

static uint64_t readFootprintMB(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        return (uint64_t)info.phys_footprint / (1024ULL * 1024ULL);
    }
    return 0;
}

static void refreshTelemetry(void) {
    g_ramMB = readFootprintMB();
    g_thermal = (NSInteger)[[NSProcessInfo processInfo] thermalState];
    UIDevice *dev = [UIDevice currentDevice];
    BOOL prevMon = dev.batteryMonitoringEnabled;
    if (!prevMon) dev.batteryMonitoringEnabled = YES;
    g_batteryLevel = dev.batteryLevel;
    if (!prevMon) dev.batteryMonitoringEnabled = NO;
}

static BOOL isOtherAudioPlayingNow(void) {
    if (isAnyCallActiveNow()) return YES;
    return [[AVAudioSession sharedInstance] isOtherAudioPlaying];
}

static NSData *createSilentWav(void) {
    const uint32_t sampleRate = 8000;
    const uint32_t numChannels = 1;
    const uint32_t bitsPerSample = 16;
    const uint32_t numSamples = sampleRate * 2;
    const uint32_t dataSize = numSamples * numChannels * (bitsPerSample / 8);
    const uint32_t chunkSize = 36 + dataSize;

    NSMutableData *wav = [NSMutableData dataWithCapacity:44 + dataSize];
    uint8_t hdr[44];
    memcpy(hdr + 0, "RIFF", 4);
    memcpy(hdr + 4, &chunkSize, 4);
    memcpy(hdr + 8, "WAVE", 4);
    memcpy(hdr + 12, "fmt ", 4);
    uint32_t sub1 = 16;
    uint16_t audioFmt = 1;
    uint16_t ch16 = (uint16_t)numChannels;
    uint32_t sr32 = sampleRate;
    uint32_t byteRate = sampleRate * numChannels * (bitsPerSample / 8);
    uint16_t blockAlign = (uint16_t)(numChannels * (bitsPerSample / 8));
    uint16_t bps16 = (uint16_t)bitsPerSample;
    memcpy(hdr + 16, &sub1, 4);
    memcpy(hdr + 20, &audioFmt, 2);
    memcpy(hdr + 22, &ch16, 2);
    memcpy(hdr + 24, &sr32, 4);
    memcpy(hdr + 28, &byteRate, 4);
    memcpy(hdr + 32, &blockAlign, 2);
    memcpy(hdr + 34, &bps16, 2);
    memcpy(hdr + 36, "data", 4);
    memcpy(hdr + 40, &dataSize, 4);

    [wav appendBytes:hdr length:44];
    void *zeros = calloc(1, dataSize);
    if (zeros) {
        [wav appendBytes:zeros length:dataSize];
        free(zeros);
    }
    return wav;
}

static void stopSilentPlayer(void) {
    if (g_silentPlayer) {
        [g_silentPlayer stop];
        g_silentPlayer = nil;
    }
}

static void startSilentPlayerIfNeeded(void) {
    if (isAnyCallActiveNow() || isOtherAudioPlayingNow()) {
        g_cntAutoStops++;
        cleanAllBackgroundWork();
        return;
    }
    if (g_silentPlayer) {
        if (!g_silentPlayer.isPlaying) [g_silentPlayer play];
        return;
    }
    AVAudioSession *sess = [AVAudioSession sharedInstance];
    NSError *err = nil;
    [sess setCategory:AVAudioSessionCategoryPlayback
          withOptions:AVAudioSessionCategoryOptionMixWithOthers
                error:&err];
    [sess setActive:YES error:&err];

    AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithData:createSilentWav() error:&err];
    if (player) {
        player.numberOfLoops = -1;
        player.volume = 0.0f;
        [player prepareToPlay];
        [player play];
        g_silentPlayer = player;
    }
}

static void endBgTaskNow(void) {
    UIApplication *app = [UIApplication sharedApplication];
    if (g_bgTaskId != UIBackgroundTaskInvalid) {
        [app endBackgroundTask:g_bgTaskId];
        g_bgTaskId = UIBackgroundTaskInvalid;
    }
}

static void cancelGuardTimer(void) {
    if (g_bgGuardTimer) {
        dispatch_source_cancel(g_bgGuardTimer);
        g_bgGuardTimer = nil;
    }
}

static void startBoundedBgTask(CFTimeInterval maxSeconds) {
    if (isAnyCallActiveNow()) {
        g_cntAutoStops++;
        cleanAllBackgroundWork();
        return;
    }
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return;
    endBgTaskNow();
    g_bgTaskId = [app beginBackgroundTaskWithName:@"iBaalBgGuard" expirationHandler:^{
        endBgTaskNow();
    }];
    if (g_bgTaskId != UIBackgroundTaskInvalid) {
        g_cntBgTasks++;
    }

    cancelGuardTimer();
    if (maxSeconds > 0.0) {
        g_bgGuardTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        uint64_t intervalNs = (uint64_t)(25.0 * NSEC_PER_SEC);
        dispatch_source_set_timer(g_bgGuardTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, intervalNs),
                                  intervalNs,
                                  (uint64_t)(3.0 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(g_bgGuardTimer, ^{
            refreshTelemetry();
            BOOL callActive = isAnyCallActiveNow();
            BOOL otherPlaying = isOtherAudioPlayingNow();
            BOOL lowBat = (g_batteryLevel >= 0.0f && g_batteryLevel < 0.25f);
            NSProcessInfoThermalState limitThermal = (g_bgMode == iBaalBgModePocket3Min)
                ? NSProcessInfoThermalStateFair
                : NSProcessInfoThermalStateSerious;
            BOOL tooWarm = (g_thermal >= limitThermal);
            CFTimeInterval elapsed = (g_bgSessionStart > 0.0) ? (CACurrentMediaTime() - g_bgSessionStart) : 0.0;

            if (callActive || otherPlaying || lowBat || tooWarm || elapsed >= maxSeconds) {
                g_cntAutoStops++;
                if (callActive) handleCallActiveYield();
                else cleanAllBackgroundWork();
            } else if (g_bgTaskId == UIBackgroundTaskInvalid) {
                UIApplication *a = [UIApplication sharedApplication];
                g_bgTaskId = [a beginBackgroundTaskWithName:@"iBaalBgRenew" expirationHandler:^{
                    endBgTaskNow();
                }];
                if (g_bgTaskId != UIBackgroundTaskInvalid) g_cntBgTasks++;
            }
        });
        dispatch_resume(g_bgGuardTimer);
    }
}

static void handleDidEnterBackground(void) {
    refreshTelemetry();
    g_bgSessionStart = CACurrentMediaTime();

    if (isAnyCallActiveNow()) {
        handleCallActiveYield();
        iBaalTrimLogsAndCaches(NO);
        return;
    }

    if (g_bgMode == iBaalBgModeNotifBoost || g_bgMode == iBaalBgModeOffSleep) {
        cleanAllBackgroundWork();
        iBaalTrimLogsAndCaches(NO);
        return;
    }

    BOOL otherAudio = isOtherAudioPlayingNow();
    BOOL safeBat = (g_batteryLevel < 0.0f || g_batteryLevel >= 0.25f);

    if (g_bgMode == iBaalBgModePocket3Min) {
        if (!otherAudio && safeBat && g_thermal < NSProcessInfoThermalStateFair) {
            startBoundedBgTask(180.0);
        } else {
            cleanAllBackgroundWork();
        }
    } else if (g_bgMode == iBaalBgModeExtended) {
        if (!otherAudio && safeBat && g_thermal < NSProcessInfoThermalStateSerious) {
            startSilentPlayerIfNeeded();
            startBoundedBgTask(2400.0);
        } else {
            g_cntAutoStops++;
            cleanAllBackgroundWork();
        }
    }

    iBaalTrimLogsAndCaches(NO);
}

static void runWakeBoost(BOOL forceNow) {
    if (g_bgMode == iBaalBgModeOffSleep && !forceNow) return;
    CFTimeInterval now = CACurrentMediaTime();
    if (forceNow || (now - g_lastSweepTime) >= 4.0) {
        @autoreleasepool {
            [[NSURLCache sharedURLCache] removeAllCachedResponses];
        }
        g_lastSweepTime = now;
    }
    if ([NSThread isMainThread]) {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    }
    g_cntWakeBoosts++;
}

static void handleDidBecomeActive(void) {
    cleanAllBackgroundWork();
    refreshTelemetry();
    runWakeBoost(NO);
}

static UIImage *buildBadgeIcon(CGSize size) {
    UIGraphicsBeginImageContextWithOptions(size, NO, [UIScreen mainScreen].scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return nil;

    CGRect rect = CGRectMake(0, 0, size.width, size.height);
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:MIN(size.width, size.height) * 0.26];
    [path addClip];

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGFloat comps[] = {0.78f, 0.11f, 0.16f, 1.0f, 0.24f, 0.05f, 0.09f, 1.0f};
    CGFloat locs[] = {0.0f, 1.0f};
    CGGradientRef grad = CGGradientCreateWithColorComponents(cs, comps, locs, 2);
    if (grad) {
        CGContextDrawLinearGradient(ctx, grad, CGPointMake(0, 0), CGPointMake(size.width, size.height), 0);
        CGGradientRelease(grad);
    }
    CGColorSpaceRelease(cs);

    CGContextSetStrokeColorWithColor(ctx, [[UIColor whiteColor] colorWithAlphaComponent:0.45].CGColor);
    CGContextSetLineWidth(ctx, 1.2);
    [path stroke];

    NSString *txt = @"iB";
    NSDictionary *attrs = @{
        NSFontAttributeName: [UIFont systemFontOfSize:size.height * 0.46 weight:UIFontWeightBlack],
        NSForegroundColorAttributeName: [UIColor whiteColor]
    };
    CGSize tSize = [txt sizeWithAttributes:attrs];
    [txt drawInRect:CGRectMake((size.width - tSize.width) * 0.5, (size.height - tSize.height) * 0.5 - 0.5, tSize.width, tSize.height)
     withAttributes:attrs];

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}

@interface iBaalBgMaster : NSObject
+ (instancetype)shared;
- (void)onTwoFingerPress:(UILongPressGestureRecognizer *)gr;
@end

@interface iBaalBgOverlay : UIView
@property (nonatomic, strong) UIView *card;
@property (nonatomic, copy) void (^onSelectMode)(iBaalBgMode mode);
@property (nonatomic, copy) void (^onBoostNow)(void);
@property (nonatomic, copy) void (^onTrimNow)(void);
@end

@implementation iBaalBgOverlay

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.25];
        UITapGestureRecognizer *dismissTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismissOutside:)];
        [self addGestureRecognizer:dismissTap];
        [self setupLayout];
    }
    return self;
}

- (void)dismissOutside:(UITapGestureRecognizer *)tap {
    if (!CGRectContainsPoint(self.card.frame, [tap locationInView:self])) {
        __weak typeof(self) w = self;
        [UIView animateWithDuration:0.14 animations:^{
            w.alpha = 0.0;
            w.card.alpha = 0.0;
        } completion:^(BOOL d) {
            [w removeFromSuperview];
        }];
    }
}

- (UIButton *)optionButton:(NSString *)title sub:(NSString *)sub active:(BOOL)active danger:(BOOL)danger tag:(NSInteger)tag {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.tag = tag;
    b.translatesAutoresizingMaskIntoConstraints = NO;
    b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    b.layer.cornerRadius = 11;
    b.layer.borderWidth = 1.0;

    if (danger) {
        b.backgroundColor = [[UIColor colorWithRed:0.65 green:0.12 blue:0.16 alpha:1.0] colorWithAlphaComponent:0.34];
        b.layer.borderColor = [[UIColor colorWithRed:0.95 green:0.32 blue:0.36 alpha:1.0] colorWithAlphaComponent:0.55].CGColor;
    } else if (active) {
        b.backgroundColor = [[UIColor colorWithRed:0.72 green:0.14 blue:0.18 alpha:1.0] colorWithAlphaComponent:0.46];
        b.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.55].CGColor;
    } else {
        b.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.11];
        b.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.20].CGColor;
    }

    NSString *full = [NSString stringWithFormat:@"%@\n%@", title, sub];
    NSMutableAttributedString *attr = [[NSMutableAttributedString alloc] initWithString:full];
    [attr addAttributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold],
        NSForegroundColorAttributeName: danger ? [UIColor colorWithRed:1.0 green:0.45 blue:0.48 alpha:1.0] : [UIColor whiteColor]
    } range:NSMakeRange(0, title.length)];
    [attr addAttributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:10 weight:UIFontWeightMedium],
        NSForegroundColorAttributeName: [UIColor colorWithWhite:0.85 alpha:0.88]
    } range:NSMakeRange(title.length + 1, sub.length)];

    [b setAttributedTitle:attr forState:UIControlStateNormal];
    b.titleLabel.numberOfLines = 2;
    b.titleEdgeInsets = UIEdgeInsetsMake(6, 12, 6, 10);
    [b addTarget:self action:@selector(buttonTapped:) forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)buttonTapped:(UIButton *)sender {
    NSInteger t = sender.tag;
    iBaalBgMode m = iBaalBgModeNotifBoost;
    BOOL picked = NO;
    BOOL boost = NO;
    BOOL trim = NO;
    if (t == 1) { m = iBaalBgModeNotifBoost; picked = YES; }
    else if (t == 2) { m = iBaalBgModePocket3Min; picked = YES; }
    else if (t == 3) { m = iBaalBgModeExtended; picked = YES; }
    else if (t == 4) { boost = YES; }
    else if (t == 5) { m = iBaalBgModeOffSleep; picked = YES; }
    else if (t == 6) { trim = YES; }

    __weak typeof(self) w = self;
    [UIView animateWithDuration:0.14 animations:^{
        w.alpha = 0.0;
        w.card.alpha = 0.0;
    } completion:^(BOOL d) {
        [w removeFromSuperview];
        if (picked && w.onSelectMode) w.onSelectMode(m);
        else if (boost && w.onBoostNow) w.onBoostNow();
        else if (trim && w.onTrimNow) w.onTrimNow();
    }];
}

- (void)setupLayout {
    refreshTelemetry();
    uint64_t leftMB = iBaalMeasureTrimDirsBytes() / (1024ULL * 1024ULL);
    uint64_t freedMB = g_freedBytesTotal / (1024ULL * 1024ULL);

    CGFloat w = MIN(self.bounds.size.width - 36, 338.0);
    UIView *card = [[UIView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.layer.cornerRadius = 22;
    card.layer.masksToBounds = YES;
    card.layer.borderWidth = 1.1;
    card.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.28].CGColor;
    self.card = card;

    UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleDark]];
    blur.translatesAutoresizingMaskIntoConstraints = NO;
    blur.alpha = 0.85;
    [card addSubview:blur];

    UIImageView *iconView = [[UIImageView alloc] initWithImage:buildBadgeIcon(CGSizeMake(28, 28))];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.layer.cornerRadius = 7;
    iconView.clipsToBounds = YES;
    [card addSubview:iconView];

    UILabel *title = [[UILabel alloc] init];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = @"iBaal Cert Store • BG + Trim";
    title.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightBold];
    title.textColor = [UIColor whiteColor];
    [card addSubview:title];

    NSString *batStr = (g_batteryLevel >= 0.0f) ? [NSString stringWithFormat:@"%.0f%%", g_batteryLevel * 100.0f] : @"--";
    UILabel *meta = [[UILabel alloc] init];
    meta.translatesAutoresizingMaskIntoConstraints = NO;
    meta.text = [NSString stringWithFormat:@"Bat:%@ • RAM:%lluMB • Call:%llu • Trim:%lluMB",
                 batStr, g_ramMB, g_cntCallYields, freedMB];
    meta.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightMedium];
    meta.textColor = [UIColor colorWithWhite:0.85 alpha:0.9];
    [card addSubview:meta];

    iBaalBgMode cur = g_bgMode;
    UIStackView *stack = [[UIStackView alloc] init];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 6;

    [stack addArrangedSubview:[self optionButton:@"1. Notif & Wake Boost (Default)"
                                            sub:@"Adem di BG, aman saat telepon, auto-trim Logs/Cache"
                                         active:(cur == iBaalBgModeNotifBoost)
                                         danger:NO
                                            tag:1]];

    [stack addArrangedSubview:[self optionButton:@"2. Pocket Guard (Max 3m)"
                                            sub:@"Task ringan 3m tanpa audio, auto-stop saat telpon"
                                         active:(cur == iBaalBgModePocket3Min)
                                         danger:NO
                                            tag:2]];

    [stack addArrangedSubview:[self optionButton:@"3. Extended Keep-Alive (Manual)"
                                            sub:@"Auto-yield langsung jika ada telepon / audio / panas"
                                         active:(cur == iBaalBgModeExtended)
                                         danger:NO
                                            tag:3]];

    [stack addArrangedSubview:[self optionButton:@"Refresh & Wake Boost Now"
                                            sub:[NSString stringWithFormat:@"Wake Boosts: %llu • Bersihkan URLCache", g_cntWakeBoosts]
                                         active:NO
                                         danger:NO
                                            tag:4]];

    [stack addArrangedSubview:[self optionButton:@"Trim Logs & AppGroup Caches Now"
                                            sub:[NSString stringWithFormat:@"Sisa target: %lluMB • Freed total: %lluMB", leftMB, freedMB]
                                         active:NO
                                         danger:NO
                                            tag:6]];

    [stack addArrangedSubview:[self optionButton:@"4. OFF / Sleep Mode (Tidur)"
                                            sub:@"Matikan semua task & biarkan sleep normal"
                                         active:(cur == iBaalBgModeOffSleep)
                                         danger:YES
                                            tag:5]];

    [card addSubview:stack];
    [self addSubview:card];

    for (UIView *sub in stack.arrangedSubviews) {
        [sub.heightAnchor constraintGreaterThanOrEqualToConstant:36].active = YES;
    }

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:w],

        [blur.topAnchor constraintEqualToAnchor:card.topAnchor],
        [blur.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],
        [blur.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
        [blur.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],

        [iconView.topAnchor constraintEqualToAnchor:card.topAnchor constant:14],
        [iconView.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [iconView.widthAnchor constraintEqualToConstant:28],
        [iconView.heightAnchor constraintEqualToConstant:28],

        [title.topAnchor constraintEqualToAnchor:card.topAnchor constant:13],
        [title.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:9],
        [title.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],

        [meta.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:1],
        [meta.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:9],
        [meta.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],

        [stack.topAnchor constraintEqualToAnchor:iconView.bottomAnchor constant:11],
        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-12],
        [stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12]
    ]];

    self.alpha = 0.0;
    card.alpha = 0.0;
    card.transform = CGAffineTransformMakeScale(0.94, 0.94);
}

- (void)didMoveToSuperview {
    [super didMoveToSuperview];
    if (self.superview) {
        [UIView animateWithDuration:0.18 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:0.4 options:UIViewAnimationOptionCurveEaseOut animations:^{
            self.alpha = 1.0;
            self.card.alpha = 1.0;
            self.card.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
}
@end

@implementation iBaalBgMaster
+ (instancetype)shared {
    static iBaalBgMaster *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [[iBaalBgMaster alloc] init]; });
    return inst;
}

- (UIWindow *)keyWin {
    for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if ([sc isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)sc).windows) {
                if (w.isKeyWindow) return w;
            }
        }
    }
    return nil;
}

- (void)showToast:(NSString *)msg {
    UIWindow *w = [self keyWin];
    if (!w) return;
    UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(24, 58, w.bounds.size.width - 48, 36)];
    lbl.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.76];
    lbl.textColor = [UIColor whiteColor];
    lbl.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    lbl.textAlignment = NSTextAlignmentCenter;
    lbl.layer.cornerRadius = 11;
    lbl.layer.borderWidth = 0.8;
    lbl.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.22].CGColor;
    lbl.clipsToBounds = YES;
    lbl.text = msg;
    lbl.alpha = 0.0;
    [w addSubview:lbl];
    [UIView animateWithDuration:0.15 animations:^{ lbl.alpha = 1.0; } completion:^(BOOL ok) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [UIView animateWithDuration:0.2 animations:^{ lbl.alpha = 0.0; } completion:^(BOOL d) { [lbl removeFromSuperview]; }];
        });
    }];
}

- (void)onTwoFingerPress:(UILongPressGestureRecognizer *)gr {
    if (gr.state != UIGestureRecognizerStateBegan) return;
    UIWindow *w = [self keyWin];
    if (!w || [w viewWithTag:991122]) return;

    iBaalBgOverlay *overlay = [[iBaalBgOverlay alloc] initWithFrame:w.bounds];
    overlay.tag = 991122;
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    __weak typeof(self) weakSelf = self;
    overlay.onSelectMode = ^(iBaalBgMode m) {
        g_bgMode = m;
        if (m == iBaalBgModeOffSleep || m == iBaalBgModeNotifBoost) {
            cleanAllBackgroundWork();
        }
        NSString *label = @"Notif & Wake Boost";
        if (m == iBaalBgModePocket3Min) label = @"Pocket Guard (3m)";
        else if (m == iBaalBgModeExtended) label = @"Extended Keep-Alive";
        else if (m == iBaalBgModeOffSleep) label = @"OFF / Sleep Mode";
        [weakSelf showToast:[NSString stringWithFormat:@"BG: %@", label]];
    };
    overlay.onBoostNow = ^{
        runWakeBoost(YES);
        [weakSelf showToast:[NSString stringWithFormat:@"Boosted • RAM %llu MB", readFootprintMB()]];
    };
    overlay.onTrimNow = ^{
        uint64_t freedMB = iBaalTrimLogsAndCaches(YES) / (1024ULL * 1024ULL);
        uint64_t leftMB = iBaalMeasureTrimDirsBytes() / (1024ULL * 1024ULL);
        [weakSelf showToast:[NSString stringWithFormat:@"Trimmed -%lluMB • Left %lluMB", freedMB, leftMB]];
    };
    [w addSubview:overlay];
}
@end

static void attachGestureToWindow(UIWindow *win) {
    if (!win || [objc_getAssociatedObject(win, "iBaalBgGestureAttached") boolValue]) return;
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:[iBaalBgMaster shared]
                                                                                     action:@selector(onTwoFingerPress:)];
    lp.numberOfTouchesRequired = 2;
    lp.minimumPressDuration = 0.35;
    lp.cancelsTouchesInView = NO;
    [win addGestureRecognizer:lp];
    objc_setAssociatedObject(win, "iBaalBgGestureAttached", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

__attribute__((constructor))
static void initBaalBackgroundProcessWithTrim(void) {
    g_bgTaskId = UIBackgroundTaskInvalid;
    refreshTelemetry();

    g_callObserver = [[CXCallObserver alloc] init];
    g_callMonitorDelegate = [[iBaalCallMonitor alloc] init];
    [g_callObserver setDelegate:g_callMonitorDelegate queue:dispatch_get_main_queue()];

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                      object:nil
                       queue:[NSOperationQueue mainQueue]
                  usingBlock:^(NSNotification * _Nonnull note) {
        handleDidEnterBackground();
    }];

    [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                      object:nil
                       queue:[NSOperationQueue mainQueue]
                  usingBlock:^(NSNotification * _Nonnull note) {
        handleDidBecomeActive();
    }];

    [nc addObserverForName:UIWindowDidBecomeKeyNotification
                      object:nil
                       queue:[NSOperationQueue mainQueue]
                  usingBlock:^(NSNotification * _Nonnull note) {
        UIWindow *w = (UIWindow *)note.object;
        if ([w isKindOfClass:[UIWindow class]]) {
            attachGestureToWindow(w);
        }
    }];
}
