//
// MARCAudioDriver.c
// Minimal CoreAudio AudioServerPlugIn virtual 2-channel loopback driver for MARC Spatial DSP.
//

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

#define kPlugIn_BundleID           "com.srilok.marc.driver"
#define kDevice_UID                "MARC-Spatial-Audio-Driver"
#define kDevice_ModelUID           "MARC-Spatial-Audio-Model"
#define kDevice_Name               "MARC Spatial Audio"
#define kDevice_Manufacturer       "MARC"

enum {
    kObjectID_PlugIn                = kAudioObjectPlugInObject, // 1
    kObjectID_Device                = 2,
    kObjectID_Stream_Output         = 3,
    kObjectID_Stream_Input          = 4,
    kObjectID_Volume_Output_Master  = 5,
    kObjectID_Mute_Output_Master    = 6
};

#define kNumChannels                2
#define kZeroTimeStampPeriod        16384U
#define kRingFrames                 65536U
#define kRingMask                   (kRingFrames - 1U)
#define kSafetyOffsetFrames         128U
#define kMinVolumeDB                (-72.0f)
#define kMaxVolumeDB                (0.0f)

static AudioServerPlugInHostRef gPlugInHost = NULL;
static pthread_mutex_t          gStateMutex = PTHREAD_MUTEX_INITIALIZER;
static struct mach_timebase_info gTimebaseInfo = {0, 0};

static Float64                  gSampleRate = 48000.0;
static UInt64                   gAnchorHostTime = 0;
static UInt64                   gNumberTimeStamps = 0;
static Float64                  gHostTicksPerFrame = 0.0;

static UInt32                   gIOClientCount = 0;
static _Atomic UInt32           gOutputClients = 0;
static _Atomic int64_t          gLastWrittenEndSample = 0;

static Float32                  gVolumeScalar = 0.75f;
static UInt32                   gMuted = 0;

// Interleaved 2-channel Float32 ring buffer shared between WriteMix and ReadInput
static Float32                  gRingBuffer[kRingFrames * kNumChannels];

// Lock-free wake signaling from real-time IO to PropertiesChanged worker
static dispatch_semaphore_t     gWakeSem = NULL;
static pthread_t                gWakeThread;
static atomic_bool              gWakeThreadStarted = false;
static atomic_bool              gWakeRunningChanged = false;
static atomic_bool              gWakePlaybackReady = false;
static atomic_uint              gUnreadWriteCount = 0;
static atomic_bool              gWakeSentForBurst = false;
static _Atomic UInt64           gLastNonSilentWriteHostTime = 0;

enum {
    kMARCPropertyHasActivePlayback = 'mact'
};

static void* MARCAudio_WakeLoop(void* arg) {
    (void)arg;
    for (;;) {
        dispatch_semaphore_wait(gWakeSem, DISPATCH_TIME_FOREVER);
        AudioServerPlugInHostRef host = gPlugInHost;
        if (!host) continue;

        if (atomic_exchange_explicit(&gWakeRunningChanged, false, memory_order_acq_rel)) {
            AudioObjectPropertyAddress addr = {
                kAudioDevicePropertyDeviceIsRunning,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            host->PropertiesChanged(host, kObjectID_Device, 1, &addr);
        }
        if (atomic_exchange_explicit(&gWakePlaybackReady, false, memory_order_acq_rel)) {
            AudioObjectPropertyAddress addr = {
                kAudioDevicePropertyDeviceIsRunning,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            host->PropertiesChanged(host, kObjectID_Device, 1, &addr);
        }
    }
    return NULL;
}

// MARK: - Helpers

static Float32 ScalarToDB(Float32 scalar) {
    if (scalar <= 0.0f) return kMinVolumeDB;
    if (scalar >= 1.0f) return kMaxVolumeDB;
    // Perceptual curve compatible with macOS virtual sliders
    return kMinVolumeDB + (kMaxVolumeDB - kMinVolumeDB) * powf(scalar, 0.5f);
}

static Float32 DBToScalar(Float32 db) {
    if (db <= kMinVolumeDB) return 0.0f;
    if (db >= kMaxVolumeDB) return 1.0f;
    Float32 norm = (db - kMinVolumeDB) / (kMaxVolumeDB - kMinVolumeDB);
    return powf(norm, 2.0f);
}

static void RecalculateClockTicks(void) {
    if (gTimebaseInfo.denom == 0) {
        mach_timebase_info(&gTimebaseInfo);
    }
    Float64 nanosPerTick = (Float64)gTimebaseInfo.numer / (Float64)gTimebaseInfo.denom;
    gHostTicksPerFrame = (1000000000.0 / gSampleRate) / nanosPerTick;
}

static Boolean IsSupportedSampleRate(Float64 rate) {
    return (rate == 44100.0 || rate == 48000.0 || rate == 96000.0);
}

// MARK: - COM / CFPlugIn Boilerplate

static HRESULT  MARCAudio_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface);
static ULONG    MARCAudio_AddRef(void* inDriver);
static ULONG    MARCAudio_Release(void* inDriver);
static OSStatus MARCAudio_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus MARCAudio_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID);
static OSStatus MARCAudio_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus MARCAudio_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus MARCAudio_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus MARCAudio_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static OSStatus MARCAudio_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static Boolean  MARCAudio_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress);
static OSStatus MARCAudio_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable);
static OSStatus MARCAudio_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize);
static OSStatus MARCAudio_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData);
static OSStatus MARCAudio_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, const void* inData);
static OSStatus MARCAudio_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus MARCAudio_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus MARCAudio_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed);
static OSStatus MARCAudio_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace);
static OSStatus MARCAudio_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);
static OSStatus MARCAudio_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer, void* ioSecondaryBuffer);
static OSStatus MARCAudio_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);

static AudioServerPlugInDriverInterface gAudioServerPlugInDriverInterface = {
    NULL,
    MARCAudio_QueryInterface,
    MARCAudio_AddRef,
    MARCAudio_Release,
    MARCAudio_Initialize,
    MARCAudio_CreateDevice,
    MARCAudio_DestroyDevice,
    MARCAudio_AddDeviceClient,
    MARCAudio_RemoveDeviceClient,
    MARCAudio_PerformDeviceConfigurationChange,
    MARCAudio_AbortDeviceConfigurationChange,
    MARCAudio_HasProperty,
    MARCAudio_IsPropertySettable,
    MARCAudio_GetPropertyDataSize,
    MARCAudio_GetPropertyData,
    MARCAudio_SetPropertyData,
    MARCAudio_StartIO,
    MARCAudio_StopIO,
    MARCAudio_GetZeroTimeStamp,
    MARCAudio_WillDoIOOperation,
    MARCAudio_BeginIOOperation,
    MARCAudio_DoIOOperation,
    MARCAudio_EndIOOperation
};

static AudioServerPlugInDriverInterface* gAudioServerPlugInDriverInterfacePtr = &gAudioServerPlugInDriverInterface;
static AudioServerPlugInDriverRef        gAudioServerPlugInDriverRef = &gAudioServerPlugInDriverInterfacePtr;
static _Atomic UInt32                    gPlugInRefCount = 0;

void* MARCAudio_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    if (CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        atomic_fetch_add(&gPlugInRefCount, 1);
        return (void*)gAudioServerPlugInDriverRef;
    }
    return NULL;
}

static HRESULT MARCAudio_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface) {
    if (inDriver != (void*)gAudioServerPlugInDriverRef || outInterface == NULL) {
        return E_POINTER;
    }
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    Boolean match = CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(requested);
    if (match) {
        atomic_fetch_add(&gPlugInRefCount, 1);
        *outInterface = (LPVOID)gAudioServerPlugInDriverRef;
        return S_OK;
    }
    *outInterface = NULL;
    return E_NOINTERFACE;
}

static ULONG MARCAudio_AddRef(void* inDriver) {
    (void)inDriver;
    return atomic_fetch_add(&gPlugInRefCount, 1) + 1;
}

static ULONG MARCAudio_Release(void* inDriver) {
    (void)inDriver;
    UInt32 prev = atomic_fetch_sub(&gPlugInRefCount, 1);
    return prev > 0 ? prev - 1 : 0;
}

// MARK: - Basic Operations

static OSStatus MARCAudio_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    (void)inDriver;
    gPlugInHost = inHost;
    RecalculateClockTicks();
    memset(gRingBuffer, 0, sizeof(gRingBuffer));
    if (!atomic_exchange_explicit(&gWakeThreadStarted, true, memory_order_acq_rel)) {
        gWakeSem = dispatch_semaphore_create(0);
        if (gWakeSem) {
            pthread_attr_t attr;
            pthread_attr_init(&attr);
            pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
            pthread_create(&gWakeThread, &attr, MARCAudio_WakeLoop, NULL);
            pthread_attr_destroy(&attr);
        }
    }
    return noErr;
}

static OSStatus MARCAudio_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID) {
    (void)inDriver; (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus MARCAudio_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    (void)inDriver; (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus MARCAudio_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientInfo;
    return noErr;
}

static OSStatus MARCAudio_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientInfo;
    return noErr;
}

static OSStatus MARCAudio_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo) {
    (void)inDriver; (void)inChangeAction; (void)inChangeInfo;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;

    pthread_mutex_lock(&gStateMutex);
    Float64 newRate = (Float64)inChangeAction;
    if (IsSupportedSampleRate(newRate)) {
        gSampleRate = newRate;
        RecalculateClockTicks();
        memset(gRingBuffer, 0, sizeof(gRingBuffer));
    }
    pthread_mutex_unlock(&gStateMutex);
    return noErr;
}

static OSStatus MARCAudio_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inChangeAction; (void)inChangeInfo;
    return noErr;
}

// MARK: - Property Dispatch

static Boolean PlugIn_HasProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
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

static Boolean Device_HasProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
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
        case kAudioDevicePropertyPreferredChannelsForStereo:
        case kAudioDevicePropertyPreferredChannelLayout:
        case kAudioDevicePropertyZeroTimeStampPeriod:
        case kMARCPropertyHasActivePlayback:
            return true;
        default:
            return false;
    }
}

static Boolean Stream_HasProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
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

static Boolean Volume_HasProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioControlPropertyScope:
        case kAudioControlPropertyElement:
        case kAudioLevelControlPropertyScalarValue:
        case kAudioLevelControlPropertyDecibelValue:
        case kAudioLevelControlPropertyDecibelRange:
        case kAudioLevelControlPropertyConvertScalarToDecibels:
        case kAudioLevelControlPropertyConvertDecibelsToScalar:
            return true;
        default:
            return false;
    }
}

static Boolean Mute_HasProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioControlPropertyScope:
        case kAudioControlPropertyElement:
        case kAudioBooleanControlPropertyValue:
            return true;
        default:
            return false;
    }
}

static Boolean MARCAudio_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress) {
    (void)inDriver; (void)inClientProcessID;
    if (!inAddress) return false;
    switch (inObjectID) {
        case kObjectID_PlugIn:               return PlugIn_HasProperty(inAddress);
        case kObjectID_Device:               return Device_HasProperty(inAddress);
        case kObjectID_Stream_Output:
        case kObjectID_Stream_Input:         return Stream_HasProperty(inAddress);
        case kObjectID_Volume_Output_Master: return Volume_HasProperty(inAddress);
        case kObjectID_Mute_Output_Master:   return Mute_HasProperty(inAddress);
        default:                             return false;
    }
}

static OSStatus MARCAudio_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable) {
    (void)inDriver; (void)inClientProcessID;
    if (!inAddress || !outIsSettable) return kAudioHardwareIllegalOperationError;
    *outIsSettable = false;

    if (inObjectID == kObjectID_Device && inAddress->mSelector == kAudioDevicePropertyNominalSampleRate) {
        *outIsSettable = true;
    } else if ((inObjectID == kObjectID_Stream_Output || inObjectID == kObjectID_Stream_Input) &&
               (inAddress->mSelector == kAudioStreamPropertyVirtualFormat || inAddress->mSelector == kAudioStreamPropertyPhysicalFormat)) {
        *outIsSettable = true;
    } else if (inObjectID == kObjectID_Volume_Output_Master &&
               (inAddress->mSelector == kAudioLevelControlPropertyScalarValue || inAddress->mSelector == kAudioLevelControlPropertyDecibelValue)) {
        *outIsSettable = true;
    } else if (inObjectID == kObjectID_Mute_Output_Master &&
               inAddress->mSelector == kAudioBooleanControlPropertyValue) {
        *outIsSettable = true;
    }
    return noErr;
}

static OSStatus MARCAudio_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize) {
    (void)inDriver; (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (!inAddress || !outDataSize) return kAudioHardwareIllegalOperationError;

    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioPlugInPropertyTranslateUIDToDevice:
                    *outDataSize = sizeof(AudioObjectID);
                    return noErr;
                case kAudioObjectPropertyManufacturer:
                case kAudioPlugInPropertyResourceBundle:
                    *outDataSize = sizeof(CFStringRef);
                    return noErr;
                case kAudioObjectPropertyOwnedObjects:
                case kAudioPlugInPropertyDeviceList:
                    *outDataSize = sizeof(AudioObjectID);
                    return noErr;
            }
            break;

        case kObjectID_Device:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioDevicePropertyTransportType:
                case kAudioDevicePropertyClockDomain:
                case kAudioDevicePropertyDeviceIsAlive:
                case kAudioDevicePropertyDeviceIsRunning:
                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                case kAudioDevicePropertyLatency:
                case kAudioDevicePropertySafetyOffset:
                case kAudioDevicePropertyIsHidden:
                case kAudioDevicePropertyZeroTimeStampPeriod:
                case kMARCPropertyHasActivePlayback:
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                case kAudioObjectPropertyName:
                case kAudioObjectPropertyManufacturer:
                case kAudioDevicePropertyDeviceUID:
                case kAudioDevicePropertyModelUID:
                    *outDataSize = sizeof(CFStringRef);
                    return noErr;
                case kAudioObjectPropertyOwnedObjects:
                    if (inAddress->mScope == kAudioObjectPropertyScopeGlobal) {
                        *outDataSize = 4 * sizeof(AudioObjectID);
                    } else if (inAddress->mScope == kAudioObjectPropertyScopeOutput) {
                        *outDataSize = 3 * sizeof(AudioObjectID);
                    } else if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        *outDataSize = 1 * sizeof(AudioObjectID);
                    } else {
                        *outDataSize = 0;
                    }
                    return noErr;
                case kAudioDevicePropertyRelatedDevices:
                    *outDataSize = sizeof(AudioObjectID);
                    return noErr;
                case kAudioDevicePropertyStreams:
                    if (inAddress->mScope == kAudioObjectPropertyScopeGlobal) {
                        *outDataSize = 2 * sizeof(AudioObjectID);
                    } else if (inAddress->mScope == kAudioObjectPropertyScopeOutput || inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        *outDataSize = 1 * sizeof(AudioObjectID);
                    } else {
                        *outDataSize = 0;
                    }
                    return noErr;
                case kAudioObjectPropertyControlList:
                    *outDataSize = 2 * sizeof(AudioObjectID);
                    return noErr;
                case kAudioDevicePropertyNominalSampleRate:
                    *outDataSize = sizeof(Float64);
                    return noErr;
                case kAudioDevicePropertyAvailableNominalSampleRates:
                    *outDataSize = 3 * sizeof(AudioValueRange);
                    return noErr;
                case kAudioDevicePropertyPreferredChannelsForStereo:
                    *outDataSize = 2 * sizeof(UInt32);
                    return noErr;
                case kAudioDevicePropertyPreferredChannelLayout:
                    *outDataSize = offsetof(AudioChannelLayout, mChannelDescriptions) + 2 * sizeof(AudioChannelDescription);
                    return noErr;
            }
            break;

        case kObjectID_Stream_Output:
        case kObjectID_Stream_Input:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioStreamPropertyIsActive:
                case kAudioStreamPropertyDirection:
                case kAudioStreamPropertyTerminalType:
                case kAudioStreamPropertyStartingChannel:
                case kAudioStreamPropertyLatency:
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat:
                    *outDataSize = sizeof(AudioStreamBasicDescription);
                    return noErr;
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats:
                    *outDataSize = 3 * sizeof(AudioStreamRangedDescription);
                    return noErr;
            }
            break;

        case kObjectID_Volume_Output_Master:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioControlPropertyScope:
                case kAudioControlPropertyElement:
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                case kAudioLevelControlPropertyScalarValue:
                case kAudioLevelControlPropertyDecibelValue:
                case kAudioLevelControlPropertyConvertScalarToDecibels:
                case kAudioLevelControlPropertyConvertDecibelsToScalar:
                    *outDataSize = sizeof(Float32);
                    return noErr;
                case kAudioLevelControlPropertyDecibelRange:
                    *outDataSize = sizeof(AudioValueRange);
                    return noErr;
            }
            break;

        case kObjectID_Mute_Output_Master:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioControlPropertyScope:
                case kAudioControlPropertyElement:
                case kAudioBooleanControlPropertyValue:
                    *outDataSize = sizeof(UInt32);
                    return noErr;
            }
            break;
    }
    return kAudioHardwareUnknownPropertyError;
}

static AudioStreamBasicDescription MakeStereoASBD(Float64 sampleRate) {
    AudioStreamBasicDescription asbd;
    memset(&asbd, 0, sizeof(asbd));
    asbd.mSampleRate = sampleRate;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    asbd.mBytesPerPacket = kNumChannels * sizeof(Float32);
    asbd.mFramesPerPacket = 1;
    asbd.mBytesPerFrame = kNumChannels * sizeof(Float32);
    asbd.mChannelsPerFrame = kNumChannels;
    asbd.mBitsPerChannel = 32;
    return asbd;
}

static OSStatus MARCAudio_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    (void)inDriver; (void)inClientProcessID;
    if (!inAddress || !outDataSize || !outData) return kAudioHardwareIllegalOperationError;

    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID*)outData = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return noErr;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID*)outData = kAudioPlugInClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return noErr;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectID*)outData = kAudioObjectUnknown;
                    *outDataSize = sizeof(AudioObjectID);
                    return noErr;
                case kAudioObjectPropertyManufacturer:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *(CFStringRef*)outData = CFSTR(kDevice_Manufacturer);
                    *outDataSize = sizeof(CFStringRef);
                    return noErr;
                case kAudioObjectPropertyOwnedObjects:
                case kAudioPlugInPropertyDeviceList:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectID*)outData = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID);
                    return noErr;
                case kAudioPlugInPropertyTranslateUIDToDevice: {
                    if (inDataSize < sizeof(AudioObjectID) || inQualifierDataSize < sizeof(CFStringRef) || !inQualifierData) {
                        return kAudioHardwareBadPropertySizeError;
                    }
                    CFStringRef qUID = *(const CFStringRef*)inQualifierData;
                    *(AudioObjectID*)outData = (qUID && CFEqual(qUID, CFSTR(kDevice_UID))) ? kObjectID_Device : kAudioObjectUnknown;
                    *outDataSize = sizeof(AudioObjectID);
                    return noErr;
                }
                case kAudioPlugInPropertyResourceBundle:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *(CFStringRef*)outData = CFSTR("");
                    *outDataSize = sizeof(CFStringRef);
                    return noErr;
            }
            break;

        case kObjectID_Device:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    *(AudioClassID*)outData = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return noErr;
                case kAudioObjectPropertyClass:
                    *(AudioClassID*)outData = kAudioDeviceClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return noErr;
                case kAudioObjectPropertyOwner:
                    *(AudioObjectID*)outData = kObjectID_PlugIn;
                    *outDataSize = sizeof(AudioObjectID);
                    return noErr;
                case kAudioObjectPropertyName:
                    *(CFStringRef*)outData = CFSTR(kDevice_Name);
                    *outDataSize = sizeof(CFStringRef);
                    return noErr;
                case kAudioObjectPropertyManufacturer:
                    *(CFStringRef*)outData = CFSTR(kDevice_Manufacturer);
                    *outDataSize = sizeof(CFStringRef);
                    return noErr;
                case kAudioDevicePropertyDeviceUID:
                    *(CFStringRef*)outData = CFSTR(kDevice_UID);
                    *outDataSize = sizeof(CFStringRef);
                    return noErr;
                case kAudioDevicePropertyModelUID:
                    *(CFStringRef*)outData = CFSTR(kDevice_ModelUID);
                    *outDataSize = sizeof(CFStringRef);
                    return noErr;
                case kAudioDevicePropertyTransportType:
                    *(UInt32*)outData = kAudioDeviceTransportTypeVirtual;
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                case kAudioDevicePropertyRelatedDevices:
                    *(AudioObjectID*)outData = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID);
                    return noErr;
                case kAudioDevicePropertyClockDomain:
                    *(UInt32*)outData = 0x4D415243;
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                case kAudioDevicePropertyDeviceIsAlive:
                    *(UInt32*)outData = 1;
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                case kAudioDevicePropertyDeviceIsRunning:
                    pthread_mutex_lock(&gStateMutex);
                    *(UInt32*)outData = (gIOClientCount > 0) ? 1 : 0;
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                    *(UInt32*)outData = (inAddress->mScope == kAudioObjectPropertyScopeInput) ? 0 : 1;
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                case kAudioDevicePropertyLatency:
                    *(UInt32*)outData = 0;
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                case kAudioDevicePropertySafetyOffset:
                    *(UInt32*)outData = kSafetyOffsetFrames;
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                case kAudioDevicePropertyIsHidden:
                    *(UInt32*)outData = 0;
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                case kAudioDevicePropertyZeroTimeStampPeriod:
                    *(UInt32*)outData = kZeroTimeStampPeriod;
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                case kMARCPropertyHasActivePlayback: {
                    UInt64 lastWrite = atomic_load_explicit(&gLastNonSilentWriteHostTime, memory_order_acquire);
                    UInt32 active = 0;
                    if (lastWrite != 0 && gIOClientCount > 0) {
                        if (gTimebaseInfo.denom == 0) {
                            mach_timebase_info(&gTimebaseInfo);
                        }
                        UInt64 now = mach_absolute_time();
                        UInt64 diff = (now > lastWrite) ? (now - lastWrite) : 0;
                        Float64 sec = (Float64)diff * ((Float64)gTimebaseInfo.numer / (Float64)gTimebaseInfo.denom) / 1000000000.0;
                        if (sec < 1.6) {
                            active = 1;
                        }
                    }
                    *(UInt32*)outData = active;
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                }
                case kAudioObjectPropertyOwnedObjects: {
                    AudioObjectID* list = (AudioObjectID*)outData;
                    if (inAddress->mScope == kAudioObjectPropertyScopeGlobal) {
                        if (inDataSize < 4 * sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                        list[0] = kObjectID_Stream_Output;
                        list[1] = kObjectID_Stream_Input;
                        list[2] = kObjectID_Volume_Output_Master;
                        list[3] = kObjectID_Mute_Output_Master;
                        *outDataSize = 4 * sizeof(AudioObjectID);
                    } else if (inAddress->mScope == kAudioObjectPropertyScopeOutput) {
                        if (inDataSize < 3 * sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                        list[0] = kObjectID_Stream_Output;
                        list[1] = kObjectID_Volume_Output_Master;
                        list[2] = kObjectID_Mute_Output_Master;
                        *outDataSize = 3 * sizeof(AudioObjectID);
                    } else if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                        list[0] = kObjectID_Stream_Input;
                        *outDataSize = sizeof(AudioObjectID);
                    } else {
                        *outDataSize = 0;
                    }
                    return noErr;
                }
                case kAudioDevicePropertyStreams: {
                    AudioObjectID* list = (AudioObjectID*)outData;
                    if (inAddress->mScope == kAudioObjectPropertyScopeGlobal) {
                        if (inDataSize < 2 * sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                        list[0] = kObjectID_Stream_Output;
                        list[1] = kObjectID_Stream_Input;
                        *outDataSize = 2 * sizeof(AudioObjectID);
                    } else if (inAddress->mScope == kAudioObjectPropertyScopeOutput) {
                        list[0] = kObjectID_Stream_Output;
                        *outDataSize = sizeof(AudioObjectID);
                    } else if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        list[0] = kObjectID_Stream_Input;
                        *outDataSize = sizeof(AudioObjectID);
                    } else {
                        *outDataSize = 0;
                    }
                    return noErr;
                }
                case kAudioObjectPropertyControlList: {
                    AudioObjectID* list = (AudioObjectID*)outData;
                    if (inDataSize < 2 * sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    list[0] = kObjectID_Volume_Output_Master;
                    list[1] = kObjectID_Mute_Output_Master;
                    *outDataSize = 2 * sizeof(AudioObjectID);
                    return noErr;
                }
                case kAudioDevicePropertyNominalSampleRate:
                    pthread_mutex_lock(&gStateMutex);
                    *(Float64*)outData = gSampleRate;
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(Float64);
                    return noErr;
                case kAudioDevicePropertyAvailableNominalSampleRates: {
                    if (inDataSize < 3 * sizeof(AudioValueRange)) return kAudioHardwareBadPropertySizeError;
                    AudioValueRange* ranges = (AudioValueRange*)outData;
                    ranges[0] = (AudioValueRange){44100.0, 44100.0};
                    ranges[1] = (AudioValueRange){48000.0, 48000.0};
                    ranges[2] = (AudioValueRange){96000.0, 96000.0};
                    *outDataSize = 3 * sizeof(AudioValueRange);
                    return noErr;
                }
                case kAudioDevicePropertyPreferredChannelsForStereo: {
                    UInt32* ch = (UInt32*)outData;
                    ch[0] = 1;
                    ch[1] = 2;
                    *outDataSize = 2 * sizeof(UInt32);
                    return noErr;
                }
                case kAudioDevicePropertyPreferredChannelLayout: {
                    UInt32 needed = offsetof(AudioChannelLayout, mChannelDescriptions) + 2 * sizeof(AudioChannelDescription);
                    if (inDataSize < needed) return kAudioHardwareBadPropertySizeError;
                    AudioChannelLayout* layout = (AudioChannelLayout*)outData;
                    memset(layout, 0, needed);
                    layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
                    layout->mNumberChannelDescriptions = 2;
                    layout->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
                    layout->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
                    *outDataSize = needed;
                    return noErr;
                }
            }
            break;

        case kObjectID_Stream_Output:
        case kObjectID_Stream_Input: {
            Boolean isInput = (inObjectID == kObjectID_Stream_Input);
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    *(AudioClassID*)outData = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return noErr;
                case kAudioObjectPropertyClass:
                    *(AudioClassID*)outData = kAudioStreamClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return noErr;
                case kAudioObjectPropertyOwner:
                    *(AudioObjectID*)outData = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID);
                    return noErr;
                case kAudioStreamPropertyIsActive:
                    *(UInt32*)outData = 1;
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                case kAudioStreamPropertyDirection:
                    *(UInt32*)outData = isInput ? 1 : 0;
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                case kAudioStreamPropertyTerminalType:
                    *(UInt32*)outData = isInput ? kAudioStreamTerminalTypeLine : kAudioStreamTerminalTypeSpeaker;
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                case kAudioStreamPropertyStartingChannel:
                    *(UInt32*)outData = 1;
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                case kAudioStreamPropertyLatency:
                    *(UInt32*)outData = 0;
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat:
                    pthread_mutex_lock(&gStateMutex);
                    *(AudioStreamBasicDescription*)outData = MakeStereoASBD(gSampleRate);
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(AudioStreamBasicDescription);
                    return noErr;
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats: {
                    if (inDataSize < 3 * sizeof(AudioStreamRangedDescription)) return kAudioHardwareBadPropertySizeError;
                    AudioStreamRangedDescription* list = (AudioStreamRangedDescription*)outData;
                    Float64 rates[3] = {44100.0, 48000.0, 96000.0};
                    for (int i = 0; i < 3; i++) {
                        list[i].mFormat = MakeStereoASBD(rates[i]);
                        list[i].mSampleRateRange = (AudioValueRange){rates[i], rates[i]};
                    }
                    *outDataSize = 3 * sizeof(AudioStreamRangedDescription);
                    return noErr;
                }
            }
            break;
        }

        case kObjectID_Volume_Output_Master:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    *(AudioClassID*)outData = kAudioLevelControlClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return noErr;
                case kAudioObjectPropertyClass:
                    *(AudioClassID*)outData = kAudioVolumeControlClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return noErr;
                case kAudioObjectPropertyOwner:
                    *(AudioObjectID*)outData = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID);
                    return noErr;
                case kAudioControlPropertyScope:
                    *(AudioObjectPropertyScope*)outData = kAudioObjectPropertyScopeOutput;
                    *outDataSize = sizeof(AudioObjectPropertyScope);
                    return noErr;
                case kAudioControlPropertyElement:
                    *(AudioObjectPropertyElement*)outData = kAudioObjectPropertyElementMain;
                    *outDataSize = sizeof(AudioObjectPropertyElement);
                    return noErr;
                case kAudioLevelControlPropertyScalarValue:
                    pthread_mutex_lock(&gStateMutex);
                    *(Float32*)outData = gVolumeScalar;
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(Float32);
                    return noErr;
                case kAudioLevelControlPropertyDecibelValue:
                    pthread_mutex_lock(&gStateMutex);
                    *(Float32*)outData = ScalarToDB(gVolumeScalar);
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(Float32);
                    return noErr;
                case kAudioLevelControlPropertyDecibelRange:
                    *(AudioValueRange*)outData = (AudioValueRange){kMinVolumeDB, kMaxVolumeDB};
                    *outDataSize = sizeof(AudioValueRange);
                    return noErr;
                case kAudioLevelControlPropertyConvertScalarToDecibels:
                    *(Float32*)outData = ScalarToDB(*(Float32*)outData);
                    *outDataSize = sizeof(Float32);
                    return noErr;
                case kAudioLevelControlPropertyConvertDecibelsToScalar:
                    *(Float32*)outData = DBToScalar(*(Float32*)outData);
                    *outDataSize = sizeof(Float32);
                    return noErr;
            }
            break;

        case kObjectID_Mute_Output_Master:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    *(AudioClassID*)outData = kAudioBooleanControlClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return noErr;
                case kAudioObjectPropertyClass:
                    *(AudioClassID*)outData = kAudioMuteControlClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return noErr;
                case kAudioObjectPropertyOwner:
                    *(AudioObjectID*)outData = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID);
                    return noErr;
                case kAudioControlPropertyScope:
                    *(AudioObjectPropertyScope*)outData = kAudioObjectPropertyScopeOutput;
                    *outDataSize = sizeof(AudioObjectPropertyScope);
                    return noErr;
                case kAudioControlPropertyElement:
                    *(AudioObjectPropertyElement*)outData = kAudioObjectPropertyElementMain;
                    *outDataSize = sizeof(AudioObjectPropertyElement);
                    return noErr;
                case kAudioBooleanControlPropertyValue:
                    pthread_mutex_lock(&gStateMutex);
                    *(UInt32*)outData = gMuted;
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(UInt32);
                    return noErr;
            }
            break;
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus MARCAudio_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, const void* inData) {
    (void)inDriver; (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (!inAddress || !inData) return kAudioHardwareIllegalOperationError;

    if (inObjectID == kObjectID_Device && inAddress->mSelector == kAudioDevicePropertyNominalSampleRate) {
        if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
        Float64 rate = *(const Float64*)inData;
        if (!IsSupportedSampleRate(rate)) return kAudioDeviceUnsupportedFormatError;
        pthread_mutex_lock(&gStateMutex);
        Boolean changed = (gSampleRate != rate);
        pthread_mutex_unlock(&gStateMutex);
        if (changed && gPlugInHost) {
            gPlugInHost->RequestDeviceConfigurationChange(gPlugInHost, kObjectID_Device, (UInt64)rate, NULL);
        }
        return noErr;
    }

    if ((inObjectID == kObjectID_Stream_Output || inObjectID == kObjectID_Stream_Input) &&
        (inAddress->mSelector == kAudioStreamPropertyVirtualFormat || inAddress->mSelector == kAudioStreamPropertyPhysicalFormat)) {
        if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
        const AudioStreamBasicDescription* asbd = (const AudioStreamBasicDescription*)inData;
        if (asbd->mFormatID != kAudioFormatLinearPCM || asbd->mChannelsPerFrame != kNumChannels || !IsSupportedSampleRate(asbd->mSampleRate)) {
            return kAudioDeviceUnsupportedFormatError;
        }
        pthread_mutex_lock(&gStateMutex);
        Boolean changed = (gSampleRate != asbd->mSampleRate);
        pthread_mutex_unlock(&gStateMutex);
        if (changed && gPlugInHost) {
            gPlugInHost->RequestDeviceConfigurationChange(gPlugInHost, kObjectID_Device, (UInt64)asbd->mSampleRate, NULL);
        }
        return noErr;
    }

    if (inObjectID == kObjectID_Volume_Output_Master) {
        if (inAddress->mSelector == kAudioLevelControlPropertyScalarValue) {
            if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            Float32 v = *(const Float32*)inData;
            if (v < 0.0f) v = 0.0f;
            if (v > 1.0f) v = 1.0f;
            pthread_mutex_lock(&gStateMutex);
            Boolean changed = (fabsf(gVolumeScalar - v) > 0.0001f);
            gVolumeScalar = v;
            pthread_mutex_unlock(&gStateMutex);
            if (changed && gPlugInHost) {
                AudioObjectPropertyAddress changedAddrs[2] = {
                    {kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain},
                    {kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain}
                };
                gPlugInHost->PropertiesChanged(gPlugInHost, kObjectID_Volume_Output_Master, 2, changedAddrs);
            }
            return noErr;
        } else if (inAddress->mSelector == kAudioLevelControlPropertyDecibelValue) {
            if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            Float32 v = DBToScalar(*(const Float32*)inData);
            pthread_mutex_lock(&gStateMutex);
            gVolumeScalar = v;
            pthread_mutex_unlock(&gStateMutex);
            if (gPlugInHost) {
                AudioObjectPropertyAddress changedAddrs[2] = {
                    {kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain},
                    {kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain}
                };
                gPlugInHost->PropertiesChanged(gPlugInHost, kObjectID_Volume_Output_Master, 2, changedAddrs);
            }
            return noErr;
        }
    }

    if (inObjectID == kObjectID_Mute_Output_Master && inAddress->mSelector == kAudioBooleanControlPropertyValue) {
        if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
        UInt32 m = (*(const UInt32*)inData) ? 1 : 0;
        pthread_mutex_lock(&gStateMutex);
        Boolean changed = (gMuted != m);
        gMuted = m;
        pthread_mutex_unlock(&gStateMutex);
        if (changed && gPlugInHost) {
            AudioObjectPropertyAddress changedAddr = {
                kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain
            };
            gPlugInHost->PropertiesChanged(gPlugInHost, kObjectID_Mute_Output_Master, 1, &changedAddr);
        }
        return noErr;
    }

    return kAudioHardwareUnknownPropertyError;
}

// MARK: - IO Operations & Real-Time Loopback Ring Buffer

static OSStatus MARCAudio_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inDriver; (void)inClientID;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;

    pthread_mutex_lock(&gStateMutex);
    Boolean startedFromZero = (gIOClientCount == 0);
    if (startedFromZero) {
        RecalculateClockTicks();
        gAnchorHostTime = mach_absolute_time();
        gNumberTimeStamps = 0;
        memset(gRingBuffer, 0, sizeof(gRingBuffer));
        atomic_store(&gLastWrittenEndSample, 0);
    }
    gIOClientCount++;
    pthread_mutex_unlock(&gStateMutex);
    if (startedFromZero && gWakeSem) {
        atomic_store_explicit(&gWakeRunningChanged, true, memory_order_release);
        dispatch_semaphore_signal(gWakeSem);
    }
    return noErr;
}

static OSStatus MARCAudio_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inDriver; (void)inClientID;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;

    pthread_mutex_lock(&gStateMutex);
    if (gIOClientCount > 0) {
        gIOClientCount--;
    }
    if (gIOClientCount == 0) {
        gNumberTimeStamps = 0;
        gAnchorHostTime = 0;
        memset(gRingBuffer, 0, sizeof(gRingBuffer));
        atomic_store_explicit(&gUnreadWriteCount, 0, memory_order_relaxed);
        atomic_store_explicit(&gWakeSentForBurst, false, memory_order_relaxed);
        atomic_store_explicit(&gLastNonSilentWriteHostTime, 0, memory_order_release);
    }
    pthread_mutex_unlock(&gStateMutex);
    return noErr;
}

static OSStatus MARCAudio_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed) {
    (void)inDriver; (void)inClientID;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;

    pthread_mutex_lock(&gStateMutex);
    UInt64 now = mach_absolute_time();
    Float64 ticksPerRing = gHostTicksPerFrame * (Float64)kZeroTimeStampPeriod;
    UInt64 elapsedTicks = (now > gAnchorHostTime) ? (now - gAnchorHostTime) : 0;
    UInt64 step = (ticksPerRing > 0.0) ? (UInt64)((Float64)elapsedTicks / ticksPerRing) : 0;
    gNumberTimeStamps = step;
    *outSampleTime = (Float64)(step * kZeroTimeStampPeriod);
    *outHostTime = gAnchorHostTime + (UInt64)((Float64)step * ticksPerRing);
    *outSeed = 1;
    pthread_mutex_unlock(&gStateMutex);
    return noErr;
}

static OSStatus MARCAudio_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID;
    *outWillDoInPlace = true;
    switch (inOperationID) {
        case kAudioServerPlugInIOOperationWriteMix:
        case kAudioServerPlugInIOOperationReadInput:
            *outWillDo = true;
            return noErr;
        default:
            *outWillDo = false;
            return noErr;
    }
}

static OSStatus MARCAudio_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return noErr;
}

static OSStatus MARCAudio_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer, void* ioSecondaryBuffer) {
    (void)inDriver; (void)inClientID; (void)ioSecondaryBuffer;
    if (inDeviceObjectID != kObjectID_Device || !ioMainBuffer || !inIOCycleInfo) {
        return kAudioHardwareIllegalOperationError;
    }

    Float32* samples = (Float32*)ioMainBuffer;

    if (inOperationID == kAudioServerPlugInIOOperationWriteMix && inStreamObjectID == kObjectID_Stream_Output) {
        int64_t startSample = (int64_t)llround(inIOCycleInfo->mOutputTime.mSampleTime);
        Float32 gain = gMuted ? 0.0f : 1.0f;
        Boolean hasSignal = false;
        for (UInt32 f = 0; f < inIOBufferFrameSize; f++) {
            UInt32 idx = ((UInt32)(startSample + f) & kRingMask) * kNumChannels;
            Float32 l = samples[f * kNumChannels] * gain;
            Float32 r = samples[f * kNumChannels + 1] * gain;
            gRingBuffer[idx]     = l;
            gRingBuffer[idx + 1] = r;
            if (fabsf(l) > 1e-6f || fabsf(r) > 1e-6f) {
                hasSignal = true;
            }
        }
        atomic_fetch_add(&gOutputClients, 1);
        atomic_store_explicit(&gLastWrittenEndSample, startSample + (int64_t)inIOBufferFrameSize, memory_order_release);
        if (hasSignal) {
            atomic_store_explicit(&gLastNonSilentWriteHostTime, mach_absolute_time(), memory_order_release);
            if (gWakeSem) {
                UInt32 unread = atomic_fetch_add_explicit(&gUnreadWriteCount, 1, memory_order_relaxed) + 1;
                if (unread >= 2 && !atomic_exchange_explicit(&gWakeSentForBurst, true, memory_order_acq_rel)) {
                    atomic_store_explicit(&gWakePlaybackReady, true, memory_order_release);
                    dispatch_semaphore_signal(gWakeSem);
                }
            }
        }
    } else if (inOperationID == kAudioServerPlugInIOOperationReadInput && inStreamObjectID == kObjectID_Stream_Input) {
        atomic_store_explicit(&gUnreadWriteCount, 0, memory_order_relaxed);
        atomic_store_explicit(&gWakeSentForBurst, false, memory_order_relaxed);
        int64_t readEnd = (int64_t)llround(inIOCycleInfo->mInputTime.mSampleTime) + (int64_t)inIOBufferFrameSize;
        int64_t lastWrite = atomic_load_explicit(&gLastWrittenEndSample, memory_order_acquire);
        // Read 1 safety buffer behind WriteMix; output silence if no app has written recently
        if (lastWrite == 0 || (readEnd - lastWrite) > 8192) {
            memset(samples, 0, inIOBufferFrameSize * kNumChannels * sizeof(Float32));
        } else {
            int64_t startSample = (int64_t)llround(inIOCycleInfo->mInputTime.mSampleTime) - (int64_t)kSafetyOffsetFrames;
            for (UInt32 f = 0; f < inIOBufferFrameSize; f++) {
                UInt32 idx = ((UInt32)(startSample + f) & kRingMask) * kNumChannels;
                samples[f * kNumChannels]     = gRingBuffer[idx];
                samples[f * kNumChannels + 1] = gRingBuffer[idx + 1];
            }
        }
    }
    return noErr;
}

static OSStatus MARCAudio_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return noErr;
}
