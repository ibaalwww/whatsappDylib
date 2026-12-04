#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>

static AVAudioEngine *bgEngine = nil;
static AVAudioPlayerNode *bgPlayer = nil;
static AVAudioPCMBuffer *silentBuffer = nil;
static UIBackgroundTaskIdentifier bgTask = 0;
static BOOL isInCall = NO;

static void stopSilentKeepAlive(void) {
    if (bgPlayer && bgPlayer.isPlaying) {
        [bgPlayer stop];
    }
    if (bgEngine && bgEngine.isRunning) {
        [bgEngine stop];
    }
}

static void startSilentKeepAlive(void) {
    if (isInCall) return;

    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *error = nil;

    // Gunakan Playback + MixWithOthers agar tidak mematikan musik/video lain dan tidak dibekukan iOS
    [session setCategory:AVAudioSessionCategoryPlayback
             withOptions:AVAudioSessionCategoryOptionMixWithOthers
                   error:&error];
    [session setActive:YES error:&error];

    if (!bgEngine) {
        bgEngine = [[AVAudioEngine alloc] init];
        bgPlayer = [[AVAudioPlayerNode alloc] init];
        [bgEngine attachNode:bgPlayer];

        // Format audio paling ringan (8000 Hz Mono) agar konsumsi CPU & baterai mendekati 0%
        AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:8000.0 channels:1];
        [bgEngine connect:bgPlayer to:bgEngine.mainMixerNode format:format];
        bgEngine.mainMixerNode.outputVolume = 0.0001f;

        AVAudioFrameCount frameCount = 8000 * 2; // Buffer 2 detik berulang
        silentBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frameCount];
        silentBuffer.frameLength = frameCount;
        memset(silentBuffer.floatChannelData[0], 0, frameCount * sizeof(float));
    }

    if (!bgEngine.isRunning) {
        [bgEngine startAndReturnError:&error];
    }

    if (!bgPlayer.isPlaying && silentBuffer) {
        [bgPlayer scheduleBuffer:silentBuffer atTime:nil options:AVAudioPlayerNodeBufferLoops completionHandler:nil];
        [bgPlayer play];
    }
}

static void renewBackgroundTask(void) {
    UIApplication *app = [UIApplication sharedApplication];
    if (bgTask != UIBackgroundTaskInvalid) {
        [app endBackgroundTask:bgTask];
        bgTask = UIBackgroundTaskInvalid;
    }
    bgTask = [app beginBackgroundTaskWithName:@"WAKeepAlive" expirationHandler:^{
        [app endBackgroundTask:bgTask];
        bgTask = UIBackgroundTaskInvalid;
    }];
}

__attribute__((constructor))
static void initBackgroundProcessFix(void) {
    bgTask = UIBackgroundTaskInvalid;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];

    [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        isInCall = NO;
        // Saat aplikasi di depan layar, matikan engine audio agar hemat daya 100%
        stopSilentKeepAlive();
    }];

    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        renewBackgroundTask();
        startSilentKeepAlive();
    }];

    // Lepas sesi audio otomatis saat ada telepon masuk/keluar agar suara tidak bentrok
    [nc addObserverForName:AVAudioSessionInterruptionNotification
                    object:[AVAudioSession sharedInstance]
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        NSUInteger type = [note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
        if (type == AVAudioSessionInterruptionTypeBegan) {
            isInCall = YES;
            stopSilentKeepAlive();
        } else if (type == AVAudioSessionInterruptionTypeEnded) {
            isInCall = NO;
            if ([UIApplication sharedApplication].applicationState == UIApplicationStateBackground) {
                startSilentKeepAlive();
            }
        }
    }];

    // Pulihkan otomatis jika media services di-reset oleh iOS
    [nc addObserverForName:AVAudioSessionMediaServicesWereResetNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        bgEngine = nil;
        bgPlayer = nil;
        if ([UIApplication sharedApplication].applicationState == UIApplicationStateBackground) {
            startSilentKeepAlive();
        }
    }];
}
