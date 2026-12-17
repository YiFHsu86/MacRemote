// MacRemote 麦克风：AudioServerPlugIn 回环设备（单声道 48 kHz Float32）。
// MacRemoteHost 把 iPhone 传来的声音写进本设备的输出流，其他应用从输入流读到。
// 结构参照 Apple NullAudio 示例；只有一个设备、两个流，没有音量控件。

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>

enum {
    kObjectID_PlugIn = kAudioObjectPlugInObject,
    kObjectID_Device = 2,
    kObjectID_Stream_Input = 3,
    kObjectID_Stream_Output = 4,
};

#define kDeviceUID "MacRemoteAudio_UID"
#define kDeviceModelUID "MacRemoteAudio_ModelUID"
#define kDeviceName "MacRemote 麦克风"
#define kManufacturer "MacRemote"
#define kSampleRate 48000.0
#define kChannels 1
#define kZeroTimeStampPeriod 16384
#define kRingFrames 65536

static pthread_mutex_t gStateMutex = PTHREAD_MUTEX_INITIALIZER;
static UInt32 gRefCount = 0;
static AudioServerPlugInHostRef gHost = NULL;
static Float64 gHostTicksPerFrame = 0;
static UInt64 gIOCount = 0;
// 时间线只在 Initialize 时锚定一次，之后连续不断：多个 IO 上下文（播放端、录音端）反复启停时，
// 所有人算出的采样时间始终一致，写入和读出才能对上同一格环形缓冲。
static UInt64 gAnchorHostTime = 0;
static Float32 gRing[kRingFrames * kChannels];

// MARK: - 接口声明

static HRESULT MR_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface);
static ULONG MR_AddRef(void *inDriver);
static ULONG MR_Release(void *inDriver);
static OSStatus MR_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus MR_CreateDevice(AudioServerPlugInDriverRef, CFDictionaryRef, const AudioServerPlugInClientInfo *, AudioObjectID *);
static OSStatus MR_DestroyDevice(AudioServerPlugInDriverRef, AudioObjectID);
static OSStatus MR_AddDeviceClient(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo *);
static OSStatus MR_RemoveDeviceClient(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo *);
static OSStatus MR_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void *);
static OSStatus MR_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void *);
static Boolean MR_HasProperty(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *);
static OSStatus MR_IsPropertySettable(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, Boolean *);
static OSStatus MR_GetPropertyDataSize(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32 *);
static OSStatus MR_GetPropertyData(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32, UInt32 *, void *);
static OSStatus MR_SetPropertyData(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32, const void *);
static OSStatus MR_StartIO(AudioServerPlugInDriverRef, AudioObjectID, UInt32);
static OSStatus MR_StopIO(AudioServerPlugInDriverRef, AudioObjectID, UInt32);
static OSStatus MR_GetZeroTimeStamp(AudioServerPlugInDriverRef, AudioObjectID, UInt32, Float64 *, UInt64 *, UInt64 *);
static OSStatus MR_WillDoIOOperation(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, Boolean *, Boolean *);
static OSStatus MR_BeginIOOperation(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo *);
static OSStatus MR_DoIOOperation(AudioServerPlugInDriverRef, AudioObjectID, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo *, void *, void *);
static OSStatus MR_EndIOOperation(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo *);

static AudioServerPlugInDriverInterface gInterface = {
    NULL, MR_QueryInterface, MR_AddRef, MR_Release, MR_Initialize, MR_CreateDevice, MR_DestroyDevice,
    MR_AddDeviceClient, MR_RemoveDeviceClient, MR_PerformDeviceConfigurationChange, MR_AbortDeviceConfigurationChange,
    MR_HasProperty, MR_IsPropertySettable, MR_GetPropertyDataSize, MR_GetPropertyData, MR_SetPropertyData,
    MR_StartIO, MR_StopIO, MR_GetZeroTimeStamp, MR_WillDoIOOperation, MR_BeginIOOperation, MR_DoIOOperation, MR_EndIOOperation,
};
static AudioServerPlugInDriverInterface *gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef gDriverRef = &gInterfacePtr;

// MARK: - 工厂与 COM

void *MacRemoteAudio_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    if (CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) return gDriverRef;
    return NULL;
}

static HRESULT MR_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface) {
    if (inDriver != gDriverRef || outInterface == NULL) return kAudioHardwareBadObjectError;
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    HRESULT result = E_NOINTERFACE;
    if (CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID)) {
        pthread_mutex_lock(&gStateMutex);
        ++gRefCount;
        pthread_mutex_unlock(&gStateMutex);
        *outInterface = gDriverRef;
        result = S_OK;
    }
    CFRelease(requested);
    return result;
}

static ULONG MR_AddRef(void *inDriver) {
    if (inDriver != gDriverRef) return 0;
    pthread_mutex_lock(&gStateMutex);
    ULONG r = ++gRefCount;
    pthread_mutex_unlock(&gStateMutex);
    return r;
}

static ULONG MR_Release(void *inDriver) {
    if (inDriver != gDriverRef) return 0;
    pthread_mutex_lock(&gStateMutex);
    if (gRefCount > 0) --gRefCount;
    ULONG r = gRefCount;
    pthread_mutex_unlock(&gStateMutex);
    return r;
}

static OSStatus MR_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    gHost = inHost;
    struct mach_timebase_info tb;
    mach_timebase_info(&tb);
    gHostTicksPerFrame = (1e9 / kSampleRate) * ((Float64)tb.denom / (Float64)tb.numer);
    gAnchorHostTime = mach_absolute_time();
    memset(gRing, 0, sizeof(gRing));
    return 0;
}

static OSStatus MR_CreateDevice(AudioServerPlugInDriverRef d, CFDictionaryRef desc, const AudioServerPlugInClientInfo *ci, AudioObjectID *out) {
    (void)d; (void)desc; (void)ci; (void)out;
    return kAudioHardwareUnsupportedOperationError;
}
static OSStatus MR_DestroyDevice(AudioServerPlugInDriverRef d, AudioObjectID id) { (void)d; (void)id; return kAudioHardwareUnsupportedOperationError; }
static OSStatus MR_AddDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID id, const AudioServerPlugInClientInfo *ci) { (void)d; (void)id; (void)ci; return 0; }
static OSStatus MR_RemoveDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID id, const AudioServerPlugInClientInfo *ci) { (void)d; (void)id; (void)ci; return 0; }
static OSStatus MR_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID id, UInt64 a, void *i) { (void)d; (void)id; (void)a; (void)i; return 0; }
static OSStatus MR_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID id, UInt64 a, void *i) { (void)d; (void)id; (void)a; (void)i; return 0; }

// MARK: - 属性

static AudioStreamBasicDescription StreamFormat(void) {
    AudioStreamBasicDescription f;
    memset(&f, 0, sizeof(f));
    f.mSampleRate = kSampleRate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    f.mBytesPerPacket = 4 * kChannels;
    f.mFramesPerPacket = 1;
    f.mBytesPerFrame = 4 * kChannels;
    f.mChannelsPerFrame = kChannels;
    f.mBitsPerChannel = 32;
    return f;
}

static CFStringRef UTF8(const char *s) { return CFStringCreateWithCString(NULL, s, kCFStringEncodingUTF8); }

#define NEED(sz) do { if (outData != NULL && inDataSize < (sz)) return kAudioHardwareBadPropertySizeError; *outDataSize = (sz); if (outData == NULL) return 0; } while (0)
#define PUT(type, value) do { NEED(sizeof(type)); *(type *)outData = (value); return 0; } while (0)

/// outData 为 NULL 时只返回所需大小；HasProperty / GetPropertyDataSize / GetPropertyData 共用。
static OSStatus Prop(AudioObjectID obj, const AudioObjectPropertyAddress *a, UInt32 qualSize, const void *qual,
                     UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    UInt32 sel = a->mSelector;
    AudioObjectPropertyScope scope = a->mScope;
    switch (obj) {
    case kObjectID_PlugIn:
        switch (sel) {
        case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioPlugInClassID);
        case kAudioObjectPropertyOwner: PUT(AudioObjectID, kAudioObjectUnknown);
        case kAudioObjectPropertyManufacturer: PUT(CFStringRef, UTF8(kManufacturer));
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList: {
            UInt32 n = (outData == NULL || inDataSize >= sizeof(AudioObjectID)) ? 1 : 0;
            *outDataSize = n * sizeof(AudioObjectID);
            if (outData && n) ((AudioObjectID *)outData)[0] = kObjectID_Device;
            return 0;
        }
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            NEED(sizeof(AudioObjectID));
            CFStringRef uid = (qualSize == sizeof(CFStringRef) && qual) ? *(const CFStringRef *)qual : NULL;
            CFStringRef mine = CFSTR(kDeviceUID);
            *(AudioObjectID *)outData = (uid && CFEqual(uid, mine)) ? kObjectID_Device : kAudioObjectUnknown;
            return 0;
        }
        case kAudioPlugInPropertyResourceBundle: PUT(CFStringRef, CFSTR(""));
        default: return kAudioHardwareUnknownPropertyError;
        }

    case kObjectID_Device:
        switch (sel) {
        case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioDeviceClassID);
        case kAudioObjectPropertyOwner: PUT(AudioObjectID, kObjectID_PlugIn);
        case kAudioObjectPropertyName: PUT(CFStringRef, UTF8(kDeviceName));
        case kAudioObjectPropertyManufacturer: PUT(CFStringRef, UTF8(kManufacturer));
        case kAudioDevicePropertyDeviceUID: PUT(CFStringRef, CFSTR(kDeviceUID));
        case kAudioDevicePropertyModelUID: PUT(CFStringRef, CFSTR(kDeviceModelUID));
        case kAudioDevicePropertyTransportType: PUT(UInt32, kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyClockDomain: PUT(UInt32, 0);
        case kAudioDevicePropertyDeviceIsAlive: PUT(UInt32, 1);
        case kAudioDevicePropertyDeviceIsRunning: {
            pthread_mutex_lock(&gStateMutex);
            UInt32 running = gIOCount > 0;
            pthread_mutex_unlock(&gStateMutex);
            PUT(UInt32, running);
        }
        // 只愿意当默认“输入”，不抢默认输出。
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: PUT(UInt32, scope == kAudioObjectPropertyScopeInput ? 1 : 0);
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: PUT(UInt32, 0);
        case kAudioDevicePropertyLatency: PUT(UInt32, 0);
        case kAudioDevicePropertySafetyOffset: PUT(UInt32, 0);
        case kAudioDevicePropertyZeroTimeStampPeriod: PUT(UInt32, kZeroTimeStampPeriod);
        case kAudioDevicePropertyNominalSampleRate: PUT(Float64, kSampleRate);
        case kAudioDevicePropertyIsHidden: PUT(UInt32, 0);
        case kAudioDevicePropertyRelatedDevices: {
            UInt32 n = (outData == NULL || inDataSize >= sizeof(AudioObjectID)) ? 1 : 0;
            *outDataSize = n * sizeof(AudioObjectID);
            if (outData && n) ((AudioObjectID *)outData)[0] = kObjectID_Device;
            return 0;
        }
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            NEED(sizeof(AudioValueRange));
            ((AudioValueRange *)outData)->mMinimum = kSampleRate;
            ((AudioValueRange *)outData)->mMaximum = kSampleRate;
            return 0;
        }
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams: {
            AudioObjectID ids[2];
            UInt32 n = 0;
            if (scope == kAudioObjectPropertyScopeGlobal || scope == kAudioObjectPropertyScopeInput) ids[n++] = kObjectID_Stream_Input;
            if (scope == kAudioObjectPropertyScopeGlobal || scope == kAudioObjectPropertyScopeOutput) ids[n++] = kObjectID_Stream_Output;
            if (outData) {
                UInt32 fit = inDataSize / sizeof(AudioObjectID);
                if (fit < n) n = fit;
                memcpy(outData, ids, n * sizeof(AudioObjectID));
            }
            *outDataSize = n * sizeof(AudioObjectID);
            return 0;
        }
        case kAudioObjectPropertyControlList:
            *outDataSize = 0;
            return 0;
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            NEED(2 * sizeof(UInt32));
            ((UInt32 *)outData)[0] = 1;
            ((UInt32 *)outData)[1] = 1;
            return 0;
        }
        default: return kAudioHardwareUnknownPropertyError;
        }

    case kObjectID_Stream_Input:
    case kObjectID_Stream_Output: {
        Boolean input = obj == kObjectID_Stream_Input;
        switch (sel) {
        case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioStreamClassID);
        case kAudioObjectPropertyOwner: PUT(AudioObjectID, kObjectID_Device);
        case kAudioObjectPropertyOwnedObjects:
            *outDataSize = 0;
            return 0;
        case kAudioStreamPropertyIsActive: PUT(UInt32, 1);
        case kAudioStreamPropertyDirection: PUT(UInt32, input ? 1 : 0);
        case kAudioStreamPropertyTerminalType: PUT(UInt32, input ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker);
        case kAudioStreamPropertyStartingChannel: PUT(UInt32, 1);
        case kAudioStreamPropertyLatency: PUT(UInt32, 0);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: PUT(AudioStreamBasicDescription, StreamFormat());
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            NEED(sizeof(AudioStreamRangedDescription));
            AudioStreamRangedDescription *r = (AudioStreamRangedDescription *)outData;
            r->mFormat = StreamFormat();
            r->mSampleRateRange.mMinimum = kSampleRate;
            r->mSampleRateRange.mMaximum = kSampleRate;
            return 0;
        }
        default: return kAudioHardwareUnknownPropertyError;
        }
    }
    default:
        return kAudioHardwareBadObjectError;
    }
}

static Boolean MR_HasProperty(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a) {
    (void)pid;
    if (d != gDriverRef || a == NULL) return false;
    UInt32 size = 0;
    return Prop(obj, a, 0, NULL, 0, &size, NULL) == 0;
}

static OSStatus MR_IsPropertySettable(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a, Boolean *out) {
    (void)pid;
    if (d != gDriverRef || a == NULL || out == NULL) return kAudioHardwareIllegalOperationError;
    UInt32 size = 0;
    OSStatus s = Prop(obj, a, 0, NULL, 0, &size, NULL);
    if (s != 0) return s;
    // 采样率和格式虽然只有一种，也允许“设置”为同一个值，避免有的应用报错。
    *out = (a->mSelector == kAudioDevicePropertyNominalSampleRate || a->mSelector == kAudioStreamPropertyVirtualFormat
            || a->mSelector == kAudioStreamPropertyPhysicalFormat);
    return 0;
}

static OSStatus MR_GetPropertyDataSize(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a,
                                       UInt32 qs, const void *q, UInt32 *out) {
    (void)pid;
    if (d != gDriverRef || a == NULL || out == NULL) return kAudioHardwareIllegalOperationError;
    return Prop(obj, a, qs, q, 0, out, NULL);
}

static OSStatus MR_GetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a,
                                   UInt32 qs, const void *q, UInt32 inSize, UInt32 *outSize, void *outData) {
    (void)pid;
    if (d != gDriverRef || a == NULL || outSize == NULL || outData == NULL) return kAudioHardwareIllegalOperationError;
    return Prop(obj, a, qs, q, inSize, outSize, outData);
}

static OSStatus MR_SetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a,
                                   UInt32 qs, const void *q, UInt32 inSize, const void *inData) {
    (void)pid; (void)qs; (void)q;
    if (d != gDriverRef || a == NULL) return kAudioHardwareIllegalOperationError;
    if (obj == kObjectID_Device && a->mSelector == kAudioDevicePropertyNominalSampleRate) {
        if (inSize < sizeof(Float64) || inData == NULL) return kAudioHardwareBadPropertySizeError;
        return *(const Float64 *)inData == kSampleRate ? 0 : kAudioDeviceUnsupportedFormatError;
    }
    if ((obj == kObjectID_Stream_Input || obj == kObjectID_Stream_Output)
        && (a->mSelector == kAudioStreamPropertyVirtualFormat || a->mSelector == kAudioStreamPropertyPhysicalFormat)) {
        if (inSize < sizeof(AudioStreamBasicDescription) || inData == NULL) return kAudioHardwareBadPropertySizeError;
        const AudioStreamBasicDescription *f = inData;
        return (f->mSampleRate == kSampleRate && f->mChannelsPerFrame == kChannels && f->mFormatID == kAudioFormatLinearPCM)
            ? 0 : kAudioDeviceUnsupportedFormatError;
    }
    return kAudioHardwareUnknownPropertyError;
}

// MARK: - IO

static OSStatus MR_StartIO(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client) {
    (void)client;
    if (d != gDriverRef || dev != kObjectID_Device) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gStateMutex);
    if (gIOCount == 0) memset(gRing, 0, sizeof(gRing));
    ++gIOCount;
    pthread_mutex_unlock(&gStateMutex);
    return 0;
}

static OSStatus MR_StopIO(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client) {
    (void)client;
    if (d != gDriverRef || dev != kObjectID_Device) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gStateMutex);
    if (gIOCount > 0) --gIOCount;
    pthread_mutex_unlock(&gStateMutex);
    return 0;
}

static OSStatus MR_GetZeroTimeStamp(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed) {
    (void)client;
    if (d != gDriverRef || dev != kObjectID_Device) return kAudioHardwareBadObjectError;
    // 直接按当前时间算出所在周期，不依赖调用频率。
    UInt64 now = mach_absolute_time();
    Float64 ticksPerPeriod = gHostTicksPerFrame * kZeroTimeStampPeriod;
    UInt64 periods = now > gAnchorHostTime ? (UInt64)((Float64)(now - gAnchorHostTime) / ticksPerPeriod) : 0;
    *outSampleTime = (Float64)(periods * kZeroTimeStampPeriod);
    *outHostTime = gAnchorHostTime + (UInt64)((Float64)periods * ticksPerPeriod);
    *outSeed = 1;
    return 0;
}

static OSStatus MR_WillDoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, UInt32 op, Boolean *outWill, Boolean *outInPlace) {
    (void)client;
    if (d != gDriverRef || dev != kObjectID_Device) return kAudioHardwareBadObjectError;
    Boolean will = op == kAudioServerPlugInIOOperationReadInput || op == kAudioServerPlugInIOOperationWriteMix;
    if (outWill) *outWill = will;
    if (outInPlace) *outInPlace = true;
    return 0;
}

static OSStatus MR_BeginIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 c, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo *i) {
    (void)c; (void)op; (void)n; (void)i;
    return (d == gDriverRef && dev == kObjectID_Device) ? 0 : kAudioHardwareBadObjectError;
}

static OSStatus MR_EndIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 c, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo *i) {
    (void)c; (void)op; (void)n; (void)i;
    return (d == gDriverRef && dev == kObjectID_Device) ? 0 : kAudioHardwareBadObjectError;
}

/// 回环：输出流把数据按采样时间写进环形缓冲，输入流在同一采样时间读出并清零（发送端停了就是静音，不会重复旧声音）。
static OSStatus MR_DoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, AudioObjectID stream, UInt32 client, UInt32 op,
                                 UInt32 frames, const AudioServerPlugInIOCycleInfo *cycle, void *mainBuffer, void *secondary) {
    (void)client; (void)secondary;
    if (d != gDriverRef || dev != kObjectID_Device || cycle == NULL || mainBuffer == NULL) return kAudioHardwareBadObjectError;
    Float32 *buf = (Float32 *)mainBuffer;
    if (op == kAudioServerPlugInIOOperationWriteMix && stream == kObjectID_Stream_Output) {
        UInt64 start = (UInt64)cycle->mOutputTime.mSampleTime;
        for (UInt32 f = 0; f < frames; f++) {
            UInt64 idx = ((start + f) % kRingFrames) * kChannels;
            for (UInt32 c = 0; c < kChannels; c++) gRing[idx + c] = buf[f * kChannels + c];
        }
    } else if (op == kAudioServerPlugInIOOperationReadInput && stream == kObjectID_Stream_Input) {
        UInt64 start = (UInt64)cycle->mInputTime.mSampleTime;
        for (UInt32 f = 0; f < frames; f++) {
            UInt64 idx = ((start + f) % kRingFrames) * kChannels;
            for (UInt32 c = 0; c < kChannels; c++) {
                buf[f * kChannels + c] = gRing[idx + c];
                gRing[idx + c] = 0;
            }
        }
    }
    return 0;
}
