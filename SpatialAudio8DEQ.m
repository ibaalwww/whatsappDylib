#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <MediaToolbox/MediaToolbox.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <dlfcn.h>
#import <math.h>
#import <string.h>
#import <stdint.h>

#ifdef __LP64__
typedef struct mach_header_64 mach_header_t;
typedef struct segment_command_64 segment_command_t;
typedef struct section_64 section_t;
typedef struct nlist_64 nlist_t;
#define LC_SEGMENT_ARCH_DEPENDENT LC_SEGMENT_64
#else
typedef struct mach_header mach_header_t;
typedef struct segment_command segment_command_t;
typedef struct section section_t;
typedef struct nlist nlist_t;
#define LC_SEGMENT_ARCH_DEPENDENT LC_SEGMENT
#endif

#define MAX_EQ_BANDS 16

typedef NS_ENUM(NSInteger, AudioEQPresetMode) {
    AudioEQPresetModeOff = 0,
    AudioEQPresetModeBassClarity = 1,
    AudioEQPresetModeSpatialWide = 2,
    AudioEQPresetModeSpatial8D = 3,
    AudioEQPresetMode8DPure = 4,
    AudioEQPresetModeCustomLua = 5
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

// =========================================================================
// Global DSP State & Diagnostics Counters
// =========================================================================
static volatile AudioEQPresetMode g_audioMode = AudioEQPresetModeSpatialWide;
static float g_orbitPhase = 0.0f;
static float g_orbitDurationSec = 6.5f;
static float g_preampLinear = 0.85f;
static BOOL g_luaSpatial8D = NO;
static char g_customPresetName[64] = "Custom Lua";

static BiquadBand g_bands[MAX_EQ_BANDS];
static volatile int g_bandCount = 0;
static float g_currentSampleRate = 44100.0f;

static float g_headShadowL = 0.0f;
static float g_headShadowR = 0.0f;
static float g_xfeedL = 0.0f;
static float g_xfeedR = 0.0f;

// Diagnostic Counters
static volatile uint64_t g_cntEngineStarts = 0;
static volatile uint64_t g_cntEngineFrames = 0;
static volatile uint64_t g_cntAVPlayerItems = 0;
static volatile uint64_t g_cntTapPrepare = 0;
static volatile uint64_t g_cntTapFinalize = 0;
static volatile uint64_t g_cntAVPlayerTapFrames = 0;
static volatile uint64_t g_cntMixOverwrites = 0;
static volatile uint64_t g_cntMicroSeeks = 0;
static volatile uint64_t g_cntSBRCalls = 0;
static volatile uint64_t g_cntSBRFrames = 0;
static volatile uint32_t g_lastSBRFormatID = 0;
static volatile uint32_t g_lastSBRBits = 0;
static volatile uint64_t g_cntAUCallbackFrames = 0;
static volatile uint64_t g_cntAQFrames = 0;
static volatile uint64_t g_cntAVAudioPlayerCalls = 0;
static volatile int g_activeEngineHit = 0;
static volatile uint32_t g_lastTapCh = 0;
static volatile uint32_t g_lastTapBits = 0;
static char g_lastAssetInfo[96] = "none";

// =========================================================================
// Biquad EQ & Loudness-Compensated Binaural 8D / Spatial DSP Engine
// =========================================================================
static void resetDSPFilterStates(void) {
    for (int b = 0; b < MAX_EQ_BANDS; b++) {
        g_bands[b].x1[0] = g_bands[b].x1[1] = 0.0f;
        g_bands[b].x2[0] = g_bands[b].x2[1] = 0.0f;
        g_bands[b].y1[0] = g_bands[b].y1[1] = 0.0f;
        g_bands[b].y2[0] = g_bands[b].y2[1] = 0.0f;
    }
    g_headShadowL = g_headShadowR = 0.0f;
    g_xfeedL = g_xfeedR = 0.0f;
}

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

static void loadDefaultLosslessBands(float fs) {
    g_bandCount = 0;
    g_preampLinear = 0.85f;
    g_orbitDurationSec = 6.5f;

    memset(g_bands, 0, sizeof(g_bands));
    g_bands[0] = (BiquadBand){ .type = BandTypeLowShelf,  .freq = 60.0f,    .gain = 4.0f,  .q = 0.71f };
    g_bands[1] = (BiquadBand){ .type = BandTypePeaking,   .freq = 320.0f,   .gain = -1.2f, .q = 1.30f };
    g_bands[2] = (BiquadBand){ .type = BandTypeHighShelf, .freq = 10500.0f, .gain = 2.2f,  .q = 0.71f };
    for (int i = 0; i < 3; i++) computeBiquadCoeff(&g_bands[i], fs);
    resetDSPFilterStates();
    g_bandCount = 3;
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

    float orbit = 6.5f;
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
    resetDSPFilterStates();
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
        if (!isfinite(y)) y = 0.0f;
        f->x2[ch] = f->x1[ch];
        f->x1[ch] = s;
        f->y2[ch] = f->y1[ch];
        f->y1[ch] = y;
        s = y;
    }
    return s;
}

static inline float softLimiter(float s) {
    if (!isfinite(s)) return 0.0f;
    if (s > 0.97f) return 0.97f + 0.03f * tanhf((s - 0.97f) * 7.0f);
    if (s < -0.97f) return -0.97f + 0.03f * tanhf((s + 0.97f) * 7.0f);
    return s;
}

static inline void processStereoFrameDSP(float *lInOut, float *rInOut, AudioEQPresetMode mode, float angularStep) {
    BOOL applyEQ = (mode != AudioEQPresetMode8DPure);
    float l = applyEQ ? processAllBandsSample(0, *lInOut) : (*lInOut * 1.05f);
    float r = applyEQ ? processAllBandsSample(1, *rInOut) : (*rInOut * 1.05f);

    if (mode == AudioEQPresetModeSpatialWide) {
        float mid  = 0.5f * (l + r);
        float side = 0.5f * (l - r) * 1.42f;
        // Symmetrical crossfeed (0.08 * opposite channel) so L/R balance stays 100% centered
        l = (mid + side) * 1.12f + 0.08f * r;
        r = (mid - side) * 1.12f + 0.08f * l;
    } else if (mode == AudioEQPresetModeSpatial8D || mode == AudioEQPresetMode8DPure ||
               (mode == AudioEQPresetModeCustomLua && g_luaSpatial8D)) {
        g_orbitPhase += angularStep;
        if (g_orbitPhase > 2.0f * (float)M_PI) g_orbitPhase -= 2.0f * (float)M_PI;

        float angle = 0.5f * (float)M_PI * (1.0f + sinf(g_orbitPhase));
        float depth = cosf(g_orbitPhase);

        float cpL = cosf(angle) * 1.4142135f;
        float cpR = sinf(angle) * 1.4142135f;
        float gainL = 0.34f + 0.66f * cpL;
        float gainR = 0.34f + 0.66f * cpR;

        float rearMuffle = (depth < 0.0f) ? (0.24f * (-depth)) : 0.0f;
        g_headShadowL += (1.0f - rearMuffle) * (l - g_headShadowL);
        g_headShadowR += (1.0f - rearMuffle) * (r - g_headShadowR);

        float mid  = 0.5f * (g_headShadowL + g_headShadowR);
        float side = 0.5f * (g_headShadowL - g_headShadowR) * 1.22f;
        // Symmetrical binaural crossfeed from opposite channel so L and R have equal energy
        l = ((mid + side) * gainL + 0.10f * g_headShadowR) * 1.15f;
        r = ((mid - side) * gainR + 0.10f * g_headShadowL) * 1.15f;
    }

    *lInOut = softLimiter(l);
    *rInOut = softLimiter(r);
}

// =========================================================================
// Universal PCM Buffer Processor (Float32, Int16, Int24, Int32)
// =========================================================================
static void processPCMBufferList(AudioBufferList *abl, const AudioStreamBasicDescription *asbd, UInt32 inNumberFrames) {
    if (!abl || !asbd || inNumberFrames == 0) return;
    AudioEQPresetMode mode = g_audioMode;
    if (mode == AudioEQPresetModeOff) return;
    if (mode != AudioEQPresetMode8DPure && g_bandCount <= 0) return;
    if (asbd->mFormatID != kAudioFormatLinearPCM) return;

    float fs = asbd->mSampleRate > 0 ? (float)asbd->mSampleRate : 44100.0f;
    if (fabsf(fs - g_currentSampleRate) > 1.0f) {
        g_currentSampleRate = fs;
        for (int b = 0; b < g_bandCount; b++) computeBiquadCoeff(&g_bands[b], fs);
        resetDSPFilterStates();
    }

    BOOL isFloat = (asbd->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    BOOL isSignedInt = (asbd->mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0;
    BOOL isNonInterleaved = (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    UInt32 bits = asbd->mBitsPerChannel;
    UInt32 ch = asbd->mChannelsPerFrame;
    float angularStep = (2.0f * (float)M_PI) / (fs * g_orbitDurationSec);

    if (isFloat && bits == 32 && isNonInterleaved && abl->mNumberBuffers >= 2) {
        float *leftBuf = (float *)abl->mBuffers[0].mData;
        float *rightBuf = (float *)abl->mBuffers[1].mData;
        if (!leftBuf || !rightBuf) return;
        for (UInt32 i = 0; i < inNumberFrames; i++) {
            float l = leftBuf[i], r = rightBuf[i];
            processStereoFrameDSP(&l, &r, mode, angularStep);
            leftBuf[i] = l; rightBuf[i] = r;
        }
        return;
    }

    if (isFloat && bits == 32 && !isNonInterleaved && abl->mNumberBuffers >= 1 && ch >= 2) {
        float *pcm = (float *)abl->mBuffers[0].mData;
        if (!pcm) return;
        for (UInt32 i = 0; i < inNumberFrames; i++) {
            float l = pcm[i * ch], r = pcm[i * ch + 1];
            processStereoFrameDSP(&l, &r, mode, angularStep);
            pcm[i * ch] = l; pcm[i * ch + 1] = r;
        }
        return;
    }

    if (isSignedInt && bits == 16 && isNonInterleaved && abl->mNumberBuffers >= 2) {
        int16_t *lBuf = (int16_t *)abl->mBuffers[0].mData;
        int16_t *rBuf = (int16_t *)abl->mBuffers[1].mData;
        if (!lBuf || !rBuf) return;
        for (UInt32 i = 0; i < inNumberFrames; i++) {
            float l = (float)lBuf[i] / 32768.0f;
            float r = (float)rBuf[i] / 32768.0f;
            processStereoFrameDSP(&l, &r, mode, angularStep);
            lBuf[i] = (int16_t)(l * 32767.0f);
            rBuf[i] = (int16_t)(r * 32767.0f);
        }
        return;
    }

    if (isSignedInt && bits == 16 && !isNonInterleaved && abl->mNumberBuffers >= 1 && ch >= 2) {
        int16_t *pcm = (int16_t *)abl->mBuffers[0].mData;
        if (!pcm) return;
        for (UInt32 i = 0; i < inNumberFrames; i++) {
            float l = (float)pcm[i * ch] / 32768.0f;
            float r = (float)pcm[i * ch + 1] / 32768.0f;
            processStereoFrameDSP(&l, &r, mode, angularStep);
            pcm[i * ch] = (int16_t)(l * 32767.0f);
            pcm[i * ch + 1] = (int16_t)(r * 32767.0f);
        }
        return;
    }

    if (isSignedInt && bits == 32 && isNonInterleaved && abl->mNumberBuffers >= 2) {
        int32_t *lBuf = (int32_t *)abl->mBuffers[0].mData;
        int32_t *rBuf = (int32_t *)abl->mBuffers[1].mData;
        if (!lBuf || !rBuf) return;
        for (UInt32 i = 0; i < inNumberFrames; i++) {
            float l = (float)lBuf[i] / 2147483648.0f;
            float r = (float)rBuf[i] / 2147483648.0f;
            processStereoFrameDSP(&l, &r, mode, angularStep);
            lBuf[i] = (int32_t)(l * 2147483647.0f);
            rBuf[i] = (int32_t)(r * 2147483647.0f);
        }
        return;
    }

    if (isSignedInt && bits == 32 && !isNonInterleaved && abl->mNumberBuffers >= 1 && ch >= 2) {
        int32_t *pcm = (int32_t *)abl->mBuffers[0].mData;
        if (!pcm) return;
        for (UInt32 i = 0; i < inNumberFrames; i++) {
            float l = (float)pcm[i * ch] / 2147483648.0f;
            float r = (float)pcm[i * ch + 1] / 2147483648.0f;
            processStereoFrameDSP(&l, &r, mode, angularStep);
            pcm[i * ch] = (int32_t)(l * 2147483647.0f);
            pcm[i * ch + 1] = (int32_t)(r * 2147483647.0f);
        }
        return;
    }

    if (isSignedInt && bits == 24 && !isNonInterleaved && abl->mNumberBuffers >= 1 && ch == 2) {
        uint8_t *bytes = (uint8_t *)abl->mBuffers[0].mData;
        if (!bytes) return;
        for (UInt32 i = 0; i < inNumberFrames; i++) {
            int32_t rawL = (bytes[i * 6] | (bytes[i * 6 + 1] << 8) | ((int8_t)bytes[i * 6 + 2] << 16));
            int32_t rawR = (bytes[i * 6 + 3] | (bytes[i * 6 + 4] << 8) | ((int8_t)bytes[i * 6 + 5] << 16));
            float l = (float)rawL / 8388608.0f;
            float r = (float)rawR / 8388608.0f;
            processStereoFrameDSP(&l, &r, mode, angularStep);
            int32_t outL = (int32_t)(l * 8388607.0f);
            int32_t outR = (int32_t)(r * 8388607.0f);
            bytes[i * 6]     = outL & 0xFF;
            bytes[i * 6 + 1] = (outL >> 8) & 0xFF;
            bytes[i * 6 + 2] = (outL >> 16) & 0xFF;
            bytes[i * 6 + 3] = outR & 0xFF;
            bytes[i * 6 + 4] = (outR >> 8) & 0xFF;
            bytes[i * 6 + 5] = (outR >> 16) & 0xFF;
        }
        return;
    }

    if (isFloat && bits == 32 && abl->mNumberBuffers >= 1 && ch == 1) {
        float *mono = (float *)abl->mBuffers[0].mData;
        if (!mono) return;
        for (UInt32 i = 0; i < inNumberFrames; i++) {
            mono[i] = softLimiter(processAllBandsSample(0, mono[i]));
        }
    }
}

// =========================================================================
// LAPIS 1: Custom AUAudioUnit untuk AVAudioEngine
// =========================================================================
@interface iBaalDSPAudioUnit : AUAudioUnit {
    AUAudioUnitBus *_inputBus;
    AUAudioUnitBus *_outputBus;
    AUAudioUnitBusArray *_inputBusArray;
    AUAudioUnitBusArray *_outputBusArray;
    float *_scratchCh0;
    float *_scratchCh1;
    UInt32 _scratchFrames;
    AudioStreamBasicDescription _cachedASBD;
}
@end

@implementation iBaalDSPAudioUnit

- (instancetype)initWithComponentDescription:(AudioComponentDescription)componentDescription
                                     options:(AudioComponentInstantiationOptions)options
                                       error:(NSError **)outError {
    self = [super initWithComponentDescription:componentDescription options:options error:outError];
    if (self) {
        AVAudioFormat *defaultFormat = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
        _inputBus = [[AUAudioUnitBus alloc] initWithFormat:defaultFormat error:nil];
        _outputBus = [[AUAudioUnitBus alloc] initWithFormat:defaultFormat error:nil];
        _inputBusArray = [[AUAudioUnitBusArray alloc] initWithAudioUnit:self busType:AUAudioUnitBusTypeInput busses:@[_inputBus]];
        _outputBusArray = [[AUAudioUnitBusArray alloc] initWithAudioUnit:self busType:AUAudioUnitBusTypeOutput busses:@[_outputBus]];
        self.maximumFramesToRender = 4096;
        _cachedASBD = *defaultFormat.streamDescription;
        _scratchCh0 = NULL;
        _scratchCh1 = NULL;
        _scratchFrames = 0;
    }
    return self;
}

- (void)dealloc {
    if (_scratchCh0) { free(_scratchCh0); _scratchCh0 = NULL; }
    if (_scratchCh1) { free(_scratchCh1); _scratchCh1 = NULL; }
}

- (AUAudioUnitBusArray *)inputBusses { return _inputBusArray; }
- (AUAudioUnitBusArray *)outputBusses { return _outputBusArray; }
- (BOOL)canProcessInPlace { return YES; }

- (BOOL)allocateRenderResourcesAndReturnError:(NSError **)outError {
    if (![super allocateRenderResourcesAndReturnError:outError]) return NO;
    AVAudioFormat *fmt = _outputBus.format;
    if (fmt && fmt.streamDescription) {
        _cachedASBD = *fmt.streamDescription;
    }
    UInt32 cap = self.maximumFramesToRender > 0 ? self.maximumFramesToRender : 4096;
    if (_scratchCh0) free(_scratchCh0);
    if (_scratchCh1) free(_scratchCh1);
    _scratchCh0 = (float *)calloc(cap * 2, sizeof(float));
    _scratchCh1 = (float *)calloc(cap * 2, sizeof(float));
    _scratchFrames = cap;
    return YES;
}

- (void)deallocateRenderResources {
    if (_scratchCh0) { free(_scratchCh0); _scratchCh0 = NULL; }
    if (_scratchCh1) { free(_scratchCh1); _scratchCh1 = NULL; }
    _scratchFrames = 0;
    [super deallocateRenderResources];
}

- (AUInternalRenderBlock)internalRenderBlock {
    float *ch0 = _scratchCh0;
    float *ch1 = _scratchCh1;
    UInt32 maxFrames = _scratchFrames;
    AudioStreamBasicDescription asbd = _cachedASBD;

    return ^AUAudioUnitStatus(AudioUnitRenderActionFlags *actionFlags,
                              const AudioTimeStamp *timestamp,
                              AUAudioFrameCount frameCount,
                              NSInteger outputBusNumber,
                              AudioBufferList *outputData,
                              const AURenderEvent *realtimeEventListHead,
                              AURenderPullInputBlock pullInputBlock) {
        if (!pullInputBlock || !outputData) return kAudioUnitErr_NoConnection;

        if (outputData->mNumberBuffers > 0 && outputData->mBuffers[0].mData == NULL && ch0 && frameCount <= maxFrames) {
            UInt32 needBytes = frameCount * sizeof(float) * (outputData->mBuffers[0].mNumberChannels > 1 ? outputData->mBuffers[0].mNumberChannels : 1);
            outputData->mBuffers[0].mData = ch0;
            outputData->mBuffers[0].mDataByteSize = needBytes;
            if (outputData->mNumberBuffers >= 2 && ch1) {
                outputData->mBuffers[1].mData = ch1;
                outputData->mBuffers[1].mDataByteSize = frameCount * sizeof(float);
            }
        }

        AudioUnitRenderActionFlags pullFlags = 0;
        AUAudioUnitStatus status = pullInputBlock(&pullFlags, timestamp, frameCount, 0, outputData);
        if (status != noErr) return status;

        g_activeEngineHit = 1;
        g_cntEngineFrames += frameCount;

        if (g_audioMode != AudioEQPresetModeOff) {
            processPCMBufferList(outputData, &asbd, frameCount);
        }
        return noErr;
    };
}
@end

static AudioComponentDescription iBaalDSPComponentDesc(void) {
    AudioComponentDescription desc = {0};
    desc.componentType = kAudioUnitType_Effect;
    desc.componentSubType = 'ib8d';
    desc.componentManufacturer = 'ibal';
    return desc;
}

static void registerDSPAudioUnitOnce(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        [AUAudioUnit registerSubclass:[iBaalDSPAudioUnit class]
               asComponentDescription:iBaalDSPComponentDesc()
                                 name:@"iBaal: Spatial8DEQ"
                              version:1];
    });
}

static AVAudioNode *injectDSPIntoAudioEngine(AVAudioEngine *engine, AVAudioNodeBus *outUpstreamBus) {
    if (!engine) return nil;
    registerDSPAudioUnitOnce();

    @try {
        AVAudioOutputNode *outNode = engine.outputNode;
        if (!outNode) return nil;

        AVAudioConnectionPoint *inCP = [engine inputConnectionPointForNode:outNode inputBus:0];
        AVAudioNode *upstream = inCP ? inCP.node : nil;
        AVAudioNodeBus upstreamBus = inCP ? inCP.bus : 0;

        AVAudioUnitEffect *existingFX = objc_getAssociatedObject(engine, "iBaalDSPNode");
        if (existingFX && upstream == existingFX) return nil;

        if (!upstream) {
            AVAudioMixerNode *mixer = engine.mainMixerNode;
            if (mixer) {
                upstream = mixer;
                upstreamBus = 0;
            } else {
                return nil;
            }
        }

        AVAudioFormat *fmt = [upstream outputFormatForBus:upstreamBus];
        if (!fmt || fmt.sampleRate <= 0 || fmt.channelCount == 0) fmt = [outNode inputFormatForBus:0];
        if (!fmt || fmt.sampleRate <= 0 || fmt.channelCount == 0) return nil;

        AVAudioUnitEffect *fx = existingFX;
        if (!fx) {
            fx = [[AVAudioUnitEffect alloc] initWithAudioComponentDescription:iBaalDSPComponentDesc()];
            if (!fx) return nil;
            [engine attachNode:fx];
            objc_setAssociatedObject(engine, "iBaalDSPNode", fx, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }

        [engine disconnectNodeInput:outNode bus:0];
        [engine connect:upstream to:fx fromBus:upstreamBus toBus:0 format:fmt];
        [engine connect:fx to:outNode fromBus:0 toBus:0 format:fmt];
        if (outUpstreamBus) *outUpstreamBus = upstreamBus;
        return upstream;
    } @catch (NSException *ex) {
        return nil;
    }
}

static BOOL (*orig_engineStart)(id, SEL, NSError * __autoreleasing *);
static BOOL hook_engineStart(AVAudioEngine *self, SEL _cmd, NSError * __autoreleasing *outError) {
    g_cntEngineStarts++;
    AVAudioNodeBus upBus = 0;
    AVAudioNode *upstream = injectDSPIntoAudioEngine(self, &upBus);
    NSError * __autoreleasing localErr = nil;
    NSError * __autoreleasing *errPtr = outError ? outError : &localErr;
    BOOL ok = orig_engineStart(self, _cmd, errPtr);
    if (!ok && upstream) {
        @try {
            AVAudioUnitEffect *fx = objc_getAssociatedObject(self, "iBaalDSPNode");
            if (fx) {
                [self disconnectNodeInput:self.outputNode bus:0];
                [self disconnectNodeInput:fx bus:0];
                [self detachNode:fx];
                objc_setAssociatedObject(self, "iBaalDSPNode", nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                AVAudioFormat *fmt = [upstream outputFormatForBus:upBus];
                [self connect:upstream to:self.outputNode fromBus:upBus toBus:0 format:fmt];
                ok = orig_engineStart(self, _cmd, errPtr);
            }
        } @catch (NSException *ex) {}
    }
    return ok;
}

static void (*orig_enginePrepare)(id, SEL);
static void hook_enginePrepare(AVAudioEngine *self, SEL _cmd) {
    injectDSPIntoAudioEngine(self, NULL);
    orig_enginePrepare(self, _cmd);
}

// =========================================================================
// LAPIS 2: HLS-Safe MTAudioProcessingTap (Tanpa micro-seek yang mereset HLS)
// =========================================================================
typedef struct {
    AudioStreamBasicDescription asbd;
    uint32_t magic;
} iBaalTapContext;

#define IBAAL_TAP_MAGIC 0x49423844U

static void tap_InitCallback(MTAudioProcessingTapRef tap, void *clientInfo, void **tapStorageOut) {
    iBaalTapContext *ctx = (iBaalTapContext *)calloc(1, sizeof(iBaalTapContext));
    if (ctx) ctx->magic = IBAAL_TAP_MAGIC;
    *tapStorageOut = ctx;
}

static void tap_FinalizeCallback(MTAudioProcessingTapRef tap) {
    g_cntTapFinalize++;
    iBaalTapContext *ctx = (iBaalTapContext *)MTAudioProcessingTapGetStorage(tap);
    if (ctx) free(ctx);
}

static void tap_PrepareCallback(MTAudioProcessingTapRef tap, CMItemCount maxFrames, const AudioStreamBasicDescription *processingFormat) {
    g_cntTapPrepare++;
    iBaalTapContext *ctx = (iBaalTapContext *)MTAudioProcessingTapGetStorage(tap);
    if (ctx && processingFormat) {
        ctx->asbd = *processingFormat;
        g_lastTapCh = processingFormat->mChannelsPerFrame;
        g_lastTapBits = processingFormat->mBitsPerChannel;
    }
}

static void tap_UnprepareCallback(MTAudioProcessingTapRef tap) {}

static void tap_ProcessCallback(MTAudioProcessingTapRef tap,
                                CMItemCount numberFrames,
                                MTAudioProcessingTapFlags flags,
                                AudioBufferList *bufferListInOut,
                                CMItemCount *numberFramesOut,
                                MTAudioProcessingTapFlags *flagsOut) {
    OSStatus status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut, flagsOut, NULL, numberFramesOut);
    if (status != noErr || !bufferListInOut || !numberFramesOut || *numberFramesOut <= 0) return;

    g_activeEngineHit = 2;
    g_cntAVPlayerTapFrames += (uint64_t)(*numberFramesOut);

    if (g_audioMode == AudioEQPresetModeOff) return;

    iBaalTapContext *ctx = (iBaalTapContext *)MTAudioProcessingTapGetStorage(tap);
    AudioStreamBasicDescription asbd = {0};
    if (ctx && ctx->asbd.mSampleRate > 0) {
        asbd = ctx->asbd;
    } else {
        asbd.mFormatID = kAudioFormatLinearPCM;
        asbd.mSampleRate = 44100.0;
        asbd.mBitsPerChannel = 32;
        asbd.mChannelsPerFrame = (bufferListInOut->mNumberBuffers >= 2) ? 2 : bufferListInOut->mBuffers[0].mNumberChannels;
        asbd.mFormatFlags = kAudioFormatFlagIsFloat | (bufferListInOut->mNumberBuffers >= 2 ? kAudioFormatFlagIsNonInterleaved : 0);
    }

    processPCMBufferList(bufferListInOut, &asbd, (UInt32)(*numberFramesOut));
}

static BOOL isOurTapRef(MTAudioProcessingTapRef tap) {
    if (!tap) return NO;
    iBaalTapContext *ctx = (iBaalTapContext *)MTAudioProcessingTapGetStorage(tap);
    return (ctx != NULL && ctx->magic == IBAAL_TAP_MAGIC);
}

static MTAudioProcessingTapRef createOurTap(void) {
    MTAudioProcessingTapCallbacks callbacks = {
        .version = kMTAudioProcessingTapCallbacksVersion_0,
        .clientInfo = NULL,
        .init = tap_InitCallback,
        .finalize = tap_FinalizeCallback,
        .prepare = tap_PrepareCallback,
        .unprepare = tap_UnprepareCallback,
        .process = tap_ProcessCallback
    };
    MTAudioProcessingTapRef tap = NULL;
    if (MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap) != noErr) {
        return NULL;
    }
    return tap;
}

static NSArray<AVAssetTrack *> *collectAudioTracksForItem(AVPlayerItem *item) {
    NSMutableArray<AVAssetTrack *> *audioTracks = [NSMutableArray array];
    NSMutableSet<NSNumber *> *seenIDs = [NSMutableSet set];

    for (AVPlayerItemTrack *pTrack in item.tracks) {
        AVAssetTrack *at = pTrack.assetTrack;
        if (at && [at.mediaType isEqualToString:AVMediaTypeAudio]) {
            NSNumber *tid = @(at.trackID);
            if (![seenIDs containsObject:tid]) {
                [seenIDs addObject:tid];
                [audioTracks addObject:at];
            }
        }
    }
    if (audioTracks.count == 0 && item.asset) {
        for (AVAssetTrack *at in [item.asset tracksWithMediaType:AVMediaTypeAudio]) {
            NSNumber *tid = @(at.trackID);
            if (![seenIDs containsObject:tid]) {
                [seenIDs addObject:tid];
                [audioTracks addObject:at];
            }
        }
    }
    return audioTracks;
}

static void recordAssetInfo(AVPlayerItem *item, NSUInteger trkCount) {
    if (!item || !item.asset) return;
    NSString *desc = @"AVAsset";
    if ([item.asset isKindOfClass:[AVURLAsset class]]) {
        NSURL *u = ((AVURLAsset *)item.asset).URL;
        NSString *scheme = u.scheme ?: @"?";
        NSString *ext = u.pathExtension.length > 0 ? u.pathExtension : @"noext";
        desc = [NSString stringWithFormat:@"%@/.%@ (trk=%lu,st=%ld)", scheme, ext, (unsigned long)trkCount, (long)item.status];
    } else {
        desc = [NSString stringWithFormat:@"%@ (trk=%lu,st=%ld)", NSStringFromClass([item.asset class]), (unsigned long)trkCount, (long)item.status];
    }
    strncpy(g_lastAssetInfo, desc.UTF8String, sizeof(g_lastAssetInfo) - 1);
    g_lastAssetInfo[sizeof(g_lastAssetInfo) - 1] = '\0';
}

static BOOL itemHasValidOurTap(AVPlayerItem *item, NSArray<AVAssetTrack *> *audioTracks) {
    AVAudioMix *mix = item.audioMix;
    if (!mix || mix.inputParameters.count == 0) return NO;

    for (AVAssetTrack *at in audioTracks) {
        BOOL covered = NO;
        for (AVAudioMixInputParameters *param in mix.inputParameters) {
            if (param.trackID == at.trackID && isOurTapRef(param.audioTapProcessor)) {
                covered = YES;
                break;
            }
        }
        if (!covered) return NO;
    }
    return YES;
}

static BOOL g_inOurSetAudioMix = NO;
static void (*orig_itemSetAudioMix)(id, SEL, AVAudioMix *);

static void applyOurTapToItem(AVPlayerItem *item, AVAudioMix *baseMixOrNil, AVPlayer *ownerPlayer) {
    if (!item || ![item isKindOfClass:[AVPlayerItem class]]) return;

    NSArray<AVAssetTrack *> *audioTracks = collectAudioTracksForItem(item);
    recordAssetInfo(item, audioTracks.count);

    if (audioTracks.count == 0) {
        if (item.asset && ![objc_getAssociatedObject(item, "iBaalAsyncRequested") boolValue]) {
            objc_setAssociatedObject(item, "iBaalAsyncRequested", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            __weak AVPlayerItem *weakItem = item;
            __weak AVPlayer *weakPlayer = ownerPlayer;
            [item.asset loadValuesAsynchronouslyForKeys:@[@"tracks"] completionHandler:^{
                dispatch_async(dispatch_get_main_queue(), ^{
                    AVPlayerItem *strongItem = weakItem;
                    if (strongItem) {
                        applyOurTapToItem(strongItem, nil, weakPlayer);
                    }
                });
            }];
        }
        return;
    }

    // Untuk stream HLS (ytv-hls / sc-hls), tunggu loadedTimeRanges terisi agar tap tidak langsung finalize saat handshake
    BOOL isHLS = NO;
    if ([item.asset isKindOfClass:[AVURLAsset class]]) {
        NSString *sc = ((AVURLAsset *)item.asset).URL.scheme.lowercaseString;
        if ([sc containsString:@"hls"] || [((AVURLAsset *)item.asset).URL.absoluteString containsString:@"hls"]) {
            isHLS = YES;
        }
    }
    if (isHLS && !baseMixOrNil && item.loadedTimeRanges.count == 0 && item.status != AVPlayerItemStatusReadyToPlay) {
        return;
    }

    if (!baseMixOrNil && itemHasValidOurTap(item, audioTracks)) {
        return;
    }

    MTAudioProcessingTapRef tap = createOurTap();
    if (!tap) return;

    NSMutableArray<AVAudioMixInputParameters *> *newParams = [NSMutableArray array];
    NSMutableSet<NSNumber *> *coveredIDs = [NSMutableSet set];

    if (baseMixOrNil && baseMixOrNil.inputParameters.count > 0) {
        for (AVAudioMixInputParameters *origP in baseMixOrNil.inputParameters) {
            AVMutableAudioMixInputParameters *mutP = [origP mutableCopy];
            if (mutP) {
                mutP.audioTapProcessor = tap;
                [newParams addObject:mutP];
                [coveredIDs addObject:@(mutP.trackID)];
            }
        }
    }

    for (AVAssetTrack *track in audioTracks) {
        if (![coveredIDs containsObject:@(track.trackID)]) {
            AVMutableAudioMixInputParameters *inputParams = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
            inputParams.audioTapProcessor = tap;
            [newParams addObject:inputParams];
            [coveredIDs addObject:@(track.trackID)];
        }
    }
    CFRelease(tap);

    AVMutableAudioMix *audioMix = [AVMutableAudioMix audioMix];
    audioMix.inputParameters = newParams;

    g_inOurSetAudioMix = YES;
    if (orig_itemSetAudioMix) {
        orig_itemSetAudioMix(item, @selector(setAudioMix:), audioMix);
    } else {
        item.audioMix = audioMix;
    }
    g_inOurSetAudioMix = NO;

    if (![objc_getAssociatedObject(item, "iBaalCountedItem") boolValue]) {
        objc_setAssociatedObject(item, "iBaalCountedItem", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        g_cntAVPlayerItems++;
    }
}

static NSHashTable *g_trackedPlayers = nil;

static void registerPlayerForTracking(AVPlayer *player) {
    if (!player) return;
    if (!g_trackedPlayers) g_trackedPlayers = [NSHashTable weakObjectsHashTable];
    if (![g_trackedPlayers containsObject:player]) {
        [g_trackedPlayers addObject:player];
    }
    if (player.currentItem) {
        applyOurTapToItem(player.currentItem, nil, player);
    }
}

static void (*orig_playerReplaceItem)(id, SEL, AVPlayerItem *);
static void hook_playerReplaceItem(AVPlayer *self, SEL _cmd, AVPlayerItem *item) {
    orig_playerReplaceItem(self, _cmd, item);
    registerPlayerForTracking(self);
    applyOurTapToItem(item, nil, self);
}

static void (*orig_playerPlay)(id, SEL);
static void hook_playerPlay(AVPlayer *self, SEL _cmd) {
    registerPlayerForTracking(self);
    orig_playerPlay(self, _cmd);
    if (self.currentItem) applyOurTapToItem(self.currentItem, nil, self);
}

static void (*orig_playerPlayImmediate)(id, SEL, float);
static void hook_playerPlayImmediate(AVPlayer *self, SEL _cmd, float rate) {
    registerPlayerForTracking(self);
    orig_playerPlayImmediate(self, _cmd, rate);
    if (self.currentItem) applyOurTapToItem(self.currentItem, nil, self);
}

static void (*orig_playerSetRate)(id, SEL, float);
static void hook_playerSetRate(AVPlayer *self, SEL _cmd, float rate) {
    registerPlayerForTracking(self);
    orig_playerSetRate(self, _cmd, rate);
    if (rate > 0.0f && self.currentItem) applyOurTapToItem(self.currentItem, nil, self);
}

static void (*orig_queueInsertItem)(id, SEL, AVPlayerItem *, AVPlayerItem *);
static void hook_queueInsertItem(AVQueuePlayer *self, SEL _cmd, AVPlayerItem *item, AVPlayerItem *afterItem) {
    orig_queueInsertItem(self, _cmd, item, afterItem);
    registerPlayerForTracking(self);
    applyOurTapToItem(item, nil, self);
}

static void (*orig_queueAdvance)(id, SEL);
static void hook_queueAdvance(AVQueuePlayer *self, SEL _cmd) {
    orig_queueAdvance(self, _cmd);
    registerPlayerForTracking(self);
    if (self.currentItem) applyOurTapToItem(self.currentItem, nil, self);
}

static void hook_itemSetAudioMix(AVPlayerItem *self, SEL _cmd, AVAudioMix *mix) {
    if (g_inOurSetAudioMix) {
        orig_itemSetAudioMix(self, _cmd, mix);
        return;
    }

    if (!mix) {
        NSArray<AVAssetTrack *> *tracks = collectAudioTracksForItem(self);
        if (tracks.count > 0 && itemHasValidOurTap(self, tracks)) {
            g_cntMixOverwrites++;
            return;
        }
        orig_itemSetAudioMix(self, _cmd, nil);
        return;
    }

    BOOL alreadyHasOurs = NO;
    for (AVAudioMixInputParameters *p in mix.inputParameters) {
        if (isOurTapRef(p.audioTapProcessor)) {
            alreadyHasOurs = YES;
            break;
        }
    }
    if (!alreadyHasOurs) {
        g_cntMixOverwrites++;
        applyOurTapToItem(self, mix, nil);
        return;
    }

    orig_itemSetAudioMix(self, _cmd, mix);
}

// =========================================================================
// LAPIS 3: AVSampleBufferAudioRenderer
// =========================================================================
static void (*orig_enqueueSampleBuffer)(id, SEL, CMSampleBufferRef);
static void hook_enqueueSampleBuffer(AVSampleBufferAudioRenderer *self, SEL _cmd, CMSampleBufferRef sampleBuffer) {
    if (sampleBuffer) {
        g_cntSBRCalls++;
        CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sampleBuffer);
        const AudioStreamBasicDescription *asbd = fmt ? CMAudioFormatDescriptionGetStreamBasicDescription(fmt) : NULL;
        if (asbd) {
            g_lastSBRFormatID = asbd->mFormatID;
            g_lastSBRBits = asbd->mBitsPerChannel;

            if (asbd->mFormatID == kAudioFormatLinearPCM) {
                g_activeEngineHit = 3;
                CMItemCount numSamples = CMSampleBufferGetNumSamples(sampleBuffer);
                g_cntSBRFrames += (uint64_t)numSamples;

                if (g_audioMode != AudioEQPresetModeOff && numSamples > 0) {
                    size_t ablSize = 0;
                    CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sampleBuffer, &ablSize, NULL, 0, NULL, NULL, 0, NULL);
                    if (ablSize > 0) {
                        AudioBufferList *abl = (AudioBufferList *)malloc(ablSize);
                        if (abl) {
                            CMBlockBufferRef retainedBlock = NULL;
                            OSStatus err = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                                sampleBuffer, NULL, abl, ablSize,
                                kCFAllocatorDefault, kCFAllocatorDefault,
                                0, &retainedBlock
                            );
                            if (err == noErr) {
                                processPCMBufferList(abl, asbd, (UInt32)numSamples);
                            }
                            if (retainedBlock) CFRelease(retainedBlock);
                            free(abl);
                        }
                    }
                }
            }
        }
    }
    orig_enqueueSampleBuffer(self, _cmd, sampleBuffer);
}

static BOOL (*orig_avAudioPlayerPlay)(id, SEL);
static BOOL hook_avAudioPlayerPlay(AVAudioPlayer *self, SEL _cmd) {
    g_cntAVAudioPlayerCalls++;
    return orig_avAudioPlayerPlay(self, _cmd);
}

// =========================================================================
// LAPIS 4: App-Only Safe Symbol Rebinding
// =========================================================================
typedef struct {
    AURenderCallback origProc;
    void *origRefCon;
    AudioUnit unit;
} WrappedCallbackCtx;

static OSStatus wrappedInputRenderCallback(void *inRefCon,
                                           AudioUnitRenderActionFlags *ioActionFlags,
                                           const AudioTimeStamp *inTimeStamp,
                                           UInt32 inBusNumber,
                                           UInt32 inNumberFrames,
                                           AudioBufferList *ioData) {
    WrappedCallbackCtx *ctx = (WrappedCallbackCtx *)inRefCon;
    if (!ctx || !ctx->origProc) return -1;

    OSStatus status = ctx->origProc(ctx->origRefCon, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, ioData);
    if (status == noErr && ioData) {
        g_activeEngineHit = 4;
        g_cntAUCallbackFrames += inNumberFrames;
        if (g_audioMode != AudioEQPresetModeOff) {
            AudioStreamBasicDescription asbd = {0};
            UInt32 sz = sizeof(asbd);
            if (AudioUnitGetProperty(ctx->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, inBusNumber, &asbd, &sz) == noErr) {
                processPCMBufferList(ioData, &asbd, inNumberFrames);
            }
        }
    }
    return status;
}

static OSStatus (*orig_AudioUnitSetProperty)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32);
static OSStatus hook_AudioUnitSetProperty(AudioUnit inUnit,
                                          AudioUnitPropertyID inID,
                                          AudioUnitScope inScope,
                                          AudioUnitElement inElement,
                                          const void *inData,
                                          UInt32 inDataSize) {
    if (inID == kAudioUnitProperty_SetRenderCallback && inData && inDataSize >= sizeof(AURenderCallbackStruct)) {
        AudioComponentDescription desc = {0};
        AudioComponent comp = AudioComponentInstanceGetComponent(inUnit);
        if (comp) AudioComponentGetDescription(comp, &desc);
        if (desc.componentType == kAudioUnitType_Output) {
            const AURenderCallbackStruct *origStruct = (const AURenderCallbackStruct *)inData;
            if (origStruct->inputProc && origStruct->inputProc != wrappedInputRenderCallback) {
                WrappedCallbackCtx *ctx = (WrappedCallbackCtx *)calloc(1, sizeof(WrappedCallbackCtx));
                if (ctx) {
                    ctx->origProc = origStruct->inputProc;
                    ctx->origRefCon = origStruct->inputProcRefCon;
                    ctx->unit = inUnit;
                    AURenderCallbackStruct newStruct = { wrappedInputRenderCallback, ctx };
                    return orig_AudioUnitSetProperty(inUnit, inID, inScope, inElement, &newStruct, sizeof(newStruct));
                }
            }
        }
    }
    return orig_AudioUnitSetProperty(inUnit, inID, inScope, inElement, inData, inDataSize);
}

static OSStatus (*orig_AudioQueueEnqueueBuffer)(AudioQueueRef, AudioQueueBufferRef, UInt32, const AudioStreamPacketDescription *);
static OSStatus hook_AudioQueueEnqueueBuffer(AudioQueueRef inAQ,
                                             AudioQueueBufferRef inBuffer,
                                             UInt32 inNumPacketDescs,
                                             const AudioStreamPacketDescription *inPacketDescs) {
    if (inAQ && inBuffer && inBuffer->mAudioData && inBuffer->mAudioDataByteSize > 0) {
        AudioStreamBasicDescription asbd = {0};
        UInt32 sz = sizeof(asbd);
        if (AudioQueueGetProperty(inAQ, kAudioQueueProperty_StreamDescription, &asbd, &sz) == noErr &&
            asbd.mFormatID == kAudioFormatLinearPCM && asbd.mBytesPerFrame > 0) {
            UInt32 frames = inBuffer->mAudioDataByteSize / asbd.mBytesPerFrame;
            g_activeEngineHit = 5;
            g_cntAQFrames += frames;
            if (g_audioMode != AudioEQPresetModeOff) {
                AudioBufferList abl;
                abl.mNumberBuffers = 1;
                abl.mBuffers[0].mNumberChannels = asbd.mChannelsPerFrame;
                abl.mBuffers[0].mDataByteSize = inBuffer->mAudioDataByteSize;
                abl.mBuffers[0].mData = inBuffer->mAudioData;
                processPCMBufferList(&abl, &asbd, frames);
            }
        }
    }
    return orig_AudioQueueEnqueueBuffer(inAQ, inBuffer, inNumPacketDescs, inPacketDescs);
}

struct rebinding_entry {
    const char *name;
    void *replacement;
    void **replaced;
};

static void perform_rebinding_with_section(struct rebinding_entry *rebindings,
                                           size_t rebindings_nel,
                                           section_t *section,
                                           intptr_t slide,
                                           nlist_t *symtab,
                                           char *strtab,
                                           uint32_t *indirect_symtab) {
    uint32_t *indirect_symbol_indices = indirect_symtab + section->reserved1;
    void **indirect_symbol_bindings = (void **)((uintptr_t)slide + section->addr);

    for (uint32_t i = 0; i < section->size / sizeof(void *); i++) {
        uint32_t symtab_index = indirect_symbol_indices[i];
        if (symtab_index == INDIRECT_SYMBOL_ABS || symtab_index == INDIRECT_SYMBOL_LOCAL ||
            symtab_index == (INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS)) continue;
        uint32_t strtab_offset = symtab[symtab_index].n_un.n_strx;
        char *symbol_name = strtab + strtab_offset;
        if (strnlen(symbol_name, 2) < 2) continue;

        for (size_t j = 0; j < rebindings_nel; j++) {
            if (strcmp(&symbol_name[1], rebindings[j].name) == 0) {
                void **slot = &indirect_symbol_bindings[i];
                if (*slot == rebindings[j].replacement) break;

                vm_address_t page_start = (vm_address_t)slot & ~(vm_page_size - 1);
                kern_return_t kr = vm_protect(mach_task_self(), page_start, vm_page_size, FALSE, VM_PROT_READ | VM_PROT_WRITE);
                if (kr != KERN_SUCCESS) {
                    kr = vm_protect(mach_task_self(), page_start, vm_page_size, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
                }
                if (kr == KERN_SUCCESS) {
                    if (rebindings[j].replaced != NULL && *(rebindings[j].replaced) == NULL) {
                        *(rebindings[j].replaced) = *slot;
                    }
                    *slot = rebindings[j].replacement;
                    vm_protect(mach_task_self(), page_start, vm_page_size, FALSE, VM_PROT_READ);
                }
                break;
            }
        }
    }
}

static void rebind_app_only_image(struct rebinding_entry *rebindings,
                                  size_t rebindings_nel,
                                  const struct mach_header *header,
                                  intptr_t slide) {
    Dl_info info;
    if (dladdr(header, &info) == 0 || !info.dli_fname) return;

    if (strstr(info.dli_fname, ".app/") == NULL) return;
    if (strstr(info.dli_fname, "SpatialAudio8DEQ") != NULL) return;

    segment_command_t *cur_seg_cmd;
    segment_command_t *linkedit_segment = NULL;
    struct symtab_command *symtab_cmd = NULL;
    struct dysymtab_command *dysymtab_cmd = NULL;

    uintptr_t cur = (uintptr_t)header + sizeof(mach_header_t);
    for (uint32_t i = 0; i < header->ncmds; i++, cur += cur_seg_cmd->cmdsize) {
        cur_seg_cmd = (segment_command_t *)cur;
        if (cur_seg_cmd->cmd == LC_SEGMENT_ARCH_DEPENDENT) {
            if (strcmp(cur_seg_cmd->segname, SEG_LINKEDIT) == 0) linkedit_segment = cur_seg_cmd;
        } else if (cur_seg_cmd->cmd == LC_SYMTAB) {
            symtab_cmd = (struct symtab_command *)cur_seg_cmd;
        } else if (cur_seg_cmd->cmd == LC_DYSYMTAB) {
            dysymtab_cmd = (struct dysymtab_command *)cur_seg_cmd;
        }
    }

    if (!symtab_cmd || !dysymtab_cmd || !linkedit_segment || !dysymtab_cmd->nindirectsyms) return;

    uintptr_t linkedit_base = (uintptr_t)slide + linkedit_segment->vmaddr - linkedit_segment->fileoff;
    nlist_t *symtab = (nlist_t *)(linkedit_base + symtab_cmd->symoff);
    char *strtab = (char *)(linkedit_base + symtab_cmd->stroff);
    uint32_t *indirect_symtab = (uint32_t *)(linkedit_base + dysymtab_cmd->indirectsymoff);

    cur = (uintptr_t)header + sizeof(mach_header_t);
    for (uint32_t i = 0; i < header->ncmds; i++, cur += cur_seg_cmd->cmdsize) {
        cur_seg_cmd = (segment_command_t *)cur;
        if (cur_seg_cmd->cmd == LC_SEGMENT_ARCH_DEPENDENT) {
            if (strcmp(cur_seg_cmd->segname, SEG_DATA) != 0 &&
                strcmp(cur_seg_cmd->segname, "__DATA_CONST") != 0) continue;
            for (uint32_t j = 0; j < cur_seg_cmd->nsects; j++) {
                section_t *sect = (section_t *)(cur + sizeof(segment_command_t)) + j;
                uint8_t type = sect->flags & SECTION_TYPE;
                if (type == S_LAZY_SYMBOL_POINTERS || type == S_NON_LAZY_SYMBOL_POINTERS) {
                    perform_rebinding_with_section(rebindings, rebindings_nel, sect, slide, symtab, strtab, indirect_symtab);
                }
            }
        }
    }
}

static struct rebinding_entry g_appAudioRebindings[2];
static void on_dyld_image_added(const struct mach_header *mh, intptr_t vmaddr_slide) {
    rebind_app_only_image(g_appAudioRebindings, 2, mh, vmaddr_slide);
}

// =========================================================================
// Helper Diagnostik
// =========================================================================
static NSString *fourCCToString(uint32_t code) {
    if (code == 0) return @"none";
    char c[5];
    c[0] = (char)((code >> 24) & 0xFF);
    c[1] = (char)((code >> 16) & 0xFF);
    c[2] = (char)((code >> 8) & 0xFF);
    c[3] = (char)(code & 0xFF);
    c[4] = '\0';
    for (int i = 0; i < 4; i++) {
        if (c[i] < 32 || c[i] > 126) c[i] = '?';
    }
    return [NSString stringWithUTF8String:c];
}

static NSString *buildDiagnosticReport(void) {
    AVAudioSession *sess = [AVAudioSession sharedInstance];
    return [NSString stringWithFormat:
            @"Mode: %ld | FS: %.0f Hz | Bands: %d\n"
            @"Active Hit: %d\n"
            @"• AVPlayer Tap: items=%llu, prep=%llu, fin=%llu\n"
            @"• Tap Frames: %llu (%uch, %u-bit)\n"
            @"• Mix Overwrites: %llu | Rebinds: %llu\n"
            @"• Last Asset: %s\n"
            @"• Engine: %llu/%llu | SBR: %llu (%@)\n"
            @"• Session: %@ (SR=%.0f)",
            (long)g_audioMode, g_currentSampleRate, g_bandCount,
            g_activeEngineHit,
            g_cntAVPlayerItems, g_cntTapPrepare, g_cntTapFinalize,
            g_cntAVPlayerTapFrames, g_lastTapCh, g_lastTapBits,
            g_cntMixOverwrites, g_cntMicroSeeks,
            g_lastAssetInfo,
            g_cntEngineStarts, g_cntEngineFrames, g_cntSBRCalls, fourCCToString(g_lastSBRFormatID),
            sess.category ?: @"?", sess.sampleRate];
}

// =========================================================================
// Compact Translucent Brand Card Menu (Tahan 3 Jari)
// =========================================================================
static UIImage *g_brandLogoImage = nil;

static UIImage *loadBrandLogoImage(void) {
    if (g_brandLogoImage) return g_brandLogoImage;

    NSBundle *mainB = [NSBundle mainBundle];
    NSArray<NSString *> *candidates = @[
        @"ibaal_logo", @"ibaal-logo", @"iBaalLogo", @"brand_logo", @"logo_ibaal",
        @"iBaalCertLogo", @"cert_logo", @"ibaal_cert"
    ];
    for (NSString *name in candidates) {
        UIImage *img = [UIImage imageNamed:name];
        if (!img && mainB) {
            NSString *p = [mainB pathForResource:name ofType:@"png"];
            if (!p) p = [mainB pathForResource:name ofType:@"jpg"];
            if (!p) p = [mainB pathForResource:name ofType:@"jpeg"];
            if (p) img = [UIImage imageWithContentsOfFile:p];
        }
        if (img) {
            g_brandLogoImage = img;
            return img;
        }
    }

    // Fallback vektor bergaya emblem iBaal (lingkaran silver + merah + tipografi iBaal)
    CGSize sz = CGSizeMake(88, 88);
    UIGraphicsImageRenderer *ren = [[UIGraphicsImageRenderer alloc] initWithSize:sz];
    g_brandLogoImage = [ren imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull ctx) {
        CGContextRef c = ctx.CGContext;
        CGRect outer = CGRectInset(CGRectMake(0, 0, sz.width, sz.height), 3, 3);

        CGContextSetFillColorWithColor(c, [[UIColor blackColor] colorWithAlphaComponent:0.78].CGColor);
        CGContextFillEllipseInRect(c, outer);

        CGContextSetStrokeColorWithColor(c, [UIColor colorWithWhite:0.88 alpha:0.95].CGColor);
        CGContextSetLineWidth(c, 2.5);
        CGContextStrokeEllipseInRect(c, outer);

        CGRect inner = CGRectInset(outer, 5.5, 5.5);
        CGContextSetStrokeColorWithColor(c, [UIColor colorWithRed:0.68 green:0.12 blue:0.16 alpha:0.95].CGColor);
        CGContextSetLineWidth(c, 2.0);
        CGContextStrokeEllipseInRect(c, inner);

        NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
        ps.alignment = NSTextAlignmentCenter;
        NSDictionary *titleAttr = @{
            NSFontAttributeName: [UIFont systemFontOfSize:20 weight:UIFontWeightBlack],
            NSForegroundColorAttributeName: [UIColor whiteColor],
            NSParagraphStyleAttributeName: ps
        };
        [@"iBaal" drawInRect:CGRectMake(6, 26, sz.width - 12, 24) withAttributes:titleAttr];

        NSDictionary *subAttr = @{
            NSFontAttributeName: [UIFont systemFontOfSize:7 weight:UIFontWeightBold],
            NSForegroundColorAttributeName: [UIColor colorWithWhite:0.82 alpha:0.95],
            NSParagraphStyleAttributeName: ps
        };
        [@"CERT STORE" drawInRect:CGRectMake(8, 49, sz.width - 16, 12) withAttributes:subAttr];
    }];
    return g_brandLogoImage;
}

@interface iBaalAudioGestureHandler : NSObject <UIDocumentPickerDelegate>
+ (instancetype)shared;
- (void)handleThreeFingerHold:(UILongPressGestureRecognizer *)sender;
@end

@interface iBaalCompactCardOverlay : UIView
@property (nonatomic, strong) UIView *cardContainer;
@property (nonatomic, copy) void (^onSelectMode)(AudioEQPresetMode mode);
@property (nonatomic, copy) void (^onSelectSavedLua)(void);
@property (nonatomic, copy) void (^onImportLua)(void);
@property (nonatomic, copy) void (^onShowDiag)(void);
- (void)dismissAnimated;
@end

@implementation iBaalCompactCardOverlay

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.28];
        UITapGestureRecognizer *bgTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleBgTap:)];
        [self addGestureRecognizer:bgTap];
        [self buildCompactCard];
    }
    return self;
}

- (void)handleBgTap:(UITapGestureRecognizer *)tap {
    CGPoint pt = [tap locationInView:self];
    if (!CGRectContainsPoint(self.cardContainer.frame, pt)) {
        [self dismissAnimated];
    }
}

- (UIButton *)makeModeButtonWithTitle:(NSString *)title
                             subtitle:(NSString *)subtitle
                                 isOn:(BOOL)isOn
                          destructive:(BOOL)destructive
                                  tag:(NSInteger)tag {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.tag = tag;
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    btn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    btn.layer.cornerRadius = 11;
    btn.layer.borderWidth = 1.0;

    if (destructive) {
        btn.backgroundColor = [[UIColor colorWithRed:0.65 green:0.12 blue:0.16 alpha:1.0] colorWithAlphaComponent:0.34];
        btn.layer.borderColor = [[UIColor colorWithRed:0.95 green:0.32 blue:0.36 alpha:1.0] colorWithAlphaComponent:0.55].CGColor;
    } else if (isOn) {
        btn.backgroundColor = [[UIColor colorWithRed:0.72 green:0.14 blue:0.18 alpha:1.0] colorWithAlphaComponent:0.46];
        btn.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.55].CGColor;
    } else {
        btn.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.11];
        btn.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.20].CGColor;
    }

    NSString *full = subtitle.length > 0 ? [NSString stringWithFormat:@"%@\n%@", title, subtitle] : title;
    NSMutableAttributedString *attr = [[NSMutableAttributedString alloc] initWithString:full];
    UIColor *mainColor = destructive ? [UIColor colorWithRed:1.0 green:0.45 blue:0.48 alpha:1.0] : [UIColor whiteColor];
    [attr addAttributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold],
        NSForegroundColorAttributeName: mainColor
    } range:NSMakeRange(0, title.length)];

    if (subtitle.length > 0) {
        NSRange subRange = NSMakeRange(title.length + 1, subtitle.length);
        [attr addAttributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:10 weight:UIFontWeightMedium],
            NSForegroundColorAttributeName: [UIColor colorWithWhite:0.85 alpha:0.88]
        } range:subRange];
    }

    [btn setAttributedTitle:attr forState:UIControlStateNormal];
    btn.titleLabel.numberOfLines = 2;
    btn.titleEdgeInsets = UIEdgeInsetsMake(6, 12, 6, 10);
    [btn addTarget:self action:@selector(handleButtonTap:) forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)handleButtonTap:(UIButton *)sender {
    NSInteger t = sender.tag;
    AudioEQPresetMode chosen = AudioEQPresetModeSpatialWide;
    BOOL isMode = NO;
    BOOL isLuaSaved = NO;
    BOOL isImport = NO;
    BOOL isDiag = NO;

    switch (t) {
        case 1: chosen = AudioEQPresetModeSpatialWide; isMode = YES; break;
        case 2: chosen = AudioEQPresetMode8DPure; isMode = YES; break;
        case 3: chosen = AudioEQPresetModeSpatial8D; isMode = YES; break;
        case 4: chosen = AudioEQPresetModeBassClarity; isMode = YES; break;
        case 5: isLuaSaved = YES; break;
        case 6: isImport = YES; break;
        case 7: isDiag = YES; break;
        case 8: chosen = AudioEQPresetModeOff; isMode = YES; break;
        default: [self dismissAnimated]; return;
    }

    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.14 animations:^{
        weakSelf.cardContainer.alpha = 0.0;
        weakSelf.alpha = 0.0;
    } completion:^(BOOL finished) {
        [weakSelf removeFromSuperview];
        if (isMode && weakSelf.onSelectMode) weakSelf.onSelectMode(chosen);
        else if (isLuaSaved && weakSelf.onSelectSavedLua) weakSelf.onSelectSavedLua();
        else if (isImport && weakSelf.onImportLua) weakSelf.onImportLua();
        else if (isDiag && weakSelf.onShowDiag) weakSelf.onShowDiag();
    }];
}

- (void)buildCompactCard {
    CGFloat maxW = MIN(self.bounds.size.width - 36, 336.0);
    UIView *card = [[UIView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.layer.cornerRadius = 22;
    card.layer.masksToBounds = YES;
    card.layer.borderWidth = 1.1;
    card.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.28].CGColor;
    self.cardContainer = card;

    // Sedikit transparan ala frosted glass gelap agar background lagu tetap terlihat samar
    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleDark];
    UIVisualEffectView *blurView = [[UIVisualEffectView alloc] initWithEffect:blur];
    blurView.translatesAutoresizingMaskIntoConstraints = NO;
    blurView.alpha = 0.84;
    [card addSubview:blurView];

    UIView *tintLayer = [[UIView alloc] init];
    tintLayer.translatesAutoresizingMaskIntoConstraints = NO;
    tintLayer.backgroundColor = [[UIColor colorWithRed:0.12 green:0.13 blue:0.16 alpha:1.0] colorWithAlphaComponent:0.52];
    [card addSubview:tintLayer];

    UIImageView *logoView = [[UIImageView alloc] initWithImage:loadBrandLogoImage()];
    logoView.translatesAutoresizingMaskIntoConstraints = NO;
    logoView.contentMode = UIViewContentModeScaleAspectFit;
    logoView.layer.cornerRadius = 24;
    logoView.layer.masksToBounds = YES;
    [card addSubview:logoView];

    UILabel *brandTitle = [[UILabel alloc] init];
    brandTitle.translatesAutoresizingMaskIntoConstraints = NO;
    brandTitle.text = @"iBaal Cert Store";
    brandTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    brandTitle.textColor = [UIColor whiteColor];
    [card addSubview:brandTitle];

    NSString *engLine = @"Menunggu audio...";
    if (g_activeEngineHit == 1) engLine = [NSString stringWithFormat:@"Engine aktif • %llu frame", g_cntEngineFrames];
    else if (g_activeEngineHit == 2) engLine = [NSString stringWithFormat:@"AVPlayer Tap aktif • %llu frame", g_cntAVPlayerTapFrames];
    else if (g_activeEngineHit == 3) engLine = [NSString stringWithFormat:@"SampleBuffer aktif • %llu frame", g_cntSBRFrames];
    else if (g_activeEngineHit == 4) engLine = @"AudioUnit CB aktif";
    else if (g_activeEngineHit == 5) engLine = @"AudioQueue PCM aktif";

    UILabel *subLabel = [[UILabel alloc] init];
    subLabel.translatesAutoresizingMaskIntoConstraints = NO;
    subLabel.text = [NSString stringWithFormat:@"ibaal.my.id • %@", engLine];
    subLabel.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightMedium];
    subLabel.textColor = [UIColor colorWithWhite:0.84 alpha:0.9];
    subLabel.numberOfLines = 1;
    [card addSubview:subLabel];

    AudioEQPresetMode curMode = g_audioMode;
    UIStackView *stack = [[UIStackView alloc] init];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 6;
    stack.distribution = UIStackViewDistributionFillEqually;

    [stack addArrangedSubview:[self makeModeButtonWithTitle:@"Spatial Wide + Lossless Bass"
                                                  subtitle:@"Panggung lebar & sub-bass bersih"
                                                      isOn:(curMode == AudioEQPresetModeSpatialWide)
                                               destructive:NO
                                                       tag:1]];

    [stack addArrangedSubview:[self makeModeButtonWithTitle:@"8D Only (Loudness Boost)"
                                                  subtitle:@"Putaran 8D tanpa EQ, volume kencang"
                                                      isOn:(curMode == AudioEQPresetMode8DPure)
                                               destructive:NO
                                                       tag:2]];

    [stack addArrangedSubview:[self makeModeButtonWithTitle:@"8D Orbit + Clean Lossless Bass"
                                                  subtitle:@"Putaran 8D halus + EQ Lossless"
                                                      isOn:(curMode == AudioEQPresetModeSpatial8D)
                                               destructive:NO
                                                       tag:3]];

    [stack addArrangedSubview:[self makeModeButtonWithTitle:@"Lossless Bass + Clarity"
                                                  subtitle:@"Stereo murni sub-bass & vokal jelas"
                                                      isOn:(curMode == AudioEQPresetModeBassClarity)
                                               destructive:NO
                                                       tag:4]];

    NSString *luaPath = savedLuaPresetPath();
    if ([[NSFileManager defaultManager] fileExistsAtPath:luaPath]) {
        NSString *luaSub = [NSString stringWithFormat:@"%s (%d band)", g_customPresetName, g_bandCount];
        [stack addArrangedSubview:[self makeModeButtonWithTitle:@"Preset Lua Tersimpan"
                                                      subtitle:luaSub
                                                          isOn:(curMode == AudioEQPresetModeCustomLua)
                                                   destructive:NO
                                                           tag:5]];
    }

    UIStackView *bottomRow = [[UIStackView alloc] init];
    bottomRow.translatesAutoresizingMaskIntoConstraints = NO;
    bottomRow.axis = UILayoutConstraintAxisHorizontal;
    bottomRow.spacing = 6;
    bottomRow.distribution = UIStackViewDistributionFillEqually;

    UIButton *importBtn = [self makeModeButtonWithTitle:@"Import .lua" subtitle:@"" isOn:NO destructive:NO tag:6];
    importBtn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;
    UIButton *diagBtn = [self makeModeButtonWithTitle:@"Diagnostik" subtitle:@"" isOn:NO destructive:NO tag:7];
    diagBtn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;
    [bottomRow addArrangedSubview:importBtn];
    [bottomRow addArrangedSubview:diagBtn];
    [stack addArrangedSubview:bottomRow];

    UIButton *offBtn = [self makeModeButtonWithTitle:@"OFF (Audio Original)"
                                            subtitle:@""
                                                isOn:(curMode == AudioEQPresetModeOff)
                                         destructive:YES
                                                 tag:8];
    offBtn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;
    [stack addArrangedSubview:offBtn];

    [card addSubview:stack];
    [self addSubview:card];

    for (UIView *v in stack.arrangedSubviews) {
        if ([v isKindOfClass:[UIButton class]]) {
            [v.heightAnchor constraintGreaterThanOrEqualToConstant:36].active = YES;
        } else if (v == bottomRow) {
            [v.heightAnchor constraintGreaterThanOrEqualToConstant:34].active = YES;
        }
    }

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:maxW],

        [blurView.topAnchor constraintEqualToAnchor:card.topAnchor],
        [blurView.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],
        [blurView.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
        [blurView.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],

        [tintLayer.topAnchor constraintEqualToAnchor:card.topAnchor],
        [tintLayer.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],
        [tintLayer.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
        [tintLayer.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],

        [logoView.topAnchor constraintEqualToAnchor:card.topAnchor constant:14],
        [logoView.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [logoView.widthAnchor constraintEqualToConstant:48],
        [logoView.heightAnchor constraintEqualToConstant:48],

        [brandTitle.topAnchor constraintEqualToAnchor:card.topAnchor constant:17],
        [brandTitle.leadingAnchor constraintEqualToAnchor:logoView.trailingAnchor constant:10],
        [brandTitle.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],

        [subLabel.topAnchor constraintEqualToAnchor:brandTitle.bottomAnchor constant:2],
        [subLabel.leadingAnchor constraintEqualToAnchor:logoView.trailingAnchor constant:10],
        [subLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],

        [stack.topAnchor constraintEqualToAnchor:logoView.bottomAnchor constant:12],
        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-12],
        [stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12]
    ]];

    card.alpha = 0.0;
    card.transform = CGAffineTransformMakeScale(0.94, 0.94);
    self.alpha = 0.0;
}

- (void)presentAnimated {
    [UIView animateWithDuration:0.18 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:0.4 options:UIViewAnimationOptionCurveEaseOut animations:^{
        self.alpha = 1.0;
        self.cardContainer.alpha = 1.0;
        self.cardContainer.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)dismissAnimated {
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.15 animations:^{
        weakSelf.alpha = 0.0;
        weakSelf.cardContainer.alpha = 0.0;
        weakSelf.cardContainer.transform = CGAffineTransformMakeScale(0.95, 0.95);
    } completion:^(BOOL finished) {
        [weakSelf removeFromSuperview];
    }];
}
@end

@implementation iBaalAudioGestureHandler
+ (instancetype)shared {
    static iBaalAudioGestureHandler *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ inst = [[iBaalAudioGestureHandler alloc] init]; });
    return inst;
}

- (UIWindow *)activeKeyWindow {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.isKeyWindow) return w;
            }
        }
    }
    return nil;
}

- (UIViewController *)topViewController {
    UIWindow *keyWin = [self activeKeyWindow];
    UIViewController *vc = keyWin.rootViewController;
    while (vc.presentedViewController) {
        vc = vc.presentedViewController;
    }
    return vc;
}

- (void)showToast:(NSString *)text {
    UIWindow *keyWin = [self activeKeyWindow];
    if (!keyWin) return;

    UILabel *banner = [[UILabel alloc] initWithFrame:CGRectMake(24, 58, keyWin.bounds.size.width - 48, 38)];
    banner.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.74];
    banner.textColor = [UIColor whiteColor];
    banner.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    banner.textAlignment = NSTextAlignmentCenter;
    banner.layer.cornerRadius = 12;
    banner.layer.borderWidth = 0.8;
    banner.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.22].CGColor;
    banner.clipsToBounds = YES;
    banner.text = text;
    banner.alpha = 0.0;
    [keyWin addSubview:banner];

    [UIView animateWithDuration:0.18 animations:^{
        banner.alpha = 1.0;
    } completion:^(BOOL finished) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [UIView animateWithDuration:0.22 animations:^{
                banner.alpha = 0.0;
            } completion:^(BOOL done) {
                [banner removeFromSuperview];
            }];
        });
    }];
}

- (void)forceRebindAllActivePlayers {
    for (AVPlayer *p in g_trackedPlayers) {
        AVPlayerItem *item = p.currentItem;
        if (!item) continue;
        applyOurTapToItem(item, nil, p);
    }
}

- (void)openDiagnosticAlert {
    UIViewController *topVC = [self topViewController];
    if (!topVC) return;
    NSString *report = buildDiagnosticReport();
    UIAlertController *diag = [UIAlertController alertControllerWithTitle:@"Diagnostik Audio Engine"
                                                                  message:report
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [diag addAction:[UIAlertAction actionWithTitle:@"Copy Log" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull a) {
        [UIPasteboard generalPasteboard].string = report;
        [self showToast:@"Log Diagnostik Disalin!"];
    }]];
    [diag addAction:[UIAlertAction actionWithTitle:@"Tutup" style:UIAlertActionStyleCancel handler:nil]];
    [topVC presentViewController:diag animated:YES completion:nil];
}

- (void)openLuaPicker {
    UIViewController *topVC = [self topViewController];
    if (!topVC) return;
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeItem] asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [topVC presentViewController:picker animated:YES completion:nil];
}

- (void)handleThreeFingerHold:(UILongPressGestureRecognizer *)sender {
    if (sender.state != UIGestureRecognizerStateBegan) return;
    UIWindow *keyWin = [self activeKeyWindow];
    if (!keyWin) return;

    if ([keyWin viewWithTag:998877]) return;

    for (AVPlayer *p in g_trackedPlayers) {
        if (p.currentItem) applyOurTapToItem(p.currentItem, nil, p);
    }

    iBaalCompactCardOverlay *overlay = [[iBaalCompactCardOverlay alloc] initWithFrame:keyWin.bounds];
    overlay.tag = 998877;
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    __weak typeof(self) weakSelf = self;
    overlay.onSelectMode = ^(AudioEQPresetMode mode) {
        if (mode == AudioEQPresetModeSpatialWide) {
            loadDefaultLosslessBands(g_currentSampleRate);
            g_audioMode = mode;
            [weakSelf forceRebindAllActivePlayers];
            [weakSelf showToast:@"iBaal Cert Store • Spatial Wide ON"];
        } else if (mode == AudioEQPresetMode8DPure) {
            g_orbitDurationSec = 6.5f;
            resetDSPFilterStates();
            g_audioMode = mode;
            [weakSelf forceRebindAllActivePlayers];
            [weakSelf showToast:@"iBaal Cert Store • 8D Only Loud ON"];
        } else if (mode == AudioEQPresetModeSpatial8D) {
            loadDefaultLosslessBands(g_currentSampleRate);
            g_audioMode = mode;
            [weakSelf forceRebindAllActivePlayers];
            [weakSelf showToast:@"iBaal Cert Store • 8D Orbit + Bass ON"];
        } else if (mode == AudioEQPresetModeBassClarity) {
            loadDefaultLosslessBands(g_currentSampleRate);
            g_audioMode = mode;
            [weakSelf forceRebindAllActivePlayers];
            [weakSelf showToast:@"iBaal Cert Store • Bass + Clarity ON"];
        } else if (mode == AudioEQPresetModeOff) {
            g_audioMode = mode;
            [weakSelf showToast:@"iBaal Cert Store • Audio EQ: OFF"];
        }
    };

    overlay.onSelectSavedLua = ^{
        NSString *luaPath = savedLuaPresetPath();
        if (parseAndApplyLuaFile(luaPath, g_currentSampleRate)) {
            [weakSelf forceRebindAllActivePlayers];
            [weakSelf showToast:[NSString stringWithFormat:@"Aktif: %s (%d band)", g_customPresetName, g_bandCount]];
        } else {
            [weakSelf showToast:@"Gagal membaca preset.lua"];
        }
    };

    overlay.onImportLua = ^{
        [weakSelf openLuaPicker];
    };

    overlay.onShowDiag = ^{
        [weakSelf openDiagnosticAlert];
    };

    [keyWin addSubview:overlay];
    [overlay presentAnimated];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *pickedURL = urls.firstObject;
    if (!pickedURL) return;

    NSString *destPath = savedLuaPresetPath();
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:destPath error:nil];
    [fm copyItemAtURL:pickedURL toURL:[NSURL fileURLWithPath:destPath] error:nil];

    if (parseAndApplyLuaFile(destPath, g_currentSampleRate)) {
        [self forceRebindAllActivePlayers];
        [self showToast:[NSString stringWithFormat:@"Imported: %s (%d band)", g_customPresetName, g_bandCount]];
    } else {
        [self showToast:@"Format preset.lua tidak valid!"];
    }
}
@end

static void attachThreeFingerHoldToWindow(UIWindow *window) {
    if (!window) return;
    if ([objc_getAssociatedObject(window, "iBaalEQHoldAttached") boolValue]) return;
    for (UIGestureRecognizer *gr in window.gestureRecognizers) {
        if ([gr.name isEqualToString:@"iBaalAudioEQHold"]) {
            objc_setAssociatedObject(window, "iBaalEQHoldAttached", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return;
        }
    }
    UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc] initWithTarget:[iBaalAudioGestureHandler shared] action:@selector(handleThreeFingerHold:)];
    hold.numberOfTouchesRequired = 3;
    hold.minimumPressDuration = 0.35;
    hold.cancelsTouchesInView = NO;
    hold.name = @"iBaalAudioEQHold";
    [window addGestureRecognizer:hold];
    objc_setAssociatedObject(window, "iBaalEQHoldAttached", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

__attribute__((constructor))
static void initSpatialAudio8DEQ(void) {
    loadDefaultLosslessBands(44100.0f);

    NSString *luaPath = savedLuaPresetPath();
    if ([[NSFileManager defaultManager] fileExistsAtPath:luaPath]) {
        parseAndApplyLuaFile(luaPath, 44100.0f);
    }

    // 1. Hook AVAudioEngine
    Class engineCls = [AVAudioEngine class];
    Method mEngStart = class_getInstanceMethod(engineCls, @selector(startAndReturnError:));
    if (mEngStart) {
        orig_engineStart = (BOOL (*)(id, SEL, NSError * __autoreleasing *))method_getImplementation(mEngStart);
        method_setImplementation(mEngStart, (IMP)hook_engineStart);
    }
    Method mEngPrep = class_getInstanceMethod(engineCls, @selector(prepare));
    if (mEngPrep) {
        orig_enginePrepare = (void (*)(id, SEL))method_getImplementation(mEngPrep);
        method_setImplementation(mEngPrep, (IMP)hook_enginePrepare);
    }

    // 2. Hook AVPlayer, AVQueuePlayer & AVPlayerItem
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
    Method mPlayImm = class_getInstanceMethod(playerCls, @selector(playImmediatelyAtRate:));
    if (mPlayImm) {
        orig_playerPlayImmediate = (void (*)(id, SEL, float))method_getImplementation(mPlayImm);
        method_setImplementation(mPlayImm, (IMP)hook_playerPlayImmediate);
    }
    Method mSetRate = class_getInstanceMethod(playerCls, @selector(setRate:));
    if (mSetRate) {
        orig_playerSetRate = (void (*)(id, SEL, float))method_getImplementation(mSetRate);
        method_setImplementation(mSetRate, (IMP)hook_playerSetRate);
    }

    Class queueCls = [AVQueuePlayer class];
    Method mInsert = class_getInstanceMethod(queueCls, @selector(insertItem:afterItem:));
    if (mInsert) {
        orig_queueInsertItem = (void (*)(id, SEL, AVPlayerItem *, AVPlayerItem *))method_getImplementation(mInsert);
        method_setImplementation(mInsert, (IMP)hook_queueInsertItem);
    }
    Method mAdvance = class_getInstanceMethod(queueCls, @selector(advanceToNextItem));
    if (mAdvance) {
        orig_queueAdvance = (void (*)(id, SEL))method_getImplementation(mAdvance);
        method_setImplementation(mAdvance, (IMP)hook_queueAdvance);
    }

    Class itemCls = [AVPlayerItem class];
    Method mSetMix = class_getInstanceMethod(itemCls, @selector(setAudioMix:));
    if (mSetMix) {
        orig_itemSetAudioMix = (void (*)(id, SEL, AVAudioMix *))method_getImplementation(mSetMix);
        method_setImplementation(mSetMix, (IMP)hook_itemSetAudioMix);
    }

    // 3. Hook AVSampleBufferAudioRenderer
    Class sbRendererCls = [AVSampleBufferAudioRenderer class];
    if (sbRendererCls) {
        Method mEnqueue = class_getInstanceMethod(sbRendererCls, @selector(enqueueSampleBuffer:));
        if (mEnqueue) {
            orig_enqueueSampleBuffer = (void (*)(id, SEL, CMSampleBufferRef))method_getImplementation(mEnqueue);
            method_setImplementation(mEnqueue, (IMP)hook_enqueueSampleBuffer);
        }
    }

    Class avapCls = [AVAudioPlayer class];
    if (avapCls) {
        Method mAvapPlay = class_getInstanceMethod(avapCls, @selector(play));
        if (mAvapPlay) {
            orig_avAudioPlayerPlay = (BOOL (*)(id, SEL))method_getImplementation(mAvapPlay);
            method_setImplementation(mAvapPlay, (IMP)hook_avAudioPlayerPlay);
        }
    }

    // 4. App-Only Safe Rebinding
    orig_AudioUnitSetProperty = (OSStatus (*)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32))dlsym(RTLD_DEFAULT, "AudioUnitSetProperty");
    orig_AudioQueueEnqueueBuffer = (OSStatus (*)(AudioQueueRef, AudioQueueBufferRef, UInt32, const AudioStreamPacketDescription *))dlsym(RTLD_DEFAULT, "AudioQueueEnqueueBuffer");

    g_appAudioRebindings[0] = (struct rebinding_entry){
        "AudioUnitSetProperty",
        (void *)hook_AudioUnitSetProperty,
        (void **)&orig_AudioUnitSetProperty
    };
    g_appAudioRebindings[1] = (struct rebinding_entry){
        "AudioQueueEnqueueBuffer",
        (void *)hook_AudioQueueEnqueueBuffer,
        (void **)&orig_AudioQueueEnqueueBuffer
    };
    _dyld_register_func_for_add_image(on_dyld_image_added);

    [[NSNotificationCenter defaultCenter] addObserverForName:AVPlayerItemNewAccessLogEntryNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification * _Nonnull note) {
        AVPlayerItem *item = (AVPlayerItem *)note.object;
        if ([item isKindOfClass:[AVPlayerItem class]]) {
            applyOurTapToItem(item, nil, nil);
        }
    }];

    // Watchdog aman tanpa micro-seek paksa pada stream HLS
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSTimer scheduledTimerWithTimeInterval:0.6 repeats:YES block:^(NSTimer * _Nonnull timer) {
            for (AVPlayer *p in g_trackedPlayers) {
                AVPlayerItem *item = p.currentItem;
                if (!item) continue;
                applyOurTapToItem(item, nil, p);
            }
        }];
    });

    [[NSNotificationCenter defaultCenter] addObserverForName:UIWindowDidBecomeKeyNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification * _Nonnull note) {
        UIWindow *win = (UIWindow *)note.object;
        if ([win isKindOfClass:[UIWindow class]]) {
            attachThreeFingerHoldToWindow(win);
        }
    }];
}
