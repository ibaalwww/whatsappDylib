#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>

static BOOL (*orig_setCategory_error)(id, SEL, NSString *, NSError **);
static BOOL (*orig_setCategory_options_error)(id, SEL, NSString *, AVAudioSessionCategoryOptions, NSError **);
static BOOL (*orig_setCategory_mode_options_error)(id, SEL, NSString *, NSString *, AVAudioSessionCategoryOptions, NSError **);

@interface CustomBackgroundManager : NSObject
@property (nonatomic, strong) AVAudioPlayer *silentPlayer;
@property (nonatomic, strong) NSTimer *dutyTimer;
@property (nonatomic, strong) NSDate *backgroundStartTime;
@property (nonatomic, assign) BOOL isInBackground;
@property (nonatomic, assign) BOOL isSessionConfigured;
+ (instancetype)sharedInstance;
- (void)stopImmediatelyForCall;
@end

static AVAudioSessionCategoryOptions sanitizeOptions(NSString *category, AVAudioSessionCategoryOptions options) {
    if ([category isEqualToString:AVAudioSessionCategoryPlayAndRecord]) {
        return options;
    }
    return (options | AVAudioSessionCategoryOptionMixWithOthers) & ~AVAudioSessionCategoryOptionDuckOthers;
}

static BOOL hook_setCategory_error(id self, SEL _cmd, NSString *category, NSError **outError) {
    if ([category isEqualToString:AVAudioSessionCategoryPlayAndRecord]) {
        [[CustomBackgroundManager sharedInstance] stopImmediatelyForCall];
        return orig_setCategory_error(self, _cmd, category, outError);
    }
    return orig_setCategory_options_error(self, @selector(setCategory:withOptions:error:), category, AVAudioSessionCategoryOptionMixWithOthers, outError);
}

static BOOL hook_setCategory_options_error(id self, SEL _cmd, NSString *category, AVAudioSessionCategoryOptions options, NSError **outError) {
    if ([category isEqualToString:AVAudioSessionCategoryPlayAndRecord]) {
        [[CustomBackgroundManager sharedInstance] stopImmediatelyForCall];
    }
    return orig_setCategory_options_error(self, _cmd, category, sanitizeOptions(category, options), outError);
}

static BOOL hook_setCategory_mode_options_error(id self, SEL _cmd, NSString *category, NSString *mode, AVAudioSessionCategoryOptions options, NSError **outError) {
    if ([category isEqualToString:AVAudioSessionCategoryPlayAndRecord]) {
        [[CustomBackgroundManager sharedInstance] stopImmediatelyForCall];
    }
    return orig_setCategory_mode_options_error(self, _cmd, category, mode, sanitizeOptions(category, options), outError);
}

@implementation CustomBackgroundManager

+ (instancetype)sharedInstance {
    static CustomBackgroundManager *sharedInstance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedInstance = [[self alloc] init];
    });
    return sharedInstance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self
               selector:@selector(handleEnterBackground)
                   name:UIApplicationDidEnterBackgroundNotification
                 object:nil];
        [nc addObserver:self
               selector:@selector(handleForeground)
                   name:UIApplicationDidBecomeActiveNotification
                 object:nil];
        [nc addObserver:self
               selector:@selector(handleAudioInterruption:)
                   name:AVAudioSessionInterruptionNotification
                 object:nil];
    }
    return self;
}

- (void)stopImmediatelyForCall {
    self.isSessionConfigured = NO;
    [self.dutyTimer invalidate];
    self.dutyTimer = nil;
    if (self.silentPlayer.isPlaying) {
        [self.silentPlayer stop];
    }
}

- (void)handleAudioInterruption:(NSNotification *)note {
    NSUInteger type = [note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
    if (type == AVAudioSessionInterruptionTypeBegan) {
        [self stopImmediatelyForCall];
    }
}

- (void)handleForeground {
    self.isInBackground = NO;
    self.isSessionConfigured = NO;
    self.backgroundStartTime = nil;
    [self.dutyTimer invalidate];
    self.dutyTimer = nil;
    if (self.silentPlayer.isPlaying) {
        [self.silentPlayer pause];
    }
}

- (void)handleEnterBackground {
    self.isInBackground = YES;
    self.isSessionConfigured = NO;
    self.backgroundStartTime = [NSDate date];
    [self triggerPulse];

    [self.dutyTimer invalidate];
    self.dutyTimer = [NSTimer scheduledTimerWithTimeInterval:25.0
                                                      target:self
                                                    selector:@selector(triggerPulse)
                                                    userInfo:nil
                                                     repeats:YES];
    self.dutyTimer.tolerance = 2.0;
}

- (void)triggerPulse {
    if (!self.isInBackground) return;

    if ([[NSProcessInfo processInfo] isLowPowerModeEnabled]) {
        if (self.silentPlayer.isPlaying) [self.silentPlayer pause];
        return;
    }

    if (self.backgroundStartTime && [[NSDate date] timeIntervalSinceDate:self.backgroundStartTime] > 1800.0) {
        [self.dutyTimer invalidate];
        self.dutyTimer = nil;
        if (self.silentPlayer.isPlaying) [self.silentPlayer pause];
        return;
    }

    AVAudioSession *session = [AVAudioSession sharedInstance];
    if ([session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord]) {
        [self stopImmediatelyForCall];
        return;
    }

    if (!self.isSessionConfigured) {
        [session setCategory:AVAudioSessionCategoryPlayback
                 withOptions:AVAudioSessionCategoryOptionMixWithOthers
                       error:nil];
        [session setActive:YES error:nil];
        self.isSessionConfigured = YES;
    }

    if (!self.silentPlayer) {
        NSData *wavData = [self createSilentWavData];
        self.silentPlayer = [[AVAudioPlayer alloc] initWithData:wavData error:nil];
        self.silentPlayer.numberOfLoops = -1;
        self.silentPlayer.volume = 0.0;
    }

    if (!self.silentPlayer.isPlaying) {
        [self.silentPlayer play];
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self.isInBackground && self.silentPlayer.isPlaying) {
            [self.silentPlayer pause];
        }
    });
}

- (NSData *)createSilentWavData {
    int sampleRate = 8000;
    int numSamples = sampleRate * 3;
    int dataSize = numSamples * 2;
    int fileSize = 36 + dataSize;
    NSMutableData *data = [NSMutableData dataWithCapacity:44 + dataSize];

    uint8_t header[44] = {
        'R','I','F','F', fileSize & 0xff, (fileSize >> 8) & 0xff, (fileSize >> 16) & 0xff, (fileSize >> 24) & 0xff,
        'W','A','V','E', 'f','m','t',' ', 16, 0, 0, 0, 1, 0, 1, 0,
        sampleRate & 0xff, (sampleRate >> 8) & 0xff, 0, 0,
        (sampleRate * 2) & 0xff, ((sampleRate * 2) >> 8) & 0xff, 0, 0,
        2, 0, 16, 0, 'd','a','t','a',
        dataSize & 0xff, (dataSize >> 8) & 0xff, (dataSize >> 16) & 0xff, (dataSize >> 24) & 0xff
    };
    [data appendBytes:header length:44];
    [data increaseLengthBy:dataSize];
    return data;
}

@end

__attribute__((constructor))
static void initBackgroundProcessMix(void) {
    Class cls = [AVAudioSession class];

    Method m1 = class_getInstanceMethod(cls, @selector(setCategory:error:));
    orig_setCategory_error = (BOOL (*)(id, SEL, NSString *, NSError **))method_getImplementation(m1);

    Method m2 = class_getInstanceMethod(cls, @selector(setCategory:withOptions:error:));
    orig_setCategory_options_error = (BOOL (*)(id, SEL, NSString *, AVAudioSessionCategoryOptions, NSError **))method_getImplementation(m2);

    Method m3 = class_getInstanceMethod(cls, @selector(setCategory:mode:options:error:));
    orig_setCategory_mode_options_error = (BOOL (*)(id, SEL, NSString *, NSString *, AVAudioSessionCategoryOptions, NSError **))method_getImplementation(m3);

    method_setImplementation(m1, (IMP)hook_setCategory_error);
    method_setImplementation(m2, (IMP)hook_setCategory_options_error);
    method_setImplementation(m3, (IMP)hook_setCategory_mode_options_error);

    [CustomBackgroundManager sharedInstance];
}
