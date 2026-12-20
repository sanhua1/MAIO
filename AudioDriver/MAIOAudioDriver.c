#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>

// MAIO 内置虚拟麦克风 CoreAudio HAL 驱动（ADR-0029）。
// 单驱动双设备结构：
//   - 设备 2：公开纯输入「MAIO 麦克风」（app.maio.audio.mic，IsHidden = 0）
//   - 设备 3：隐藏纯输出桥「MAIO Audio Bridge」（app.maio.audio.bridge，IsHidden = 1）
// 两台设备共享主机单调时钟域，内部经无锁 SPSC 环形缓冲直连，不污染系统扬声器列表。

enum {
    kObjectID_PlugIn             = kAudioObjectPlugInObject, // 1
    kObjectID_MicDevice          = 2,
    kObjectID_BridgeDevice       = 3,
    kObjectID_MicInputStream     = 4,
    kObjectID_BridgeOutputStream = 5,
};

#define kSampleRate    48000.0
#define kChannels      2
#define kZeroTSPeriod  16384
#define kRingFrames    16384  // 2^14, ~341 ms @ 48 kHz
#define kRingMask      (kRingFrames - 1)
#define kTargetFill    512    // 目标缓冲水位 ~10.7 ms
#define kMaxFill       4096   // 超过该水位时平滑追齐至目标水位

static AudioServerPlugInHostRef gHost = NULL;
static UInt32 gRefCount = 0;
static os_unfair_lock gStateLock = OS_UNFAIR_LOCK_INIT;
static UInt32 gMicIOClients = 0;
static UInt32 gBridgeIOClients = 0;

static UInt64 gAnchorHostTime = 0;
static Float64 gHostTicksPerFrame = 0.0;

// 共享无锁 SPSC FIFO（interleaved Float32, 2ch）
static Float32 gRingBuffer[kRingFrames * kChannels];
static _Atomic uint64_t gWritePos = 0;
static _Atomic uint64_t gReadPos = 0;
static _Atomic uint32_t gBridgeRunning = 0;

static AudioStreamBasicDescription MakeFormat(void) {
    AudioStreamBasicDescription fmt;
    memset(&fmt, 0, sizeof(fmt));
    fmt.mSampleRate       = kSampleRate;
    fmt.mFormatID         = kAudioFormatLinearPCM;
    fmt.mFormatFlags      = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    fmt.mBytesPerPacket   = sizeof(Float32) * kChannels;
    fmt.mFramesPerPacket  = 1;
    fmt.mBytesPerFrame    = sizeof(Float32) * kChannels;
    fmt.mChannelsPerFrame = kChannels;
    fmt.mBitsPerChannel   = 32;
    return fmt;
}

static AudioStreamRangedDescription MakeRangedFormat(void) {
    AudioStreamRangedDescription r;
    r.mFormat = MakeFormat();
    r.mSampleRateRange.mMinimum = kSampleRate;
    r.mSampleRateRange.mMaximum = kSampleRate;
    return r;
}

static void EnsureClockInitialized(void) {
    if (gHostTicksPerFrame == 0.0) {
        mach_timebase_info_data_t tb;
        mach_timebase_info(&tb);
        Float64 hostClockFreq = ((Float64)tb.denom / (Float64)tb.numer) * 1e9;
        gHostTicksPerFrame = hostClockFreq / kSampleRate;
        gAnchorHostTime = mach_absolute_time();
    }
}

// MARK: - 前向声明

static HRESULT  Driver_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface);
static ULONG    Driver_AddRef(void* inDriver);
static ULONG    Driver_Release(void* inDriver);
static OSStatus Driver_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus Driver_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDesc, const AudioServerPlugInClientInfo* inClient, AudioObjectID* outDeviceID);
static OSStatus Driver_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceID);
static OSStatus Driver_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceID, const AudioServerPlugInClientInfo* inClient);
static OSStatus Driver_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceID, const AudioServerPlugInClientInfo* inClient);
static OSStatus Driver_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceID, UInt64 inAction, void* inInfo);
static OSStatus Driver_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceID, UInt64 inAction, void* inInfo);
static Boolean  Driver_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inPID, const AudioObjectPropertyAddress* inAddress);
static OSStatus Driver_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inPID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable);
static OSStatus Driver_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inPID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualSize, const void* inQual, UInt32* outSize);
static OSStatus Driver_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inPID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualSize, const void* inQual, UInt32 inSize, UInt32* outSize, void* outData);
static OSStatus Driver_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inPID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualSize, const void* inQual, UInt32 inSize, const void* inData);
static OSStatus Driver_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceID, UInt32 inClientID);
static OSStatus Driver_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceID, UInt32 inClientID);
static OSStatus Driver_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed);
static OSStatus Driver_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceID, UInt32 inClientID, UInt32 inOpID, Boolean* outWillDo, Boolean* outInPlace);
static OSStatus Driver_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceID, UInt32 inClientID, UInt32 inOpID, UInt32 inFrames, const AudioServerPlugInIOCycleInfo* inInfo);
static OSStatus Driver_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceID, AudioObjectID inStreamID, UInt32 inClientID, UInt32 inOpID, UInt32 inFrames, const AudioServerPlugInIOCycleInfo* inInfo, void* ioMain, void* ioSecondary);
static OSStatus Driver_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceID, UInt32 inClientID, UInt32 inOpID, UInt32 inFrames, const AudioServerPlugInIOCycleInfo* inInfo);

static AudioServerPlugInDriverInterface gDriverInterface = {
    NULL,
    Driver_QueryInterface,
    Driver_AddRef,
    Driver_Release,
    Driver_Initialize,
    Driver_CreateDevice,
    Driver_DestroyDevice,
    Driver_AddDeviceClient,
    Driver_RemoveDeviceClient,
    Driver_PerformDeviceConfigurationChange,
    Driver_AbortDeviceConfigurationChange,
    Driver_HasProperty,
    Driver_IsPropertySettable,
    Driver_GetPropertyDataSize,
    Driver_GetPropertyData,
    Driver_SetPropertyData,
    Driver_StartIO,
    Driver_StopIO,
    Driver_GetZeroTimeStamp,
    Driver_WillDoIOOperation,
    Driver_BeginIOOperation,
    Driver_DoIOOperation,
    Driver_EndIOOperation,
};

static AudioServerPlugInDriverInterface* gDriverInterfacePtr = &gDriverInterface;
static AudioServerPlugInDriverRef gDriverRef = &gDriverInterfacePtr;

void* MAIOAudioDriver_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    if (CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        return gDriverRef;
    }
    return NULL;
}

// MARK: - IUnknown & 生命周期

static HRESULT Driver_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface) {
    (void)inDriver;
    if (outInterface == NULL) return E_POINTER;
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    Boolean match = CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(requested);
    if (match) {
        Driver_AddRef(inDriver);
        *outInterface = gDriverRef;
        return S_OK;
    }
    *outInterface = NULL;
    return E_NOINTERFACE;
}

static ULONG Driver_AddRef(void* inDriver) {
    (void)inDriver;
    os_unfair_lock_lock(&gStateLock);
    UInt32 c = ++gRefCount;
    os_unfair_lock_unlock(&gStateLock);
    return c;
}

static ULONG Driver_Release(void* inDriver) {
    (void)inDriver;
    os_unfair_lock_lock(&gStateLock);
    UInt32 c = (gRefCount > 0) ? --gRefCount : 0;
    os_unfair_lock_unlock(&gStateLock);
    return c;
}

static OSStatus Driver_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    (void)inDriver;
    gHost = inHost;
    EnsureClockInitialized();
    memset(gRingBuffer, 0, sizeof(gRingBuffer));
    return kAudioHardwareNoError;
}

static OSStatus Driver_CreateDevice(AudioServerPlugInDriverRef d, CFDictionaryRef desc, const AudioServerPlugInClientInfo* c, AudioObjectID* out) {
    (void)d; (void)desc; (void)c; (void)out;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus Driver_DestroyDevice(AudioServerPlugInDriverRef d, AudioObjectID id) {
    (void)d; (void)id;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus Driver_AddDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID id, const AudioServerPlugInClientInfo* c) {
    (void)d; (void)id; (void)c;
    return kAudioHardwareNoError;
}

static OSStatus Driver_RemoveDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID id, const AudioServerPlugInClientInfo* c) {
    (void)d; (void)id; (void)c;
    return kAudioHardwareNoError;
}

static OSStatus Driver_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID id, UInt64 a, void* info) {
    (void)d; (void)id; (void)a; (void)info;
    return kAudioHardwareNoError;
}

static OSStatus Driver_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID id, UInt64 a, void* info) {
    (void)d; (void)id; (void)a; (void)info;
    return kAudioHardwareNoError;
}

// MARK: - 属性查询辅助

static Boolean IsMicDevice(AudioObjectID id) { return id == kObjectID_MicDevice; }
static Boolean IsBridgeDevice(AudioObjectID id) { return id == kObjectID_BridgeDevice; }
static Boolean IsDevice(AudioObjectID id) { return IsMicDevice(id) || IsBridgeDevice(id); }
static Boolean IsStream(AudioObjectID id) { return id == kObjectID_MicInputStream || id == kObjectID_BridgeOutputStream; }

static Boolean DeviceHasScope(AudioObjectID devID, AudioObjectPropertyScope scope) {
    if (scope == kAudioObjectPropertyScopeGlobal) return true;
    if (devID == kObjectID_MicDevice) return scope == kAudioObjectPropertyScopeInput;
    if (devID == kObjectID_BridgeDevice) return scope == kAudioObjectPropertyScopeOutput;
    return false;
}

static Boolean Driver_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inPID, const AudioObjectPropertyAddress* inAddress) {
    (void)inDriver; (void)inPID;
    AudioObjectPropertySelector sel = inAddress->mSelector;

    if (inObjectID == kObjectID_PlugIn) {
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
            case kAudioObjectPropertyOwner:
            case kAudioObjectPropertyManufacturer:
            case kAudioObjectPropertyOwnedObjects:
            case kAudioPlugInPropertyDeviceList:
            case kAudioPlugInPropertyTranslateUIDToDevice:
            case kAudioPlugInPropertyResourceBundle:
                return true;
            default:
                return false;
        }
    }

    if (IsDevice(inObjectID)) {
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
            case kAudioObjectPropertyOwner:
            case kAudioObjectPropertyName:
            case kAudioObjectPropertyManufacturer:
            case kAudioObjectPropertyOwnedObjects:
            case kAudioDevicePropertyDeviceUID:
            case kAudioDevicePropertyModelUID:
            case kAudioDevicePropertyTransportType:
            case kAudioDevicePropertyRelatedDevices:
            case kAudioDevicePropertyClockDomain:
            case kAudioDevicePropertyClockAlgorithm:
            case kAudioDevicePropertyClockIsStable:
            case kAudioDevicePropertyDeviceIsAlive:
            case kAudioDevicePropertyDeviceIsRunning:
            case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            case kAudioDevicePropertyLatency:
            case kAudioDevicePropertyStreams:
            case kAudioObjectPropertyControlList:
            case kAudioDevicePropertySafetyOffset:
            case kAudioDevicePropertyNominalSampleRate:
            case kAudioDevicePropertyAvailableNominalSampleRates:
            case kAudioDevicePropertyIsHidden:
            case kAudioDevicePropertyZeroTimeStampPeriod:
            case kAudioDevicePropertyPreferredChannelsForStereo:
            case kAudioDevicePropertyPreferredChannelLayout:
                return true;
            default:
                return false;
        }
    }

    if (IsStream(inObjectID)) {
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
            case kAudioObjectPropertyOwner:
            case kAudioStreamPropertyIsActive:
            case kAudioStreamPropertyDirection:
            case kAudioStreamPropertyTerminalType:
            case kAudioStreamPropertyStartingChannel:
            case kAudioStreamPropertyLatency:
            case kAudioStreamPropertyVirtualFormat:
            case kAudioStreamPropertyPhysicalFormat:
            case kAudioStreamPropertyAvailableVirtualFormats:
            case kAudioStreamPropertyAvailablePhysicalFormats:
                return true;
            default:
                return false;
        }
    }

    return false;
}

static OSStatus Driver_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inPID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable) {
    (void)inDriver; (void)inObjectID; (void)inPID; (void)inAddress;
    *outIsSettable = false;
    return kAudioHardwareNoError;
}

static OSStatus Driver_GetPropertyDataSize(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inPID,
    const AudioObjectPropertyAddress* inAddress, UInt32 inQualSize, const void* inQual, UInt32* outSize)
{
    (void)inDriver; (void)inPID; (void)inQualSize; (void)inQual;
    AudioObjectPropertySelector sel = inAddress->mSelector;
    AudioObjectPropertyScope scope = inAddress->mScope;

    if (inObjectID == kObjectID_PlugIn) {
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
            case kAudioObjectPropertyOwner:
            case kAudioPlugInPropertyTranslateUIDToDevice:
                *outSize = sizeof(AudioObjectID); return kAudioHardwareNoError;
            case kAudioObjectPropertyManufacturer:
            case kAudioPlugInPropertyResourceBundle:
                *outSize = sizeof(CFStringRef); return kAudioHardwareNoError;
            case kAudioObjectPropertyOwnedObjects:
            case kAudioPlugInPropertyDeviceList:
                *outSize = 2 * sizeof(AudioObjectID); return kAudioHardwareNoError;
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    if (IsDevice(inObjectID)) {
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
            case kAudioObjectPropertyOwner:
            case kAudioDevicePropertyTransportType:
            case kAudioDevicePropertyClockDomain:
            case kAudioDevicePropertyClockAlgorithm:
            case kAudioDevicePropertyClockIsStable:
            case kAudioDevicePropertyDeviceIsAlive:
            case kAudioDevicePropertyDeviceIsRunning:
            case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            case kAudioDevicePropertyLatency:
            case kAudioDevicePropertySafetyOffset:
            case kAudioDevicePropertyIsHidden:
            case kAudioDevicePropertyZeroTimeStampPeriod:
                *outSize = sizeof(UInt32); return kAudioHardwareNoError;
            case kAudioObjectPropertyName:
            case kAudioObjectPropertyManufacturer:
            case kAudioDevicePropertyDeviceUID:
            case kAudioDevicePropertyModelUID:
                *outSize = sizeof(CFStringRef); return kAudioHardwareNoError;
            case kAudioDevicePropertyRelatedDevices:
                *outSize = sizeof(AudioObjectID); return kAudioHardwareNoError;
            case kAudioObjectPropertyOwnedObjects:
            case kAudioDevicePropertyStreams:
                *outSize = DeviceHasScope(inObjectID, scope) ? sizeof(AudioObjectID) : 0;
                return kAudioHardwareNoError;
            case kAudioObjectPropertyControlList:
                *outSize = 0; return kAudioHardwareNoError;
            case kAudioDevicePropertyNominalSampleRate:
                *outSize = sizeof(Float64); return kAudioHardwareNoError;
            case kAudioDevicePropertyAvailableNominalSampleRates:
                *outSize = sizeof(AudioValueRange); return kAudioHardwareNoError;
            case kAudioDevicePropertyPreferredChannelsForStereo:
                *outSize = 2 * sizeof(UInt32); return kAudioHardwareNoError;
            case kAudioDevicePropertyPreferredChannelLayout:
                *outSize = offsetof(AudioChannelLayout, mChannelDescriptions) + kChannels * sizeof(AudioChannelDescription);
                return kAudioHardwareNoError;
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    if (IsStream(inObjectID)) {
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
            case kAudioObjectPropertyOwner:
            case kAudioStreamPropertyIsActive:
            case kAudioStreamPropertyDirection:
            case kAudioStreamPropertyTerminalType:
            case kAudioStreamPropertyStartingChannel:
            case kAudioStreamPropertyLatency:
                *outSize = sizeof(UInt32); return kAudioHardwareNoError;
            case kAudioStreamPropertyVirtualFormat:
            case kAudioStreamPropertyPhysicalFormat:
                *outSize = sizeof(AudioStreamBasicDescription); return kAudioHardwareNoError;
            case kAudioStreamPropertyAvailableVirtualFormats:
            case kAudioStreamPropertyAvailablePhysicalFormats:
                *outSize = sizeof(AudioStreamRangedDescription); return kAudioHardwareNoError;
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    return kAudioHardwareBadObjectError;
}

static OSStatus GetPlugInProperty(AudioObjectPropertySelector sel, UInt32 inQualSize, const void* inQual, UInt32 inSize, UInt32* outSize, void* outData) {
    switch (sel) {
        case kAudioObjectPropertyBaseClass:
            *(AudioClassID*)outData = kAudioObjectClassID; *outSize = sizeof(AudioClassID); return kAudioHardwareNoError;
        case kAudioObjectPropertyClass:
            *(AudioClassID*)outData = kAudioPlugInClassID; *outSize = sizeof(AudioClassID); return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
            *(AudioObjectID*)outData = kAudioObjectUnknown; *outSize = sizeof(AudioObjectID); return kAudioHardwareNoError;
        case kAudioObjectPropertyManufacturer:
            *(CFStringRef*)outData = CFSTR("MAIO"); *outSize = sizeof(CFStringRef); return kAudioHardwareNoError;
        case kAudioPlugInPropertyResourceBundle:
            *(CFStringRef*)outData = CFSTR(""); *outSize = sizeof(CFStringRef); return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList: {
            UInt32 maxItems = inSize / sizeof(AudioObjectID);
            AudioObjectID ids[2] = { kObjectID_MicDevice, kObjectID_BridgeDevice };
            UInt32 count = maxItems < 2 ? maxItems : 2;
            memcpy(outData, ids, count * sizeof(AudioObjectID));
            *outSize = count * sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            if (inQualSize < sizeof(CFStringRef) || inQual == NULL) return kAudioHardwareBadPropertySizeError;
            CFStringRef uid = *(const CFStringRef*)inQual;
            AudioObjectID found = kAudioObjectUnknown;
            if (CFEqual(uid, CFSTR("app.maio.audio.mic"))) {
                found = kObjectID_MicDevice;
            } else if (CFEqual(uid, CFSTR("app.maio.audio.bridge"))) {
                found = kObjectID_BridgeDevice;
            }
            *(AudioObjectID*)outData = found;
            *outSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus GetDeviceProperty(AudioObjectID devID, AudioObjectPropertySelector sel, AudioObjectPropertyScope scope, UInt32 inSize, UInt32* outSize, void* outData) {
    Boolean isMic = IsMicDevice(devID);
    switch (sel) {
        case kAudioObjectPropertyBaseClass:
            *(AudioClassID*)outData = kAudioObjectClassID; *outSize = sizeof(AudioClassID); return kAudioHardwareNoError;
        case kAudioObjectPropertyClass:
            *(AudioClassID*)outData = kAudioDeviceClassID; *outSize = sizeof(AudioClassID); return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
            *(AudioObjectID*)outData = kObjectID_PlugIn; *outSize = sizeof(AudioObjectID); return kAudioHardwareNoError;
        case kAudioObjectPropertyName:
            *(CFStringRef*)outData = isMic ? CFSTR("MAIO 麦克风") : CFSTR("MAIO Audio Bridge");
            *outSize = sizeof(CFStringRef); return kAudioHardwareNoError;
        case kAudioObjectPropertyManufacturer:
            *(CFStringRef*)outData = CFSTR("MAIO"); *outSize = sizeof(CFStringRef); return kAudioHardwareNoError;
        case kAudioDevicePropertyDeviceUID:
            *(CFStringRef*)outData = isMic ? CFSTR("app.maio.audio.mic") : CFSTR("app.maio.audio.bridge");
            *outSize = sizeof(CFStringRef); return kAudioHardwareNoError;
        case kAudioDevicePropertyModelUID:
            *(CFStringRef*)outData = isMic ? CFSTR("app.maio.audio.mic.model") : CFSTR("app.maio.audio.bridge.model");
            *outSize = sizeof(CFStringRef); return kAudioHardwareNoError;
        case kAudioDevicePropertyTransportType:
            *(UInt32*)outData = kAudioDeviceTransportTypeVirtual; *outSize = sizeof(UInt32); return kAudioHardwareNoError;
        case kAudioDevicePropertyRelatedDevices:
            *(AudioObjectID*)outData = devID; *outSize = sizeof(AudioObjectID); return kAudioHardwareNoError;
        case kAudioDevicePropertyClockDomain:
            *(UInt32*)outData = 0x4D41494F; *outSize = sizeof(UInt32); return kAudioHardwareNoError;
        case kAudioDevicePropertyClockAlgorithm:
            *(UInt32*)outData = kAudioDeviceClockAlgorithmRaw; *outSize = sizeof(UInt32); return kAudioHardwareNoError;
        case kAudioDevicePropertyClockIsStable:
        case kAudioDevicePropertyDeviceIsAlive:
            *(UInt32*)outData = 1; *outSize = sizeof(UInt32); return kAudioHardwareNoError;
        case kAudioDevicePropertyDeviceIsRunning: {
            os_unfair_lock_lock(&gStateLock);
            UInt32 running = isMic ? (gMicIOClients > 0 ? 1 : 0) : (gBridgeIOClients > 0 ? 1 : 0);
            os_unfair_lock_unlock(&gStateLock);
            *(UInt32*)outData = running; *outSize = sizeof(UInt32); return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            *(UInt32*)outData = (isMic && scope == kAudioObjectPropertyScopeInput) ? 1 : 0;
            *outSize = sizeof(UInt32); return kAudioHardwareNoError;
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
            *(UInt32*)outData = 0; *outSize = sizeof(UInt32); return kAudioHardwareNoError;
        case kAudioDevicePropertySafetyOffset:
            *(UInt32*)outData = 64; *outSize = sizeof(UInt32); return kAudioHardwareNoError;
        case kAudioDevicePropertyIsHidden:
            *(UInt32*)outData = isMic ? 0 : 1; *outSize = sizeof(UInt32); return kAudioHardwareNoError;
        case kAudioDevicePropertyZeroTimeStampPeriod:
            *(UInt32*)outData = kZeroTSPeriod; *outSize = sizeof(UInt32); return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams:
            if (DeviceHasScope(devID, scope) && inSize >= sizeof(AudioObjectID)) {
                *(AudioObjectID*)outData = isMic ? kObjectID_MicInputStream : kObjectID_BridgeOutputStream;
                *outSize = sizeof(AudioObjectID);
            } else {
                *outSize = 0;
            }
            return kAudioHardwareNoError;
        case kAudioObjectPropertyControlList:
            *outSize = 0; return kAudioHardwareNoError;
        case kAudioDevicePropertyNominalSampleRate:
            *(Float64*)outData = kSampleRate; *outSize = sizeof(Float64); return kAudioHardwareNoError;
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            AudioValueRange r = { kSampleRate, kSampleRate };
            *(AudioValueRange*)outData = r; *outSize = sizeof(AudioValueRange); return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            UInt32* ch = (UInt32*)outData;
            ch[0] = 1; ch[1] = 2;
            *outSize = 2 * sizeof(UInt32); return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyPreferredChannelLayout: {
            AudioChannelLayout* layout = (AudioChannelLayout*)outData;
            memset(layout, 0, inSize);
            layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
            layout->mNumberChannelDescriptions = kChannels;
            layout->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
            layout->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
            *outSize = offsetof(AudioChannelLayout, mChannelDescriptions) + kChannels * sizeof(AudioChannelDescription);
            return kAudioHardwareNoError;
        }
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus GetStreamProperty(AudioObjectID streamID, AudioObjectPropertySelector sel, UInt32* outSize, void* outData) {
    Boolean isInput = (streamID == kObjectID_MicInputStream);
    switch (sel) {
        case kAudioObjectPropertyBaseClass:
            *(AudioClassID*)outData = kAudioObjectClassID; *outSize = sizeof(AudioClassID); return kAudioHardwareNoError;
        case kAudioObjectPropertyClass:
            *(AudioClassID*)outData = kAudioStreamClassID; *outSize = sizeof(AudioClassID); return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
            *(AudioObjectID*)outData = isInput ? kObjectID_MicDevice : kObjectID_BridgeDevice;
            *outSize = sizeof(AudioObjectID); return kAudioHardwareNoError;
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyStartingChannel:
            *(UInt32*)outData = 1; *outSize = sizeof(UInt32); return kAudioHardwareNoError;
        case kAudioStreamPropertyDirection:
            *(UInt32*)outData = isInput ? 1 : 0; *outSize = sizeof(UInt32); return kAudioHardwareNoError;
        case kAudioStreamPropertyTerminalType:
            *(UInt32*)outData = isInput ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker;
            *outSize = sizeof(UInt32); return kAudioHardwareNoError;
        case kAudioStreamPropertyLatency:
            *(UInt32*)outData = 0; *outSize = sizeof(UInt32); return kAudioHardwareNoError;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            *(AudioStreamBasicDescription*)outData = MakeFormat();
            *outSize = sizeof(AudioStreamBasicDescription); return kAudioHardwareNoError;
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            *(AudioStreamRangedDescription*)outData = MakeRangedFormat();
            *outSize = sizeof(AudioStreamRangedDescription); return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Driver_GetPropertyData(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inPID,
    const AudioObjectPropertyAddress* inAddress, UInt32 inQualSize, const void* inQual,
    UInt32 inSize, UInt32* outSize, void* outData)
{
    (void)inDriver; (void)inPID;
    if (inObjectID == kObjectID_PlugIn) {
        return GetPlugInProperty(inAddress->mSelector, inQualSize, inQual, inSize, outSize, outData);
    }
    if (IsDevice(inObjectID)) {
        return GetDeviceProperty(inObjectID, inAddress->mSelector, inAddress->mScope, inSize, outSize, outData);
    }
    if (IsStream(inObjectID)) {
        return GetStreamProperty(inObjectID, inAddress->mSelector, outSize, outData);
    }
    return kAudioHardwareBadObjectError;
}

static OSStatus Driver_SetPropertyData(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inPID,
    const AudioObjectPropertyAddress* inAddress, UInt32 inQualSize, const void* inQual,
    UInt32 inSize, const void* inData)
{
    (void)inDriver; (void)inObjectID; (void)inPID; (void)inAddress;
    (void)inQualSize; (void)inQual; (void)inSize; (void)inData;
    return kAudioHardwareUnsupportedOperationError;
}

// MARK: - 实时 IO

static OSStatus Driver_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceID, UInt32 inClientID) {
    (void)inDriver; (void)inClientID;
    EnsureClockInitialized();
    os_unfair_lock_lock(&gStateLock);
    if (inDeviceID == kObjectID_MicDevice) {
        gMicIOClients++;
    } else if (inDeviceID == kObjectID_BridgeDevice) {
        if (gBridgeIOClients == 0) {
            memset(gRingBuffer, 0, sizeof(gRingBuffer));
            atomic_store_explicit(&gWritePos, 0, memory_order_release);
            atomic_store_explicit(&gReadPos, 0, memory_order_release);
            atomic_store_explicit(&gBridgeRunning, 1, memory_order_release);
        }
        gBridgeIOClients++;
    }
    os_unfair_lock_unlock(&gStateLock);
    return kAudioHardwareNoError;
}

static OSStatus Driver_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceID, UInt32 inClientID) {
    (void)inDriver; (void)inClientID;
    os_unfair_lock_lock(&gStateLock);
    if (inDeviceID == kObjectID_MicDevice && gMicIOClients > 0) {
        gMicIOClients--;
    } else if (inDeviceID == kObjectID_BridgeDevice && gBridgeIOClients > 0) {
        gBridgeIOClients--;
        if (gBridgeIOClients == 0) {
            atomic_store_explicit(&gBridgeRunning, 0, memory_order_release);
        }
    }
    os_unfair_lock_unlock(&gStateLock);
    return kAudioHardwareNoError;
}

static OSStatus Driver_GetZeroTimeStamp(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceID, UInt32 inClientID,
    Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed)
{
    (void)inDriver; (void)inDeviceID; (void)inClientID;
    UInt64 now = mach_absolute_time();
    Float64 ticksPerRing = gHostTicksPerFrame * (Float64)kZeroTSPeriod;
    UInt64 elapsed = (now > gAnchorHostTime) ? (now - gAnchorHostTime) : 0;
    UInt64 cycles = (UInt64)((Float64)elapsed / ticksPerRing);

    *outSampleTime = (Float64)(cycles * kZeroTSPeriod);
    *outHostTime   = gAnchorHostTime + (UInt64)((Float64)cycles * ticksPerRing);
    *outSeed       = 1;
    return kAudioHardwareNoError;
}

static OSStatus Driver_WillDoIOOperation(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceID, UInt32 inClientID,
    UInt32 inOpID, Boolean* outWillDo, Boolean* outInPlace)
{
    (void)inDriver; (void)inClientID;
    Boolean willDo = false;
    if (inDeviceID == kObjectID_MicDevice && inOpID == kAudioServerPlugInIOOperationReadInput) {
        willDo = true;
    } else if (inDeviceID == kObjectID_BridgeDevice && inOpID == kAudioServerPlugInIOOperationWriteMix) {
        willDo = true;
    }
    *outWillDo = willDo;
    *outInPlace = true;
    return kAudioHardwareNoError;
}

static OSStatus Driver_BeginIOOperation(
    AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 c, UInt32 op, UInt32 f, const AudioServerPlugInIOCycleInfo* info) {
    (void)d; (void)id; (void)c; (void)op; (void)f; (void)info;
    return kAudioHardwareNoError;
}

static OSStatus Driver_DoIOOperation(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceID, AudioObjectID inStreamID,
    UInt32 inClientID, UInt32 inOpID, UInt32 inFrames,
    const AudioServerPlugInIOCycleInfo* inInfo, void* ioMain, void* ioSecondary)
{
    (void)inDriver; (void)inStreamID; (void)inClientID; (void)inInfo; (void)ioSecondary;
    Float32* buf = (Float32*)ioMain;
    if (buf == NULL || inFrames == 0) return kAudioHardwareNoError;

    if (inDeviceID == kObjectID_BridgeDevice && inOpID == kAudioServerPlugInIOOperationWriteMix) {
        uint64_t wp = atomic_load_explicit(&gWritePos, memory_order_relaxed);
        for (UInt32 i = 0; i < inFrames; i++) {
            uint32_t idx = (uint32_t)((wp + i) & kRingMask) * kChannels;
            gRingBuffer[idx]     = buf[i * kChannels];
            gRingBuffer[idx + 1] = buf[i * kChannels + 1];
        }
        atomic_store_explicit(&gWritePos, wp + inFrames, memory_order_release);
        return kAudioHardwareNoError;
    }

    if (inDeviceID == kObjectID_MicDevice && inOpID == kAudioServerPlugInIOOperationReadInput) {
        uint32_t active = atomic_load_explicit(&gBridgeRunning, memory_order_acquire);
        if (!active) {
            memset(buf, 0, inFrames * kChannels * sizeof(Float32));
            return kAudioHardwareNoError;
        }
        uint64_t wp = atomic_load_explicit(&gWritePos, memory_order_acquire);
        uint64_t rp = atomic_load_explicit(&gReadPos, memory_order_relaxed);
        if (wp < rp) rp = wp;
        uint64_t avail = wp - rp;
        if (avail > kMaxFill) {
            rp = wp - kTargetFill;
            avail = kTargetFill;
        }
        UInt32 toRead = (avail >= inFrames) ? inFrames : (UInt32)avail;
        for (UInt32 i = 0; i < toRead; i++) {
            uint32_t idx = (uint32_t)((rp + i) & kRingMask) * kChannels;
            buf[i * kChannels]     = gRingBuffer[idx];
            buf[i * kChannels + 1] = gRingBuffer[idx + 1];
        }
        if (toRead < inFrames) {
            memset(buf + toRead * kChannels, 0, (inFrames - toRead) * kChannels * sizeof(Float32));
        }
        atomic_store_explicit(&gReadPos, rp + toRead, memory_order_release);
        return kAudioHardwareNoError;
    }

    return kAudioHardwareNoError;
}

static OSStatus Driver_EndIOOperation(
    AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 c, UInt32 op, UInt32 f, const AudioServerPlugInIOCycleInfo* info) {
    (void)d; (void)id; (void)c; (void)op; (void)f; (void)info;
    return kAudioHardwareNoError;
}
