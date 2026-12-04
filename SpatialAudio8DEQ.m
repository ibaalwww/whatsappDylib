#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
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

static volatile AudioEQPresetMode g_audioMode = AudioEQPresetModeSpatial8D; // Default langsung 8D + Bass agar terasa
static float g_orbitPhase = 0.0f;
static float g_orbitDurationSec = 5.5f;
static float g_preampLinear = 1.0f;
static BOOL g_luaSpatial8D = YES;
static char g_customPresetName[64] = "Custom Lua";

static BiquadBand g_bands[MAX_EQ_BANDS];
static volatile int g_bandCount = 0;
static float g_currentSampleRate = 44100.0f;

// State low-pass filter untuk efek Head-Shadow Binaural 8D
static float g_headShadowL = 0.0f;
static float g_headShadowR = 0.0f;
// Delay line kecil untuk reverb/ruang 8D (max 2048 sample)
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
    g_preampLinear = 0.92f;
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

// Proses Binaural 8D + EQ pada stereo float samples
static inline void processStereoFrameDSP(float *lInOut, float *rInOut, BOOL enable8D, float angularStep) {
    float l = processAllBandsSample(0, *lInOut);
    float r = processAllBandsSample(1, *rInOut);

    if (enable8D) {
        g_orbitPhase += angularStep;
        if (g_orbitPhase > 2.0f * (float)M_PI) g_orbitPhase -= 2.0f * (float)M_PI;

        float pan = sinf(g_orbitPhase);   // -1.0 (kiri penuh) s/d +1.0 (kanan penuh)
        float depth = cosf(g_orbitPhase); // +1.0 (depan) s/d -1.0 (belakang kepala)

        // Kontras panning kuat + head-shadow low-pass pada telinga yang membelakangi suara
        float gainL = 0.65f - 0.48f * pan;
        float gainR = 0.65f + 0.48f * pan;

        // Jika sumber di belakang (depth < 0), redam treble agar terasa berputar di belakang kepala
        float rearMuffle = (depth < 0.0f) ? (0.35f * (-depth)) : 0.0f;
        g_headShadowL += (1.0f - rearMuffle) * (l - g_headShadowL);
        g_headShadowR += (1.0f - rearMuffle) * (r - g_headShadowR);

        float shapedL = g_headShadowL * gainL;
        float shapedR = g_headShadowR * gainR;

        // Efek pantulan ruang (Hall Reverb mikro) agar terasa luas 3D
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

static void processAudioBufferList(AudioUnit inUnit, UInt32 inBusNumber, UInt32 inNumberFrames, AudioBufferList *ioData) {
    if (!ioData || g_audioMode == AudioEQPresetModeOff || inNumberFrames == 0 || g_bandCount <= 0) return;

    AudioStreamBasicDescription asbd = {0};
    UInt32 asbdSize = sizeof(asbd);
    if (AudioUnitGetProperty(inUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, inBusNumber, &asbd, &asbdSize) != noErr) {
        return;
    }
    if (asbd.mFormatID != kAudioFormatLinearPCM) return;

    float fs = asbd.mSampleRate > 0 ? (float)asbd.mSampleRate : 44100.0f;
    if (fabsf(fs - g_currentSampleRate) > 1.0f) {
        g_currentSampleRate = fs;
        for (int b = 0; b < g_bandCount; b++) {
            computeBiquadCoeff(&g_bands[b], fs);
        }
    }

    BOOL isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    BOOL isSignedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0;
    BOOL isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;

    BOOL enable8D = (g_audioMode == AudioEQPresetModeSpatial8D) ||
                    (g_audioMode == AudioEQPresetModeCustomLua && g_luaSpatial8D);
    float angularStep = (2.0f * (float)M_PI) / (fs * g_orbitDurationSec);

    if (isFloat && asbd.mBitsPerChannel == 32 && isNonInterleaved && ioData->mNumberBuffers >= 2) {
        float *leftBuf = (float *)ioData->mBuffers[0].mData;
        float *rightBuf = (float *)ioData->mBuffers[1].mData;
        if (!leftBuf || !rightBuf) return;

        for (UInt32 i = 0; i < inNumberFrames; i++) {
            float l = leftBuf[i];
            float r = rightBuf[i];
            processStereoFrameDSP(&l, &r, enable8D, angularStep);
            leftBuf[i] = l;
            rightBuf[i] = r;
        }
    } else if (isFloat && asbd.mBitsPerChannel == 32 && !isNonInterleaved && ioData->mNumberBuffers >= 1 && asbd.mChannelsPerFrame == 2) {
        float *pcm = (float *)ioData->mBuffers[0].mData;
        if (!pcm) return;

        for (UInt32 i = 0; i < inNumberFrames; i++) {
            float l = pcm[i * 2];
            float r = pcm[i * 2 + 1];
            processStereoFrameDSP(&l, &r, enable8D, angularStep);
            pcm[i * 2] = l;
            pcm[i * 2 + 1] = r;
        }
    } else if (isSignedInt && asbd.mBitsPerChannel == 16 && !isNonInterleaved && ioData->mNumberBuffers >= 1 && asbd.mChannelsPerFrame == 2) {
        int16_t *pcm = (int16_t *)ioData->mBuffers[0].mData;
        if (!pcm) return;

        for (UInt32 i = 0; i < inNumberFrames; i++) {
            float l = (float)pcm[i * 2] / 32768.0f;
            float r = (float)pcm[i * 2 + 1] / 32768.0f;
            processStereoFrameDSP(&l, &r, enable8D, angularStep);
            pcm[i * 2]     = (int16_t)(l * 32767.0f);
            pcm[i * 2 + 1] = (int16_t)(r * 32767.0f);
        }
    }
}

// 1. Wrapper untuk Render Callback (Menangkap AVPlayer / RemoteIO / AudioQueue di iOS 16–27)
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
    if (status == noErr) {
        processAudioBufferList(ctx->unit, inBusNumber, inNumberFrames, ioData);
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

                    AURenderCallbackStruct newStruct;
                    newStruct.inputProc = wrappedInputRenderCallback;
                    newStruct.inputProcRefCon = ctx;
                    return orig_AudioUnitSetProperty(inUnit, inID, inScope, inElement, &newStruct, sizeof(newStruct));
                }
            }
        }
    }
    return orig_AudioUnitSetProperty(inUnit, inID, inScope, inElement, inData, inDataSize);
}

// 2. Fallback Hook untuk AudioUnitRender langsung
static OSStatus (*orig_AudioUnitRender)(AudioUnit, AudioUnitRenderActionFlags *, const AudioTimeStamp *, UInt32, UInt32, AudioBufferList *);
static OSStatus hook_AudioUnitRender(AudioUnit inUnit,
                                     AudioUnitRenderActionFlags *ioActionFlags,
                                     const AudioTimeStamp *inTimeStamp,
                                     UInt32 inOutputBusNumber,
                                     UInt32 inNumberFrames,
                                     AudioBufferList *ioData) {
    if (!orig_AudioUnitRender) return -1;
    OSStatus status = orig_AudioUnitRender(inUnit, ioActionFlags, inTimeStamp, inOutputBusNumber, inNumberFrames, ioData);
    if (status == noErr) {
        AudioComponentDescription desc = {0};
        AudioComponent comp = AudioComponentInstanceGetComponent(inUnit);
        if (comp) {
            AudioComponentGetDescription(comp, &desc);
            if (desc.componentType == kAudioUnitType_Output) {
                processAudioBufferList(inUnit, inOutputBusNumber, inNumberFrames, ioData);
            }
        }
    }
    return status;
}

// Mach-O Symbol Rebinding dengan vm_protect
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
                kern_return_t kr = vm_protect(mach_task_self(), page_start, vm_page_size, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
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

static void rebind_symbols_for_image(struct rebinding_entry *rebindings,
                                     size_t rebindings_nel,
                                     const struct mach_header *header,
                                     intptr_t slide) {
    Dl_info info;
    if (dladdr(header, &info) == 0 || !info.dli_fname) return;

    if (strstr(info.dli_fname, "/usr/lib/") != NULL) return;
    if (strstr(info.dli_fname, "/System/Library/") != NULL &&
        strstr(info.dli_fname, "AudioToolbox") == NULL &&
        strstr(info.dli_fname, "AVFAudio") == NULL &&
        strstr(info.dli_fname, "MediaToolbox") == NULL) {
        return;
    }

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
                strcmp(cur_seg_cmd->segname, "__DATA_CONST") != 0 &&
                strcmp(cur_seg_cmd->segname, "__AUTH_CONST") != 0) continue;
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

static struct rebinding_entry g_audioRebindings[2];
static void on_dyld_image_added(const struct mach_header *mh, intptr_t vmaddr_slide) {
    rebind_symbols_for_image(g_audioRebindings, 2, mh, vmaddr_slide);
}

// UI Menu & Document Picker untuk Import preset.lua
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

    orig_AudioUnitSetProperty = (OSStatus (*)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32))dlsym(RTLD_DEFAULT, "AudioUnitSetProperty");
    orig_AudioUnitRender = (OSStatus (*)(AudioUnit, AudioUnitRenderActionFlags *, const AudioTimeStamp *, UInt32, UInt32, AudioBufferList *))dlsym(RTLD_DEFAULT, "AudioUnitRender");

    g_audioRebindings[0] = (struct rebinding_entry){
        "AudioUnitSetProperty",
        (void *)hook_AudioUnitSetProperty,
        (void **)&orig_AudioUnitSetProperty
    };
    g_audioRebindings[1] = (struct rebinding_entry){
        "AudioUnitRender",
        (void *)hook_AudioUnitRender,
        (void **)&orig_AudioUnitRender
    };

    _dyld_register_func_for_add_image(on_dyld_image_added);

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
