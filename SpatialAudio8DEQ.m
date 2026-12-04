#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <MediaToolbox/MediaToolbox.h>
#import <AudioToolbox/AudioToolbox.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>
#import <math.h>
#import <string.h>
#import <stdint.h>

#define MAX_EQ_BANDS 16

typedef NS_ENUM(NSInteger, AudioEQPresetMode) {
    AudioEQPresetModeOff = 0,
    AudioEQPresetModeBassClarity = 1,
    AudioEQPresetModeSpatial8D = 2,
    AudioEQPresetModeCustomLua = 3
};

typedef enum {
    BandTypePeaking = 0,
    BandTypeLowShelf = 1,
    BandTypeHighShelf = 2
} EqBandType;

typedef struct {
    EqBandType type;
    float freq;
    float gain;
    float q;
    float b0, b1, b2, a1, a2;
    float x1[2], x2[2], y1[2], y2[2];
} BiquadBand;

static volatile AudioEQPresetMode g_audioMode = AudioEQPresetModeSpatial8D;
static float g_orbitPhase = 0.0f;
static float g_orbitDurationSec = 5.5f;
static float g_preampLinear = 0.90f;
static BOOL g_luaSpatial8D = YES;
static char g_customPresetName[64] = "Custom Lua";

static BiquadBand g_bands[MAX_EQ_BANDS];
static volatile int g_bandCount = 0;
static float g_currentSampleRate = 44100.0f;

static float g_headShadowL = 0.0f;
static float g_headShadowR = 0.0f;
static float g_reverbBufL[2048];
static float g_reverbBufR[2048];
static int g_reverbIdx = 0;

static void computeBiquadCoeff(BiquadBand *b, float fs) {
    if (fs <= 0.0f) fs = 44100.0f;
    float freq = fmaxf(20.0f, fminf(b->freq, fs * 0.45f));
    float q = fmaxf(0.1f, b->q);
    float A = powf(10.0f, b->gain / 40.0f);
    float w0 = 2.0f * (float)M_PI * freq / fs;
    float cosw0 = cosf(w0);
    float sinw0 = sinf(w0);
    float alpha = sinw0 / (2.0f * q);

    float b0 = 1, b1 = 0, b2 = 0, a0 = 1, a1 = 0, a2 = 0;

    if (b->type == BandTypeLowShelf) {
        float twoSqrtAAlpha = 2.0f * sqrtf(A) * alpha;
        a0 = (A + 1.0f) + (A - 1.0f) * cosw0 + twoSqrtAAlpha;
        b0 = A * ((A + 1.0f) - (A - 1.0f) * cosw0 + twoSqrtAAlpha);
        b1 = 2.0f * A * ((A - 1.0f) - (A + 1.0f) * cosw0);
        b2 = A * ((A + 1.0f) - (A - 1.0f) * cosw0 - twoSqrtAAlpha);
        a1 = -2.0f * ((A - 1.0f) + (A + 1.0f) * cosw0);
        a2 = (A + 1.0f) + (A - 1.0f) * cosw0 - twoSqrtAAlpha;
    } else if (b->type == BandTypeHighShelf) {
        float twoSqrtAAlpha = 2.0f * sqrtf(A) * alpha;
        a0 = (A + 1.0f) - (A - 1.0f) * cosw0 + twoSqrtAAlpha;
        b0 = A * ((A + 1.0f) + (A - 1.0f) * cosw0 + twoSqrtAAlpha);
        b1 = -2.0f * A * ((A - 1.0f) + (A + 1.0f) * cosw0);
        b2 = A * ((A + 1.0f) + (A - 1.0f) * cosw0 - twoSqrtAAlpha);
        a1 = 2.0f * ((A - 1.0f) - (A + 1.0f) * cosw0);
        a2 = (A + 1.0f) - (A - 1.0f) * cosw0 - twoSqrtAAlpha;
    } else {
        a0 = 1.0f + alpha / A;
        b0 = 1.0f + alpha * A;
        b1 = -2.0f * cosw0;
        b2 = 1.0f - alpha * A;
        a1 = -2.0f * cosw0;
        a2 = 1.0f - alpha / A;
    }

    b->b0 = b0 / a0;
    b->b1 = b1 / a0;
    b->b2 = b2 / a0;
    b->a1 = a1 / a0;
    b->a2 = a2 / a0;
}

static void loadDefaultBuiltInBands(float fs) {
    g_bandCount = 0;
    g_preampLinear = 0.90f;
    g_orbitDurationSec = 5.5f;

    memset(g_bands, 0, sizeof(g_bands));
    g_bands[0] = (BiquadBand){ .type = BandTypeLowShelf,  .freq = 90.0f,   .gain = 8.5f, .q = 0.71f };
    g_bands[1] = (BiquadBand){ .type = BandTypeHighShelf, .freq = 9000.0f, .gain = 4.5f, .q = 0.71f };
    computeBiquadCoeff(&g_bands[0], fs);
    computeBiquadCoeff(&g_bands[1], fs);
    g_bandCount = 2;
}

static BOOL parseAndApplyLuaFile(NSString *filePath, float fs) {
    NSError *err = nil;
    NSString *raw = [NSString stringWithContentsOfFile:filePath encoding:NSUTF8StringEncoding error:&err];
    if (err || raw.length == 0) return NO;

    NSRegularExpression *commentRegex = [NSRegularExpression regularExpressionWithPattern:@"--.*" options:0 error:nil];
    NSString *clean = [commentRegex stringByReplacingMatchesInString:raw options:0 range:NSMakeRange(0, raw.length) withTemplate:@""];

    NSRegularExpression *nameRegex = [NSRegularExpression regularExpressionWithPattern:@"name\\s*=\\s*[\"']([^\"']+)[\"']" options:NSRegularExpressionCaseInsensitive error:nil];
    NSTextCheckingResult *nameMatch = [nameRegex firstMatchInString:clean options:0 range:NSMakeRange(0, clean.length)];
    if (nameMatch && nameMatch.numberOfRanges > 1) {
        NSString *pName = [clean substringWithRange:[nameMatch rangeAtIndex:1]];
        strncpy(g_customPresetName, pName.UTF8String, sizeof(g_customPresetName) - 1);
        g_customPresetName[sizeof(g_customPresetName) - 1] = '\0';
    } else {
        strncpy(g_customPresetName, filePath.lastPathComponent.UTF8String, sizeof(g_customPresetName) - 1);
    }

    float preampDB = 0.0f;
    NSRegularExpression *preampRegex = [NSRegularExpression regularExpressionWithPattern:@"preamp\\s*=\\s*([-+]?[0-9]*\\.?[0-9]+)" options:NSRegularExpressionCaseInsensitive error:nil];
    NSTextCheckingResult *preampMatch = [preampRegex firstMatchInString:clean options:0 range:NSMakeRange(0, clean.length)];
    if (preampMatch && preampMatch.numberOfRanges > 1) {
        preampDB = [[clean substringWithRange:[preampMatch rangeAtIndex:1]] floatValue];
    }

    BOOL spatial = NO;
    NSRegularExpression *spatRegex = [NSRegularExpression regularExpressionWithPattern:@"spatial_8d\\s*=\\s*(true|false)" options:NSRegularExpressionCaseInsensitive error:nil];
    NSTextCheckingResult *spatMatch = [spatRegex firstMatchInString:clean options:0 range:NSMakeRange(0, clean.length)];
    if (spatMatch && spatMatch.numberOfRanges > 1) {
        spatial = [[[clean substringWithRange:[spatMatch rangeAtIndex:1]] lowercaseString] isEqualToString:@"true"];
    }

    float orbit = 5.5f;
    NSRegularExpression *orbRegex = [NSRegularExpression regularExpressionWithPattern:@"orbit_speed\\s*=\\s*([0-9]*\\.?[0-9]+)" options:NSRegularExpressionCaseInsensitive error:nil];
    NSTextCheckingResult *orbMatch = [orbRegex firstMatchInString:clean options:0 range:NSMakeRange(0, clean.length)];
    if (orbMatch && orbMatch.numberOfRanges > 1) {
        orbit = fmaxf(1.5f, [[clean substringWithRange:[orbMatch rangeAtIndex:1]] floatValue]);
    }

    NSRegularExpression *blockRegex = [NSRegularExpression regularExpressionWithPattern:@"\\{[^{}]*freq\\s*=[^{}]*\\}" options:NSRegularExpressionCaseInsensitive error:nil];
    NSArray<NSTextCheckingResult *> *blocks = [blockRegex matchesInString:clean options:0 range:NSMakeRange(0, clean.length)];
    if (blocks.count == 0) return NO;

    BiquadBand tempBands[MAX_EQ_BANDS];
    memset(tempBands, 0, sizeof(tempBands));
    int count = 0;

    NSRegularExpression *freqRe = [NSRegularExpression regularExpressionWithPattern:@"freq\\s*=\\s*([0-9]*\\.?[0-9]+)" options:NSRegularExpressionCaseInsensitive error:nil];
    NSRegularExpression *gainRe = [NSRegularExpression regularExpressionWithPattern:@"gain\\s*=\\s*([-+]?[0-9]*\\.?[0-9]+)" options:NSRegularExpressionCaseInsensitive error:nil];
    NSRegularExpression *qRe    = [NSRegularExpression regularExpressionWithPattern:@"q\\s*=\\s*([0-9]*\\.?[0-9]+)" options:NSRegularExpressionCaseInsensitive error:nil];
    NSRegularExpression *typeRe = [NSRegularExpression regularExpressionWithPattern:@"type\\s*=\\s*[\"']([^\"']+)[\"']" options:NSRegularExpressionCaseInsensitive error:nil];

    for (NSTextCheckingResult *blk in blocks) {
        if (count >= MAX_EQ_BANDS) break;
        NSString *sub = [clean substringWithRange:blk.range];
        NSTextCheckingResult *fM = [freqRe firstMatchInString:sub options:0 range:NSMakeRange(0, sub.length)];
        NSTextCheckingResult *gM = [gainRe firstMatchInString:sub options:0 range:NSMakeRange(0, sub.length)];
        if (!fM || !gM) continue;

        float fVal = [[sub substringWithRange:[fM rangeAtIndex:1]] floatValue];
        float gVal = [[sub substringWithRange:[gM rangeAtIndex:1]] floatValue];
        float qVal = 1.41f;
        EqBandType bType = BandTypePeaking;

        NSTextCheckingResult *qM = [qRe firstMatchInString:sub options:0 range:NSMakeRange(0, sub.length)];
        if (qM) qVal = [[sub substringWithRange:[qM rangeAtIndex:1]] floatValue];

        NSTextCheckingResult *tM = [typeRe firstMatchInString:sub options:0 range:NSMakeRange(0, sub.length)];
        if (tM) {
            NSString *tStr = [[sub substringWithRange:[tM rangeAtIndex:1]] lowercaseString];
            if ([tStr containsString:@"low"]) bType = BandTypeLowShelf;
            else if ([tStr containsString:@"high"]) bType = BandTypeHighShelf;
        }

        tempBands[count].type = bType;
        tempBands[count].freq = fVal;
        tempBands[count].gain = gVal;
        tempBands[count].q = qVal;
        computeBiquadCoeff(&tempBands[count], fs);
        count++;
    }

    if (count == 0) return NO;

    g_bandCount = 0;
    memcpy(g_bands, tempBands, sizeof(BiquadBand) * count);
    g_preampLinear = powf(10.0f, preampDB / 20.0f);
    g_luaSpatial8D = spatial;
    g_orbitDurationSec = orbit;
    g_bandCount = count;
    g_audioMode = AudioEQPresetModeCustomLua;
    return YES;
}

static NSString *savedLuaPresetPath(void) {
    NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    return [docs stringByAppendingPathComponent:@"preset.lua"];
}

static inline float processAllBandsSample(int ch, float sample) {
    float s = sample * g_preampLinear;
    int count = g_bandCount;
    for (int b = 0; b < count; b++) {
        BiquadBand *f = &g_bands[b];
        float y = f->b0 * s + f->b1 * f->x1[ch] + f->b2 * f->x2[ch]
                            - f->a1 * f->y1[ch] - f->a2 * f->y2[ch];
        f->x2[ch] = f->x1[ch];
        f->x1[ch] = s;
        f->y2[ch] = f->y1[ch];
        f->y1[ch] = y;
        s = y;
    }
    return s;
}

static inline float softLimiter(float s) {
    if (s > 0.96f) return 0.96f + 0.04f * tanhf((s - 0.96f) * 8.0f);
    if (s < -0.96f) return -0.96f + 0.04f * tanhf((s + 0.96f) * 8.0f);
    return s;
}

static inline void processStereoFrameDSP(float *lInOut, float *rInOut, BOOL enable8D, float angularStep) {
    float l = processAllBandsSample(0, *lInOut);
    float r = processAllBandsSample(1, *rInOut);

    if (enable8D) {
        g_orbitPhase += angularStep;
        if (g_orbitPhase > 2.0f * (float)M_PI) g_orbitPhase -= 2.0f * (float)M_PI;

        float pan = sinf(g_orbitPhase);
        float depth = cosf(g_orbitPhase);

        float gainL = 0.65f - 0.48f * pan;
        float gainR = 0.65f + 0.48f * pan;

        float rearMuffle = (depth < 0.0f) ? (0.35f * (-depth)) : 0.0f;
        g_headShadowL += (1.0f - rearMuffle) * (l - g_headShadowL);
        g_headShadowR += (1.0f - rearMuffle) * (r - g_headShadowR);

        float shapedL = g_headShadowL * gainL;
        float shapedR = g_headShadowR * gainR;

        int readIdx = (g_reverbIdx + 1) & 2047;
        float revL = g_reverbBufR[readIdx] * 0.22f;
        float revR = g_reverbBufL[readIdx] * 0.22f;
        g_reverbBufL[g_reverbIdx] = shapedL + revL * 0.35f;
        g_reverbBufR[g_reverbIdx] = shapedR + revR * 0.35f;
        g_reverbIdx = readIdx;

        l = shapedL + revL;
        r = shapedR + revR;
    }

    *lInOut = softLimiter(l);
    *rInOut = softLimiter(r);
}

// =========================================================================
// MTAudioProcessingTap Callbacks (Menembus AVPlayer / Lossless Streaming)
// =========================================================================
typedef struct {
    Float64 sampleRate;
    UInt32 channels;
    BOOL isNonInterleaved;
    BOOL isFloat;
} iBaalTapContext;

static void tap_InitCallback(MTAudioProcessingTapRef tap, void *clientInfo, void **tapStorageOut) {
    iBaalTapContext *ctx = (iBaalTapContext *)calloc(1, sizeof(iBaalTapContext));
    if (ctx) {
        ctx->sampleRate = 44100.0;
        ctx->channels = 2;
        ctx->isNonInterleaved = YES;
        ctx->isFloat = YES;
    }
    *tapStorageOut = ctx;
}

static void tap_FinalizeCallback(MTAudioProcessingTapRef tap) {
    iBaalTapContext *ctx = (iBaalTapContext *)MTAudioProcessingTapGetStorage(tap);
    if (ctx) free(ctx);
}

static void tap_PrepareCallback(MTAudioProcessingTapRef tap, CMItemCount maxFrames, const AudioStreamBasicDescription *processingFormat) {
    iBaalTapContext *ctx = (iBaalTapContext *)MTAudioProcessingTapGetStorage(tap);
    if (!ctx || !processingFormat) return;
    ctx->sampleRate = processingFormat->mSampleRate > 0 ? processingFormat->mSampleRate : 44100.0;
    ctx->channels = processingFormat->mChannelsPerFrame;
    ctx->isNonInterleaved = (processingFormat->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    ctx->isFloat = (processingFormat->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
}

static void tap_UnprepareCallback(MTAudioProcessingTapRef tap) {
    // No-op
}

static void tap_ProcessCallback(MTAudioProcessingTapRef tap,
                                CMItemCount numberFrames,
                                MTAudioProcessingTapFlags flags,
                                AudioBufferList *bufferListInOut,
                                CMItemCount *numberFramesOut,
                                MTAudioProcessingTapFlags *flagsOut) {
    OSStatus status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut, flagsOut, NULL, numberFramesOut);
    if (status != noErr || !bufferListInOut || !numberFramesOut || *numberFramesOut <= 0) return;
    if (g_audioMode == AudioEQPresetModeOff || g_bandCount <= 0) return;

    iBaalTapContext *ctx = (iBaalTapContext *)MTAudioProcessingTapGetStorage(tap);
    float fs = (ctx && ctx->sampleRate > 0) ? (float)ctx->sampleRate : 44100.0f;

    if (fabsf(fs - g_currentSampleRate) > 1.0f) {
        g_currentSampleRate = fs;
        for (int b = 0; b < g_bandCount; b++) {
            computeBiquadCoeff(&g_bands[b], fs);
        }
    }

    BOOL enable8D = (g_audioMode == AudioEQPresetModeSpatial8D) ||
                    (g_audioMode == AudioEQPresetModeCustomLua && g_luaSpatial8D);
    float angularStep = (2.0f * (float)M_PI) / (fs * g_orbitDurationSec);
    UInt32 frames = (UInt32)(*numberFramesOut);

    // Format standar MTAudioProcessingTap adalah Float32 Non-Interleaved Stereo
    if (bufferListInOut->mNumberBuffers >= 2) {
        float *leftBuf = (float *)bufferListInOut->mBuffers[0].mData;
        float *rightBuf = (float *)bufferListInOut->mBuffers[1].mData;
        if (leftBuf && rightBuf) {
            for (UInt32 i = 0; i < frames; i++) {
                float l = leftBuf[i];
                float r = rightBuf[i];
                processStereoFrameDSP(&l, &r, enable8D, angularStep);
                leftBuf[i] = l;
                rightBuf[i] = r;
            }
        }
    } else if (bufferListInOut->mNumberBuffers == 1) {
        AudioBuffer *buf = &bufferListInOut->mBuffers[0];
        if (buf->mNumberChannels == 2 && buf->mData) {
            float *pcm = (float *)buf->mData;
            for (UInt32 i = 0; i < frames; i++) {
                float l = pcm[i * 2];
                float r = pcm[i * 2 + 1];
                processStereoFrameDSP(&l, &r, enable8D, angularStep);
                pcm[i * 2] = l;
                pcm[i * 2 + 1] = r;
            }
        } else if (buf->mNumberChannels == 1 && buf->mData) {
            // Mono track dikonversi menjadi stereo efek EQ
            float *mono = (float *)buf->mData;
            for (UInt32 i = 0; i < frames; i++) {
                float s = processAllBandsSample(0, mono[i]);
                mono[i] = softLimiter(s);
            }
        }
    }
}

static void installAudioTapOnPlayerItem(AVPlayerItem *item) {
    if (!item || ![item isKindOfClass:[AVPlayerItem class]]) return;
    if ([objc_getAssociatedObject(item, "iBaalAudioTapInstalled") boolValue]) return;

    AVAsset *asset = item.asset;
    if (!asset) return;

    void (^applyTapToTracks)(NSArray<AVAssetTrack *> *) = ^(NSArray<AVAssetTrack *> *tracks) {
        if (tracks.count == 0) return;

        MTAudioProcessingTapCallbacks callbacks;
        callbacks.version = kMTAudioProcessingTapCallbacksVersion_0;
        callbacks.clientInfo = NULL;
        callbacks.init = tap_InitCallback;
        callbacks.finalize = tap_FinalizeCallback;
        callbacks.prepare = tap_PrepareCallback;
        callbacks.unprepare = tap_UnprepareCallback;
        callbacks.process = tap_ProcessCallback;

        MTAudioProcessingTapRef tap = NULL;
        OSStatus err = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap);
        if (err != noErr || !tap) return;

        NSMutableArray<AVAudioMixInputParameters *> *paramsList = [NSMutableArray array];
        for (AVAssetTrack *track in tracks) {
            AVMutableAudioMixInputParameters *inputParams = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
            inputParams.audioTapProcessor = tap;
            [paramsList addObject:inputParams];
        }
        CFRelease(tap);

        AVMutableAudioMix *audioMix = [AVMutableAudioMix audioMix];
        audioMix.inputParameters = paramsList;

        dispatch_async(dispatch_get_main_queue(), ^{
            item.audioMix = audioMix;
            objc_setAssociatedObject(item, "iBaalAudioTapInstalled", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        });
    };

    NSArray<AVAssetTrack *> *existingTracks = [asset tracksWithMediaType:AVMediaTypeAudio];
    if (existingTracks.count > 0) {
        applyTapToTracks(existingTracks);
    } else {
        [asset loadValuesAsynchronouslyForKeys:@[@"tracks"] completionHandler:^{
            NSError *loadErr = nil;
            if ([asset statusOfValueForKey:@"tracks" error:&loadErr] == AVKeyValueStatusLoaded) {
                NSArray<AVAssetTrack *> *loadedTracks = [asset tracksWithMediaType:AVMediaTypeAudio];
                applyTapToTracks(loadedTracks);
            }
        }];
    }
}

// Swizzling AVPlayer & AVPlayerItem agar setiap lagu otomatis terpasang AudioTap
static void (*orig_playerReplaceItem)(id, SEL, AVPlayerItem *);
static void hook_playerReplaceItem(AVPlayer *self, SEL _cmd, AVPlayerItem *item) {
    installAudioTapOnPlayerItem(item);
    orig_playerReplaceItem(self, _cmd, item);
}

static void (*orig_playerPlay)(id, SEL);
static void hook_playerPlay(AVPlayer *self, SEL _cmd) {
    if (self.currentItem) {
        installAudioTapOnPlayerItem(self.currentItem);
    }
    orig_playerPlay(self, _cmd);
}

static instancetype (*orig_playerInitWithItem)(id, SEL, AVPlayerItem *);
static instancetype hook_playerInitWithItem(id self, SEL _cmd, AVPlayerItem *item) {
    installAudioTapOnPlayerItem(item);
    return orig_playerInitWithItem(self, _cmd, item);
}

static void (*orig_itemSetAudioMix)(id, SEL, AVAudioMix *);
static void hook_itemSetAudioMix(AVPlayerItem *self, SEL _cmd, AVAudioMix *mix) {
    // Jika aplikasi menimpa audioMix dengan nil, pertahankan tap kita
    if (!mix && [objc_getAssociatedObject(self, "iBaalAudioTapInstalled") boolValue]) {
        return;
    }
    orig_itemSetAudioMix(self, _cmd, mix);
}

// =========================================================================
// UI Menu & Document Picker (Ketuk 3 Jari)
// =========================================================================
@interface iBaalAudioGestureHandler : NSObject <UIDocumentPickerDelegate>
+ (instancetype)shared;
- (void)handleThreeFingerTap:(UITapGestureRecognizer *)sender;
@end

@implementation iBaalAudioGestureHandler
+ (instancetype)shared {
    static iBaalAudioGestureHandler *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ inst = [[iBaalAudioGestureHandler alloc] init]; });
    return inst;
}

- (UIViewController *)topViewController {
    UIWindow *keyWin = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.isKeyWindow) { keyWin = w; break; }
            }
        }
    }
    UIViewController *vc = keyWin.rootViewController;
    while (vc.presentedViewController) {
        vc = vc.presentedViewController;
    }
    return vc;
}

- (void)showToast:(NSString *)text {
    UIWindow *keyWin = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.isKeyWindow) { keyWin = w; break; }
            }
        }
    }
    if (!keyWin) return;

    UILabel *banner = [[UILabel alloc] initWithFrame:CGRectMake(20, 58, keyWin.bounds.size.width - 40, 40)];
    banner.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.86];
    banner.textColor = [UIColor whiteColor];
    banner.font = [UIFont boldSystemFontOfSize:13];
    banner.textAlignment = NSTextAlignmentCenter;
    banner.layer.cornerRadius = 12;
    banner.clipsToBounds = YES;
    banner.text = text;
    banner.alpha = 0.0;
    [keyWin addSubview:banner];

    [UIView animateWithDuration:0.2 animations:^{
        banner.alpha = 1.0;
    } completion:^(BOOL finished) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [UIView animateWithDuration:0.25 animations:^{
                banner.alpha = 0.0;
            } completion:^(BOOL done) {
                [banner removeFromSuperview];
            }];
        });
    }];
}

- (void)handleThreeFingerTap:(UITapGestureRecognizer *)sender {
    if (sender.state != UIGestureRecognizerStateEnded) return;
    UIViewController *topVC = [self topViewController];
    if (!topVC) return;

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"iBaal Cert Store • Spatial Audio & EQ"
                                                                   message:@"Powered by iBaal Cert Store (ibaal.my.id)\nPilih mode audio atau import preset.lua"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];

    [sheet addAction:[UIAlertAction actionWithTitle:@"8D Surround + Bass (Default)" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        loadDefaultBuiltInBands(g_currentSampleRate);
        g_audioMode = AudioEQPresetModeSpatial8D;
        [self showToast:@"iBaal Cert Store • 8D Surround + Bass ON"];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"Bass Boost + Clarity (Stereo)" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        loadDefaultBuiltInBands(g_currentSampleRate);
        g_audioMode = AudioEQPresetModeBassClarity;
        [self showToast:@"iBaal Cert Store • Bass Boost + Clarity ON"];
    }]];

    NSString *luaPath = savedLuaPresetPath();
    if ([[NSFileManager defaultManager] fileExistsAtPath:luaPath]) {
        NSString *activeTitle = [NSString stringWithFormat:@"Pakai Preset Tersimpan (%s)", g_customPresetName];
        [sheet addAction:[UIAlertAction actionWithTitle:activeTitle style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
            if (parseAndApplyLuaFile(luaPath, g_currentSampleRate)) {
                [self showToast:[NSString stringWithFormat:@"Aktif: %s (%d band)", g_customPresetName, g_bandCount]];
            } else {
                [self showToast:@"Gagal membaca preset.lua"];
            }
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"Import File preset.lua..." style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeItem] asCopy:YES];
        picker.delegate = self;
        picker.allowsMultipleSelection = NO;
        [topVC presentViewController:picker animated:YES completion:nil];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"OFF (Audio Original)" style:UIAlertActionStyleDestructive handler:^(UIAlertAction * _Nonnull action) {
        g_audioMode = AudioEQPresetModeOff;
        [self showToast:@"iBaal Cert Store • Audio EQ: OFF"];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"Batal" style:UIAlertActionStyleCancel handler:nil]];

    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = topVC.view;
        sheet.popoverPresentationController.sourceRect = CGRectMake(topVC.view.bounds.size.width / 2, topVC.view.bounds.size.height / 2, 1, 1);
    }

    [topVC presentViewController:sheet animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *pickedURL = urls.firstObject;
    if (!pickedURL) return;

    NSString *destPath = savedLuaPresetPath();
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:destPath error:nil];
    [fm copyItemAtURL:pickedURL toURL:[NSURL fileURLWithPath:destPath] error:nil];

    if (parseAndApplyLuaFile(destPath, g_currentSampleRate)) {
        [self showToast:[NSString stringWithFormat:@"Imported: %s (%d band)", g_customPresetName, g_bandCount]];
    } else {
        [self showToast:@"Format preset.lua tidak valid!"];
    }
}
@end

static void attachThreeFingerGestureToWindow(UIWindow *window) {
    if (!window) return;
    for (UIGestureRecognizer *gr in window.gestureRecognizers) {
        if ([gr.name isEqualToString:@"iBaalAudioEQToggle"]) return;
    }
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:[iBaalAudioGestureHandler shared] action:@selector(handleThreeFingerTap:)];
    tap.numberOfTouchesRequired = 3;
    tap.numberOfTapsRequired = 1;
    tap.cancelsTouchesInView = NO;
    tap.name = @"iBaalAudioEQToggle";
    [window addGestureRecognizer:tap];
}

__attribute__((constructor))
static void initSpatialAudio8DEQ(void) {
    loadDefaultBuiltInBands(44100.0f);

    NSString *luaPath = savedLuaPresetPath();
    if ([[NSFileManager defaultManager] fileExistsAtPath:luaPath]) {
        parseAndApplyLuaFile(luaPath, 44100.0f);
    }

    Class playerCls = [AVPlayer class];
    Method mReplace = class_getInstanceMethod(playerCls, @selector(replaceCurrentItemWithPlayerItem:));
    if (mReplace) {
        orig_playerReplaceItem = (void (*)(id, SEL, AVPlayerItem *))method_getImplementation(mReplace);
        method_setImplementation(mReplace, (IMP)hook_playerReplaceItem);
    }

    Method mPlay = class_getInstanceMethod(playerCls, @selector(play));
    if (mPlay) {
        orig_playerPlay = (void (*)(id, SEL))method_getImplementation(mPlay);
        method_setImplementation(mPlay, (IMP)hook_playerPlay);
    }

    Method mInitItem = class_getInstanceMethod(playerCls, @selector(initWithPlayerItem:));
    if (mInitItem) {
        orig_playerInitWithItem = (instancetype (*)(id, SEL, AVPlayerItem *))method_getImplementation(mInitItem);
        method_setImplementation(mInitItem, (IMP)hook_playerInitWithItem);
    }

    Class itemCls = [AVPlayerItem class];
    Method mSetMix = class_getInstanceMethod(itemCls, @selector(setAudioMix:));
    if (mSetMix) {
        orig_itemSetAudioMix = (void (*)(id, SEL, AVAudioMix *))method_getImplementation(mSetMix);
        method_setImplementation(mSetMix, (IMP)hook_itemSetAudioMix);
    }

    [[NSNotificationCenter defaultCenter] addObserverForName:UIWindowDidBecomeKeyNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification * _Nonnull note) {
        UIWindow *win = (UIWindow *)note.object;
        if ([win isKindOfClass:[UIWindow class]]) {
            attachThreeFingerGestureToWindow(win);
        }
    }];
}
