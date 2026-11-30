#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>

static BOOL (*orig_setCategory_error)(id, SEL, AVAudioSessionCategory, NSError **);
static BOOL (*orig_setCategory_options_error)(id, SEL, AVAudioSessionCategory, AVAudioSessionCategoryOptions, NSError **);
static BOOL (*orig_setCategory_mode_options_error)(id, SEL, AVAudioSessionCategory, AVAudioSessionMode, AVAudioSessionCategoryOptions, NSError **);

// Pengecualian untuk panggilan VoIP (PlayAndRecord) agar mikrofon & speaker tidak terganggu,
// sementara kategori Playback dipaksa MixWithOthers dan bebas DuckOthers.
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

@interface CustomBackgroundManager : NSObject
@property (nonatomic, strong) AVAudioEngine *audioEngine;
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
                                                 selector:@selector(handleEnterBackground)
                                                     name:UIApplicationWillResignActiveNotification
                                                   object:nil];
    }
    return self;
}

- (void)handleEnterBackground {
    [self startAudioSession];
    [self playSilentAudio];
}

- (void)startAudioSession {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    // Jangan timpa sesi jika WhatsApp sedang melakukan panggilan (PlayAndRecord)
    if ([session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord]) {
        return;
    }
    [session setCategory:AVAudioSessionCategoryPlayback
             withOptions:AVAudioSessionCategoryOptionMixWithOthers
                   error:nil];
    [session setActive:YES error:nil];
}

- (void)playSilentAudio {
    if (self.audioEngine.isRunning) return;

    self.audioEngine = [[AVAudioEngine alloc] init];
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:1];

    AVAudioSourceNode *sourceNode = [[AVAudioSourceNode alloc] initWithRenderBlock:^OSStatus(BOOL *isSilence, const AudioTimeStamp *timestamp, AVAudioFrameCount frameCount, AudioBufferList *outputData) {
        *isSilence = YES;
        for (UInt32 i = 0; i < outputData->mNumberBuffers; i++) {
            memset(outputData->mBuffers[i].mData, 0, outputData->mBuffers[i].mDataByteSize);
        }
        return noErr;
    }];

    [self.audioEngine attachNode:sourceNode];
    [self.audioEngine connect:sourceNode to:self.audioEngine.outputNode format:format];
    [self.audioEngine startAndReturnError:nil];
}

@end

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
