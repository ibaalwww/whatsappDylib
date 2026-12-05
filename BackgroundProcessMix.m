#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <mach/mach.h>
#import <pthread.h>
#import <stdlib.h>
#import <string.h>
#import <stdint.h>
#import <math.h>

typedef NS_ENUM(NSInteger, iBaalBgMode) {
    iBaalBgModeForegroundReconnect = 0,
    iBaalBgModePocketShort = 1,
    iBaalBgModeExtendedKeepAlive = 2,
    iBaalBgModeOffSleep = 3
};

static volatile iBaalBgMode g_bgMode = iBaalBgModeForegroundReconnect;
static volatile uint64_t g_cntBgTasks = 0;
static volatile uint64_t g_cntReconnects = 0;
static volatile uint64_t g_cntAutoStops = 0;
static volatile uint64_t g_ramMB = 0;
static volatile NSInteger g_thermal = 0;
static volatile float g_batteryLevel = -1.0f;

static UIBackgroundTaskIdentifier g_bgTaskId = 0;
static CFTimeInterval g_bgSessionStart = 0.0;
static dispatch_source_t g_bgGuardTimer = nil;
static AVAudioPlayer *g_silentKeepAlivePlayer = nil;

static uint64_t readBgFootprintMB(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        return (uint64_t)info.phys_footprint / (1024ULL * 1024ULL);
    }
    return 0;
}

static void refreshBgTelemetry(void) {
    g_ramMB = readBgFootprintMB();
    g_thermal = (NSInteger)[[NSProcessInfo processInfo] thermalState];
    UIDevice *dev = [UIDevice currentDevice];
    BOOL oldMon = dev.batteryMonitoringEnabled;
    if (!oldMon) dev.batteryMonitoringEnabled = YES;
    g_batteryLevel = dev.batteryLevel;
    if (!oldMon) dev.batteryMonitoringEnabled = NO;
}

static BOOL isOtherAppAudioActive(void) {
    return [[AVAudioSession sharedInstance] isOtherAudioPlaying];
}

static NSData *buildSilentWavData(void) {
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

static void stopSilentKeepAlive(void) {
    if (g_silentKeepAlivePlayer) {
        [g_silentKeepAlivePlayer stop];
        g_silentKeepAlivePlayer = nil;
    }
}

static void startSilentKeepAliveIfNeeded(void) {
    if (g_silentKeepAlivePlayer) {
        if (!g_silentKeepAlivePlayer.isPlaying) {
            [g_silentKeepAlivePlayer play];
        }
        return;
    }
    AVAudioSession *sess = [AVAudioSession sharedInstance];
    NSError *err = nil;
    [sess setCategory:AVAudioSessionCategoryPlayback
          withOptions:AVAudioSessionCategoryOptionMixWithOthers
                error:&err];
    [sess setActive:YES error:&err];

    NSData *wav = buildSilentWavData();
    AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithData:wav error:&err];
    if (player) {
        player.numberOfLoops = -1;
        player.volume = 0.0f;
        [player prepareToPlay];
        [player play];
        g_silentKeepAlivePlayer = player;
    }
}

static void endActiveBgTask(void) {
    UIApplication *app = [UIApplication sharedApplication];
    if (g_bgTaskId != UIBackgroundTaskInvalid) {
        [app endBackgroundTask:g_bgTaskId];
        g_bgTaskId = UIBackgroundTaskInvalid;
    }
}

static void stopGuardTimer(void) {
    if (g_bgGuardTimer) {
        dispatch_source_cancel(g_bgGuardTimer);
        g_bgGuardTimer = nil;
    }
}

static void enforceOffSleepState(void) {
    stopGuardTimer();
    stopSilentKeepAlive();
    endActiveBgTask();
    g_bgSessionStart = 0.0;
}

static void beginManagedBackgroundTask(CFTimeInterval maxDurationSec) {
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return;
    endActiveBgTask();
    g_bgTaskId = [app beginBackgroundTaskWithName:@"iBaalBgSessionTask" expirationHandler:^{
        endActiveBgTask();
    }];
    if (g_bgTaskId != UIBackgroundTaskInvalid) {
        g_cntBgTasks++;
    }

    stopGuardTimer();
    if (maxDurationSec > 0.0) {
        g_bgGuardTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        uint64_t intervalNs = (uint64_t)(30.0 * NSEC_PER_SEC);
        dispatch_source_set_timer(g_bgGuardTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, intervalNs),
                                  intervalNs,
                                  (uint64_t)(4.0 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(g_bgGuardTimer, ^{
            refreshBgTelemetry();
            BOOL otherPlaying = isOtherAppAudioActive();
            BOOL lowBat = (g_batteryLevel >= 0.0f && g_batteryLevel < 0.25f);
            NSProcessInfoThermalState maxThermal = (g_bgMode == iBaalBgModePocketShort)
                ? NSProcessInfoThermalStateFair
                : NSProcessInfoThermalStateSerious;
            BOOL highThermal = (g_thermal >= maxThermal);
            CFTimeInterval elapsed = (g_bgSessionStart > 0.0) ? (CACurrentMediaTime() - g_bgSessionStart) : 0.0;

            if (otherPlaying || lowBat || highThermal || elapsed >= maxDurationSec) {
                g_cntAutoStops++;
                enforceOffSleepState();
            } else if (g_bgMode == iBaalBgModePocketShort || g_bgMode == iBaalBgModeExtendedKeepAlive) {
                if (g_bgTaskId == UIBackgroundTaskInvalid) {
                    UIApplication *a = [UIApplication sharedApplication];
                    g_bgTaskId = [a beginBackgroundTaskWithName:@"iBaalBgRenewTask" expirationHandler:^{
                        endActiveBgTask();
                    }];
                    if (g_bgTaskId != UIBackgroundTaskInvalid) g_cntBgTasks++;
                }
            }
        });
        dispatch_resume(g_bgGuardTimer);
    }
}

static void onAppDidEnterBackgroundHandler(void) {
    refreshBgTelemetry();
    g_bgSessionStart = CACurrentMediaTime();

    BOOL otherAudio = isOtherAppAudioActive();

    if (g_bgMode == iBaalBgModeForegroundReconnect || g_bgMode == iBaalBgModeOffSleep) {
        enforceOffSleepState();
    } else if (g_bgMode == iBaalBgModePocketShort) {
        BOOL okBat = (g_batteryLevel < 0.0f || g_batteryLevel >= 0.25f);
        if (!otherAudio && okBat && g_thermal < NSProcessInfoThermalStateFair) {
            beginManagedBackgroundTask(180.0);
        } else {
            enforceOffSleepState();
        }
    } else if (g_bgMode == iBaalBgModeExtendedKeepAlive) {
        BOOL okBat = (g_batteryLevel < 0.0f || g_batteryLevel >= 0.25f);
        if (!otherAudio && okBat && g_thermal < NSProcessInfoThermalStateSerious) {
            startSilentKeepAliveIfNeeded();
            beginManagedBackgroundTask(2400.0);
        } else {
            g_cntAutoStops++;
            enforceOffSleepState();
        }
    }
}

static void onAppDidBecomeActiveHandler(void) {
    enforceOffSleepState();
    refreshBgTelemetry();
    if (g_bgMode != iBaalBgModeOffSleep) {
        @autoreleasepool {
            [[NSURLCache sharedURLCache] removeAllCachedResponses];
        }
        if ([NSThread isMainThread]) {
            pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        }
        g_cntReconnects++;
    }
}

static UIImage *createiBaalCertBadgeIcon(CGSize size) {
    UIGraphicsBeginImageContextWithOptions(size, NO, [UIScreen mainScreen].scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return nil;

    CGRect rect = CGRectMake(0, 0, size.width, size.height);
    CGFloat radius = MIN(size.width, size.height) * 0.26;
    UIBezierPath *bgPath = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:radius];
    [bgPath addClip];

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGFloat comps[] = {
        0.78f, 0.11f, 0.16f, 1.0f,
        0.24f, 0.05f, 0.09f, 1.0f
    };
    CGFloat locs[] = {0.0f, 1.0f};
    CGGradientRef grad = CGGradientCreateWithColorComponents(cs, comps, locs, 2);
    if (grad) {
        CGContextDrawLinearGradient(ctx, grad, CGPointMake(0, 0), CGPointMake(size.width, size.height), 0);
        CGGradientRelease(grad);
    }
    CGColorSpaceRelease(cs);

    CGContextSetStrokeColorWithColor(ctx, [[UIColor whiteColor] colorWithAlphaComponent:0.45].CGColor);
    CGContextSetLineWidth(ctx, 1.2);
    [bgPath stroke];

    NSString *mark = @"iB";
    NSDictionary *attrs = @{
        NSFontAttributeName: [UIFont systemFontOfSize:size.height * 0.46 weight:UIFontWeightBlack],
        NSForegroundColorAttributeName: [UIColor whiteColor]
    };
    CGSize tSize = [mark sizeWithAttributes:attrs];
    CGRect tRect = CGRectMake((size.width - tSize.width) * 0.5,
                              (size.height - tSize.height) * 0.5 - 0.5,
                              tSize.width,
                              tSize.height);
    [mark drawInRect:tRect withAttributes:attrs];

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}

@interface iBaalBgController : NSObject
+ (instancetype)shared;
- (void)onThreeFingerHold:(UILongPressGestureRecognizer *)gr;
@end

@interface iBaalBgCardOverlay : UIView
@property (nonatomic, strong) UIView *box;
@property (nonatomic, copy) void (^onPickMode)(iBaalBgMode mode);
@property (nonatomic, copy) void (^onManualWakeSweep)(void);
@end

@implementation iBaalBgCardOverlay

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.25];
        UITapGestureRecognizer *bg = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tapOutside:)];
        [self addGestureRecognizer:bg];
        [self buildUI];
    }
    return self;
}

- (void)tapOutside:(UITapGestureRecognizer *)tap {
    if (!CGRectContainsPoint(self.box.frame, [tap locationInView:self])) {
        __weak typeof(self) w = self;
        [UIView animateWithDuration:0.14 animations:^{
            w.alpha = 0.0;
            w.box.alpha = 0.0;
        } completion:^(BOOL d) {
            [w removeFromSuperview];
        }];
    }
}

- (UIButton *)modeBtn:(NSString *)title sub:(NSString *)sub active:(BOOL)active danger:(BOOL)danger tag:(NSInteger)tag {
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

    NSString *full = sub.length > 0 ? [NSString stringWithFormat:@"%@\n%@", title, sub] : title;
    NSMutableAttributedString *attr = [[NSMutableAttributedString alloc] initWithString:full];
    [attr addAttributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold],
        NSForegroundColorAttributeName: danger ? [UIColor colorWithRed:1.0 green:0.45 blue:0.48 alpha:1.0] : [UIColor whiteColor]
    } range:NSMakeRange(0, title.length)];
    if (sub.length > 0) {
        [attr addAttributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:10 weight:UIFontWeightMedium],
            NSForegroundColorAttributeName: [UIColor colorWithWhite:0.85 alpha:0.88]
        } range:NSMakeRange(title.length + 1, sub.length)];
    }
    [b setAttributedTitle:attr forState:UIControlStateNormal];
    b.titleLabel.numberOfLines = 2;
    b.titleEdgeInsets = UIEdgeInsetsMake(6, 12, 6, 10);
    [b addTarget:self action:@selector(onTap:) forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)onTap:(UIButton *)sender {
    NSInteger t = sender.tag;
    iBaalBgMode m = iBaalBgModeForegroundReconnect;
    BOOL pick = NO;
    BOOL sweep = NO;
    if (t == 1) { m = iBaalBgModeForegroundReconnect; pick = YES; }
    else if (t == 2) { m = iBaalBgModePocketShort; pick = YES; }
    else if (t == 3) { m = iBaalBgModeExtendedKeepAlive; pick = YES; }
    else if (t == 4) { sweep = YES; }
    else if (t == 5) { m = iBaalBgModeOffSleep; pick = YES; }

    __weak typeof(self) w = self;
    [UIView animateWithDuration:0.14 animations:^{
        w.alpha = 0.0;
        w.box.alpha = 0.0;
    } completion:^(BOOL d) {
        [w removeFromSuperview];
        if (pick && w.onPickMode) w.onPickMode(m);
        else if (sweep && w.onManualWakeSweep) w.onManualWakeSweep();
    }];
}

- (void)buildUI {
    refreshBgTelemetry();
    CGFloat w = MIN(self.bounds.size.width - 36, 338.0);
    UIView *box = [[UIView alloc] init];
    box.translatesAutoresizingMaskIntoConstraints = NO;
    box.layer.cornerRadius = 22;
    box.layer.masksToBounds = YES;
    box.layer.borderWidth = 1.1;
    box.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.28].CGColor;
    self.box = box;

    UIBlurEffect *eff = [UIBlurEffect effectWithStyle:UIBlurEffectStyleDark];
    UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:eff];
    blur.translatesAutoresizingMaskIntoConstraints = NO;
    blur.alpha = 0.84;
    [box addSubview:blur];

    UIView *tint = [[UIView alloc] init];
    tint.translatesAutoresizingMaskIntoConstraints = NO;
    tint.backgroundColor = [[UIColor colorWithRed:0.12 green:0.13 blue:0.16 alpha:1.0] colorWithAlphaComponent:0.52];
    [box addSubview:tint];

    UIImageView *iconView = [[UIImageView alloc] initWithImage:createiBaalCertBadgeIcon(CGSizeMake(28, 28))];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.layer.cornerRadius = 7;
    iconView.clipsToBounds = YES;
    [box addSubview:iconView];

    UILabel *title = [[UILabel alloc] init];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = @"iBaal Cert Store • BG Modes";
    title.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightBold];
    title.textColor = [UIColor whiteColor];
    [box addSubview:title];

    NSString *batStr = (g_batteryLevel >= 0.0f) ? [NSString stringWithFormat:@"%.0f%%", g_batteryLevel * 100.0f] : @"--";
    UILabel *meta = [[UILabel alloc] init];
    meta.translatesAutoresizingMaskIntoConstraints = NO;
    meta.text = [NSString stringWithFormat:@"Bat:%@ • RAM:%lluMB • Tasks:%llu • Stop:%llu",
                 batStr, g_ramMB, g_cntBgTasks, g_cntAutoStops];
    meta.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightMedium];
    meta.textColor = [UIColor colorWithWhite:0.85 alpha:0.9];
    [box addSubview:meta];

    iBaalBgMode cur = g_bgMode;
    UIStackView *stack = [[UIStackView alloc] init];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 6;
    stack.distribution = UIStackViewDistributionFill;

    [stack addArrangedSubview:[self modeBtn:@"1. Notif & Wake Boost (Default)"
                                       sub:@"Adem di BG, notif tetap jalan, ngebut pas dibuka"
                                    active:(cur == iBaalBgModeForegroundReconnect)
                                    danger:NO
                                       tag:1]];

    [stack addArrangedSubview:[self modeBtn:@"2. Pocket / Short Guard (Max 3m)"
                                       sub:@"Task ringan 3m tanpa audio loop, auto-stop cepat"
                                    active:(cur == iBaalBgModePocketShort)
                                    danger:NO
                                       tag:2]];

    [stack addArrangedSubview:[self modeBtn:@"3. Extended Keep-Alive (Manual)"
                                       sub:@"Tahan lebih lama (auto-yield jika sosmed/panas)"
                                    active:(cur == iBaalBgModeExtendedKeepAlive)
                                    danger:NO
                                       tag:3]];

    [stack addArrangedSubview:[self modeBtn:@"Refresh & Boost Now"
                                       sub:[NSString stringWithFormat:@"Wake Boosts: %llu • Bersihkan cache aktif", g_cntReconnects]
                                    active:NO
                                    danger:NO
                                       tag:4]];

    [stack addArrangedSubview:[self modeBtn:@"4. OFF / Sleep Mode (Aman Tidur)"
                                       sub:@"Matikan semua keep-alive & biarkan sleep normal"
                                    active:(cur == iBaalBgModeOffSleep)
                                    danger:YES
                                       tag:5]];

    [box addSubview:stack];
    [self addSubview:box];

    for (UIView *sub in stack.arrangedSubviews) {
        [sub.heightAnchor constraintGreaterThanOrEqualToConstant:38].active = YES;
    }

    [NSLayoutConstraint activateConstraints:@[
        [box.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [box.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [box.widthAnchor constraintEqualToConstant:w],

        [blur.topAnchor constraintEqualToAnchor:box.topAnchor],
        [blur.bottomAnchor constraintEqualToAnchor:box.bottomAnchor],
        [blur.leadingAnchor constraintEqualToAnchor:box.leadingAnchor],
        [blur.trailingAnchor constraintEqualToAnchor:box.trailingAnchor],

        [tint.topAnchor constraintEqualToAnchor:box.topAnchor],
        [tint.bottomAnchor constraintEqualToAnchor:box.bottomAnchor],
        [tint.leadingAnchor constraintEqualToAnchor:box.leadingAnchor],
        [tint.trailingAnchor constraintEqualToAnchor:box.trailingAnchor],

        [iconView.topAnchor constraintEqualToAnchor:box.topAnchor constant:14],
        [iconView.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:14],
        [iconView.widthAnchor constraintEqualToConstant:28],
        [iconView.heightAnchor constraintEqualToConstant:28],

        [title.topAnchor constraintEqualToAnchor:box.topAnchor constant:13],
        [title.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:9],
        [title.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-14],

        [meta.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:1],
        [meta.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:9],
        [meta.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-14],

        [stack.topAnchor constraintEqualToAnchor:iconView.bottomAnchor constant:11],
        [stack.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-12],
        [stack.bottomAnchor constraintEqualToAnchor:box.bottomAnchor constant:-12]
    ]];

    self.alpha = 0.0;
    box.alpha = 0.0;
    box.transform = CGAffineTransformMakeScale(0.94, 0.94);
}

- (void)didMoveToSuperview {
    [super didMoveToSuperview];
    if (self.superview) {
        [UIView animateWithDuration:0.18 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:0.4 options:UIViewAnimationOptionCurveEaseOut animations:^{
            self.alpha = 1.0;
            self.box.alpha = 1.0;
            self.box.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
}
@end

@implementation iBaalBgController
+ (instancetype)shared {
    static iBaalBgController *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [[iBaalBgController alloc] init]; });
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

- (void)toast:(NSString *)msg {
    UIWindow *w = [self keyWin];
    if (!w) return;
    UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(24, 58, w.bounds.size.width - 48, 36)];
    lbl.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.74];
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

- (void)onThreeFingerHold:(UILongPressGestureRecognizer *)gr {
    if (gr.state != UIGestureRecognizerStateBegan) return;
    UIWindow *w = [self keyWin];
    if (!w || [w viewWithTag:991122]) return;

    iBaalBgCardOverlay *card = [[iBaalBgCardOverlay alloc] initWithFrame:w.bounds];
    card.tag = 991122;
    card.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    __weak typeof(self) weakSelf = self;
    card.onPickMode = ^(iBaalBgMode m) {
        g_bgMode = m;
        if (m == iBaalBgModeOffSleep || m == iBaalBgModeForegroundReconnect) {
            enforceOffSleepState();
        }
        NSString *label = @"Notif & Wake Boost";
        if (m == iBaalBgModePocketShort) label = @"Pocket / Short Guard";
        else if (m == iBaalBgModeExtendedKeepAlive) label = @"Extended Keep-Alive";
        else if (m == iBaalBgModeOffSleep) label = @"OFF / Sleep Mode";
        [weakSelf toast:[NSString stringWithFormat:@"BG: %@", label]];
    };
    card.onManualWakeSweep = ^{
        onAppDidBecomeActiveHandler();
        [weakSelf toast:[NSString stringWithFormat:@"Boosted • RAM %llu MB", g_ramMB]];
    };
    [w addSubview:card];
}
@end

static void attachBgGesture(UIWindow *win) {
    if (!win || [objc_getAssociatedObject(win, "iBaalBgBound") boolValue]) return;
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:[iBaalBgController shared] action:@selector(onThreeFingerHold:)];
    lp.numberOfTouchesRequired = 3;
    lp.minimumPressDuration = 0.35;
    lp.cancelsTouchesInView = NO;
    [win addGestureRecognizer:lp];
    objc_setAssociatedObject(win, "iBaalBgBound", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

__attribute__((constructor))
static void initBaalBackgroundModesDylib(void) {
    g_bgTaskId = UIBackgroundTaskInvalid;
    refreshBgTelemetry();

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                      object:nil
                       queue:[NSOperationQueue mainQueue]
                  usingBlock:^(NSNotification * _Nonnull note) {
        onAppDidEnterBackgroundHandler();
    }];

    [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                      object:nil
                       queue:[NSOperationQueue mainQueue]
                  usingBlock:^(NSNotification * _Nonnull note) {
        onAppDidBecomeActiveHandler();
    }];

    [nc addObserverForName:UIWindowDidBecomeKeyNotification
                      object:nil
                       queue:[NSOperationQueue mainQueue]
                  usingBlock:^(NSNotification * _Nonnull note) {
        UIWindow *w = (UIWindow *)note.object;
        if ([w isKindOfClass:[UIWindow class]]) {
            attachBgGesture(w);
        }
    }];
}
