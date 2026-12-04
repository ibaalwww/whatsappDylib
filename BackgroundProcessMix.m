#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>

static AVAudioEngine *bgEngine = nil;
static AVAudioPlayerNode *bgPlayer = nil;
static AVAudioPCMBuffer *silentBuffer = nil;
static UIBackgroundTaskIdentifier bgTask = 0;
static BOOL isInCall = NO;
static dispatch_queue_t audioKeepAliveQueue = nil;

static BOOL isBatterySafeForKeepAlive(void) {
    UIDevice *device = [UIDevice currentDevice];
    if (!device.batteryMonitoringEnabled) {
        device.batteryMonitoringEnabled = YES;
    }
    if ([NSProcessInfo processInfo].isLowPowerModeEnabled) {
        return NO;
    }
    float level = device.batteryLevel;
    if (level >= 0.0f && level <= 0.20f) {
        return NO;
    }
    return YES;
}

static void stopSilentKeepAlive(void) {
    if (!audioKeepAliveQueue) return;
    dispatch_async(audioKeepAliveQueue, ^{
        if (bgPlayer && bgPlayer.isPlaying) {
            [bgPlayer stop];
        }
        if (bgEngine && bgEngine.isRunning) {
            [bgEngine stop];
        }
    });
}

static void startSilentKeepAlive(void) {
    if (!audioKeepAliveQueue) return;
    dispatch_async(audioKeepAliveQueue, ^{
        if (isInCall || !isBatterySafeForKeepAlive()) {
            if (bgPlayer && bgPlayer.isPlaying) [bgPlayer stop];
            if (bgEngine && bgEngine.isRunning) [bgEngine stop];
            return;
        }

        AVAudioSession *session = [AVAudioSession sharedInstance];
        NSError *error = nil;

        [session setCategory:AVAudioSessionCategoryPlayback
                 withOptions:AVAudioSessionCategoryOptionMixWithOthers
                       error:&error];
        [session setActive:YES error:&error];

        if (!bgEngine) {
            bgEngine = [[AVAudioEngine alloc] init];
            bgPlayer = [[AVAudioPlayerNode alloc] init];
            [bgEngine attachNode:bgPlayer];

            AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:8000.0 channels:1];
            [bgEngine connect:bgPlayer to:bgEngine.mainMixerNode format:format];
            bgEngine.mainMixerNode.outputVolume = 0.0001f;

            AVAudioFrameCount frameCount = 8000 * 5;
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
    });
}

static void renewBackgroundTask(void) {
    UIApplication *app = [UIApplication sharedApplication];
    if (bgTask != UIBackgroundTaskInvalid) {
        [app endBackgroundTask:bgTask];
        bgTask = UIBackgroundTaskInvalid;
    }
    if (!isBatterySafeForKeepAlive()) return;

    bgTask = [app beginBackgroundTaskWithName:@"WAKeepAlive" expirationHandler:^{
        [app endBackgroundTask:bgTask];
        bgTask = UIBackgroundTaskInvalid;
    }];
}

__attribute__((constructor))
static void initBackgroundProcessFix(void) {
    bgTask = UIBackgroundTaskInvalid;
    audioKeepAliveQueue = dispatch_queue_create("com.ibaal.bgkeepalive", DISPATCH_QUEUE_SERIAL);
    [UIDevice currentDevice].batteryMonitoringEnabled = YES;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];

    [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        isInCall = NO;
        stopSilentKeepAlive();
    }];

    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        renewBackgroundTask();
        startSilentKeepAlive();
    }];

    [nc addObserverForName:UIDeviceBatteryLevelDidChangeNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        if (!isBatterySafeForKeepAlive()) {
            stopSilentKeepAlive();
        }
    }];

    [nc addObserverForName:NSProcessInfoPowerStateDidChangeNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        if (!isBatterySafeForKeepAlive()) {
            stopSilentKeepAlive();
        } else if ([UIApplication sharedApplication].applicationState == UIApplicationStateBackground) {
            startSilentKeepAlive();
        }
    }];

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

    [nc addObserverForName:AVAudioSessionMediaServicesWereResetNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification * _Nonnull note) {
        dispatch_async(audioKeepAliveQueue, ^{
            bgEngine = nil;
            bgPlayer = nil;
        });
        if ([UIApplication sharedApplication].applicationState == UIApplicationStateBackground) {
            startSilentKeepAlive();
        }
    }];
}
