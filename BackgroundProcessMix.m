#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>

static BOOL (*orig_setCategory_error)(id, SEL, AVAudioSessionCategory, NSError **);
static BOOL (*orig_setCategory_options_error)(id, SEL, AVAudioSessionCategory, AVAudioSessionCategoryOptions, NSError **);
static BOOL (*orig_setCategory_mode_options_error)(id, SEL, AVAudioSessionCategory, AVAudioSessionMode, AVAudioSessionCategoryOptions, NSError **);

// 1. Pengecualian untuk panggilan VoIP (PlayAndRecord) & pencegahan pause/ducking musik
static AVAudioSessionCategoryOptions sanitizeOptions(AVAudioSessionCategory category, AVAudioSessionCategoryOptions options) {
    if ([category isEqualToString:AVAudioSessionCategoryPlayAndRecord]) {
        return options;
    }
    return (options | AVAudioSessionCategoryOptionMixWithOthers) & ~AVAudioSessionCategoryOptionDuckOthers;
}

static BOOL hook_setCategory_error(id self, SEL _cmd, AVAudioSessionCategory category, NSError **outError) {
    if ([category isEqualToString:AVAudioSessionCategoryPlayAndRecord]) {
        return orig_setCategory_error(self, _cmd, category, outError);
    }
    return orig_setCategory_options_error(self, @selector(setCategory:withOptions:error:), category, AVAudioSessionCategoryOptionMixWithOthers, outError);
}

static BOOL hook_setCategory_options_error(id self, SEL _cmd, AVAudioSessionCategory category, AVAudioSessionCategoryOptions options, NSError **outError) {
    return orig_setCategory_options_error(self, _cmd, category, sanitizeOptions(category, options), outError);
}

static BOOL hook_setCategory_mode_options_error(id self, SEL _cmd, AVAudioSessionCategory category, AVAudioSessionMode mode, AVAudioSessionCategoryOptions options, NSError **outError) {
    return orig_setCategory_mode_options_error(self, _cmd, category, mode, sanitizeOptions(category, options), outError);
}

// 2. Keep-Alive Hemat Baterai menggunakan AVAudioPlayer 8 kHz Mono
@interface CustomBackgroundManager : NSObject
@property (nonatomic, strong) AVAudioPlayer *silentPlayer;
+ (instancetype)sharedInstance;
@end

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

- (void)handleForeground {
    if (self.silentPlayer.isPlaying) {
        [self.silentPlayer pause];
    }
}

- (void)handleEnterBackground {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    if ([session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord]) {
        return;
    }

    [session setCategory:AVAudioSessionCategoryPlayback
             withOptions:AVAudioSessionCategoryOptionMixWithOthers
                   error:nil];
    [session setActive:YES error:nil];

    if (!self.silentPlayer) {
        NSData *wavData = [self createSilentWavData];
        self.silentPlayer = [[AVAudioPlayer alloc] initWithData:wavData error:nil];
        self.silentPlayer.numberOfLoops = -1;
        self.silentPlayer.volume = 0.0;
    }

    if (!self.silentPlayer.isPlaying) {
        [self.silentPlayer play];
    }
}

// Membuat buffer WAV senyap 8000 Hz mono durasi 2 detik di memori
- (NSData *)createSilentWavData {
    int sampleRate = 8000;
    int numSamples = sampleRate * 2;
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

// 3. Entry Point saat WhatsApp dijalankan
__attribute__((constructor))
static void initBackgroundProcessMix(void) {
    Class cls = [AVAudioSession class];

    Method m1 = class_getInstanceMethod(cls, @selector(setCategory:error:));
    orig_setCategory_error = (void *)method_getImplementation(m1);

    Method m2 = class_getInstanceMethod(cls, @selector(setCategory:withOptions:error:));
    orig_setCategory_options_error = (void *)method_getImplementation(m2);

    Method m3 = class_getInstanceMethod(cls, @selector(setCategory:mode:options:error:));
    orig_setCategory_mode_options_error = (void *)method_getImplementation(m3);

    method_setImplementation(m1, (IMP)hook_setCategory_error);
    method_setImplementation(m2, (IMP)hook_setCategory_options_error);
    method_setImplementation(m3, (IMP)hook_setCategory_mode_options_error);

    [CustomBackgroundManager sharedInstance];
}
