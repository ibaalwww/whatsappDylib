#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>

static NSData *iBaalBuildSilentWavData(void) {
    const uint32_t sampleRate = 8000;
    const uint16_t numChannels = 1;
    const uint16_t bitsPerSample = 16;
    const uint32_t numSamples = sampleRate * 2;
    const uint32_t dataSize = numSamples * numChannels * (bitsPerSample / 8);
    const uint32_t chunkSize = 36 + dataSize;
    const uint32_t subchunk1Size = 16;
    const uint16_t audioFormat = 1;
    const uint32_t byteRate = sampleRate * numChannels * (bitsPerSample / 8);
    const uint16_t blockAlign = numChannels * (bitsPerSample / 8);

    NSMutableData *data = [NSMutableData dataWithCapacity:44 + dataSize];
    uint8_t header[44];
    memcpy(header + 0, "RIFF", 4);
    memcpy(header + 4, &chunkSize, 4);
    memcpy(header + 8, "WAVE", 4);
    memcpy(header + 12, "fmt ", 4);
    memcpy(header + 16, &subchunk1Size, 4);
    memcpy(header + 20, &audioFormat, 2);
    memcpy(header + 22, &numChannels, 2);
    memcpy(header + 24, &sampleRate, 4);
    memcpy(header + 28, &byteRate, 4);
    memcpy(header + 32, &blockAlign, 2);
    memcpy(header + 34, &bitsPerSample, 2);
    memcpy(header + 36, "data", 4);
    memcpy(header + 40, &dataSize, 4);

    [data appendBytes:header length:44];
    [data increaseLengthBy:dataSize];
    return data;
}

static BOOL iBaalIsSafeToClearEntry(NSString *fullPath, NSDictionary<NSFileAttributeKey, id> *attrs, NSDate *cutoffDate) {
    if (!attrs) return NO;
    if ([attrs[NSFileType] isEqualToString:NSFileTypeSymbolicLink]) {
        return NO;
    }
    NSString *lower = [[fullPath lastPathComponent] lowercaseString];
    if ([lower hasSuffix:@".sqlite"] || [lower hasSuffix:@".db"] ||
        [lower hasSuffix:@".wal"] || [lower hasSuffix:@".shm"] ||
        [lower hasSuffix:@".realm"]) {
        return NO;
    }
    NSDate *modDate = attrs[NSFileModificationDate] ?: attrs[NSFileCreationDate];
    if (modDate && cutoffDate && [modDate compare:cutoffDate] == NSOrderedDescending) {
        return NO;
    }
    return YES;
}

static void iBaalClearFolderContents(NSString *dirPath, NSInteger maxAgeMinutes) {
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:dirPath isDirectory:&isDir] || !isDir) {
        return;
    }

    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dirPath error:nil];
    if (!items || items.count == 0) {
        return;
    }

    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-(NSTimeInterval)(maxAgeMinutes * 60)];
    for (NSString *item in items) {
        NSString *fullPath = [dirPath stringByAppendingPathComponent:item];
        NSDictionary<NSFileAttributeKey, id> *attrs = [fm attributesOfItemAtPath:fullPath error:nil];
        if (!iBaalIsSafeToClearEntry(fullPath, attrs, cutoff)) {
            continue;
        }
        [fm removeItemAtPath:fullPath error:nil];
    }
}

static void iBaalAutoClearWhatsAppCacheAndLogs(void) {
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
        if (containerRoot.length > 0) {
            [roots addObject:containerRoot];
        }
    }

    NSArray<NSString *> *subpaths = @[
        @"Documents/AppGroup/Logs",
        @"Documents/AppGroup/Library/Caches"
    ];

    NSMutableSet<NSString *> *visited = [NSMutableSet set];
    for (NSString *root in roots) {
        for (NSString *sub in subpaths) {
            NSString *target = [[root stringByAppendingPathComponent:sub] stringByStandardizingPath];
            if (![visited containsObject:target]) {
                [visited addObject:target];
                iBaalClearFolderContents(target, 15);
            }
        }
    }

    @autoreleasepool {
        [[NSURLCache sharedURLCache] removeAllCachedResponses];
    }
}

@interface CustomBackgroundManager : NSObject
@property (nonatomic, strong) AVAudioPlayer *silentPlayer;
@property (nonatomic, strong) NSTimer *dutyTimer;
@property (nonatomic, assign) BOOL isInBackground;
@property (nonatomic, assign) BOOL isSessionConfigured;
+ (instancetype)sharedInstance;
- (void)handleEnterBackground;
- (void)handleForeground;
- (void)triggerPulse;
- (NSData *)createSilentWavData;
@end

@implementation CustomBackgroundManager

+ (instancetype)sharedInstance {
    static CustomBackgroundManager *sharedInstance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedInstance = [[CustomBackgroundManager alloc] init];
    });
    return sharedInstance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _isInBackground = NO;
        _isSessionConfigured = NO;
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleEnterBackground)
                                                     name:UIApplicationDidEnterBackgroundNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleForeground)
                                                     name:UIApplicationDidBecomeActiveNotification
                                                   object:nil];
    }
    return self;
}

- (NSData *)createSilentWavData {
    return iBaalBuildSilentWavData();
}

- (void)handleEnterBackground {
    self.isInBackground = YES;
    // Run file cleanup off the main thread after a slight delay so background transition stays responsive
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        iBaalAutoClearWhatsAppCacheAndLogs();
    });

    if (!self.dutyTimer) {
        NSTimer *t = [NSTimer scheduledTimerWithTimeInterval:25.0
                                                      target:self
                                                    selector:@selector(triggerPulse)
                                                    userInfo:nil
                                                     repeats:YES];
        t.tolerance = 3.0;
        self.dutyTimer = t;
    }
    [self triggerPulse];
}

- (void)handleForeground {
    self.isInBackground = NO;
    if (self.dutyTimer) {
        [self.dutyTimer invalidate];
        self.dutyTimer = nil;
    }
    if (self.silentPlayer && self.silentPlayer.isPlaying) {
        [self.silentPlayer pause];
    }
}

- (void)triggerPulse {
    if (!self.isInBackground) return;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *err = nil;
    if (!self.isSessionConfigured) {
        [session setCategory:AVAudioSessionCategoryPlayback
                 withOptions:AVAudioSessionCategoryOptionMixWithOthers
                       error:&err];
        [session setActive:YES error:&err];
        self.isSessionConfigured = YES;
    }
    if (!self.silentPlayer) {
        AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithData:[self createSilentWavData] error:&err];
        if (player) {
            player.numberOfLoops = -1;
            player.volume = 0.0f;
            self.silentPlayer = player;
        }
    }
    if (self.silentPlayer && !self.silentPlayer.isPlaying) {
        [self.silentPlayer play];
    }
}

@end

// Preserve original AVAudioSession category/options without mutating or crashing caller audio routes
static BOOL (*orig_setCategory_error)(id, SEL, id, NSError **);
static BOOL hook_setCategory_error(id self, SEL _cmd, id category, NSError **error) {
    if (!orig_setCategory_error) return NO;
    return orig_setCategory_error(self, _cmd, category, error);
}

static BOOL (*orig_setCategory_options_error)(id, SEL, id, NSUInteger, NSError **);
static BOOL hook_setCategory_options_error(id self, SEL _cmd, id category, NSUInteger options, NSError **error) {
    if (!orig_setCategory_options_error) return NO;
    return orig_setCategory_options_error(self, _cmd, category, options, error);
}

static BOOL (*orig_setCategory_mode_options_error)(id, SEL, id, id, NSUInteger, NSError **);
static BOOL hook_setCategory_mode_options_error(id self, SEL _cmd, id category, id mode, NSUInteger options, NSError **error) {
    if (!orig_setCategory_mode_options_error) return NO;
    return orig_setCategory_mode_options_error(self, _cmd, category, mode, options, error);
}

static void initBackgroundProcessMix(void) {
    Class cls = [AVAudioSession class];
    Method m1 = class_getInstanceMethod(cls, @selector(setCategory:error:));
    if (m1) {
        orig_setCategory_error = (BOOL (*)(id, SEL, id, NSError **))method_getImplementation(m1);
        method_setImplementation(m1, (IMP)hook_setCategory_error);
    }
    Method m2 = class_getInstanceMethod(cls, @selector(setCategory:withOptions:error:));
    if (m2) {
        orig_setCategory_options_error = (BOOL (*)(id, SEL, id, NSUInteger, NSError **))method_getImplementation(m2);
        method_setImplementation(m2, (IMP)hook_setCategory_options_error);
    }
    Method m3 = class_getInstanceMethod(cls, @selector(setCategory:mode:options:error:));
    if (m3) {
        orig_setCategory_mode_options_error = (BOOL (*)(id, SEL, id, id, NSUInteger, NSError **))method_getImplementation(m3);
        method_setImplementation(m3, (IMP)hook_setCategory_mode_options_error);
    }
    (void)[CustomBackgroundManager sharedInstance];
}

__attribute__((constructor))
static void iBaalEntryConstructor(void) {
    initBackgroundProcessMix();
}
