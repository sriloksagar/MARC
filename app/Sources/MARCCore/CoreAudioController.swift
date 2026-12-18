import Foundation
import CoreAudio
import AudioToolbox

public struct AudioDeviceInfo: Identifiable, Equatable, Sendable {
    public let id: AudioDeviceID
    public let name: String
    public let uid: String
    public let transportType: UInt32
    public let isAggregate: Bool
    public let outChannels: Int
    public let hasVolume: Bool
    public let hasMute: Bool
    public let subdeviceIDs: [AudioDeviceID]

    public init(
        id: AudioDeviceID,
        name: String,
        uid: String,
        transportType: UInt32,
        isAggregate: Bool,
        outChannels: Int,
        hasVolume: Bool,
        hasMute: Bool,
        subdeviceIDs: [AudioDeviceID] = []
    ) {
        self.id = id
        self.name = name
        self.uid = uid
        self.transportType = transportType
        self.isAggregate = isAggregate
        self.outChannels = outChannels
        self.hasVolume = hasVolume
        self.hasMute = hasMute
        self.subdeviceIDs = subdeviceIDs
    }
}

public protocol CoreAudioQuerying: Sendable {
    func allOutputDevices() -> [AudioDeviceInfo]
    func defaultOutputDeviceID() -> AudioDeviceID?
    func getVolume(deviceID: AudioDeviceID) -> Double?
    func getMute(deviceID: AudioDeviceID) -> Bool?
    func getDataSourceCode(_ id: AudioDeviceID) -> UInt32?
}

private let coreAudioListenerProc: AudioObjectPropertyListenerProc = { _, _, _, clientData in
    guard let clientData else { return noErr }
    let controller = Unmanaged<CoreAudioController>.fromOpaque(clientData).takeUnretainedValue()
    controller.scheduleOnChange()
    return noErr
}

public final class CoreAudioController: CoreAudioQuerying, @unchecked Sendable {
    public var onChange: (() -> Void)?

    private var systemListenerInstalled = false
    private var monitoredDeviceIDs: Set<AudioDeviceID> = []
    private let notifyLock = NSLock()
    private var pendingNotifyWorkItem: DispatchWorkItem?

    public init() {}

    deinit {
        removeAllListeners()
    }

    // MARK: - Device Discovery

    private func allDeviceIDs() -> [AudioDeviceID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids
    }

    public func allOutputDevices() -> [AudioDeviceInfo] {
        return allDeviceIDs().compactMap { id in
            let outCh = outputChannelCount(id)
            guard outCh > 0 else { return nil }
            let name = getStringProperty(id, selector: kAudioObjectPropertyName) ?? "Audio Device \(id)"
            let uid = getStringProperty(id, selector: kAudioDevicePropertyDeviceUID) ?? "\(id)"
            let transport = getUInt32Property(id, selector: kAudioDevicePropertyTransportType) ?? 0
            let isAgg = (transport == kAudioDeviceTransportTypeAggregate)
            let subIDs = isAgg ? aggregateSubdevices(id) : []
            return AudioDeviceInfo(
                id: id,
                name: name,
                uid: uid,
                transportType: transport,
                isAggregate: isAgg,
                outChannels: outCh,
                hasVolume: supportsSettableVolume(id),
                hasMute: supportsSettableMute(id),
                subdeviceIDs: subIDs
            )
        }
    }

    public func defaultOutputDeviceID() -> AudioDeviceID? {
        getUInt32Property(AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDefaultOutputDevice)
    }

    @discardableResult
    public func setDefaultOutputDevice(_ id: AudioDeviceID) -> Bool {
        var deviceID = id
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<AudioDeviceID>.size),
            &deviceID
        )
        return status == noErr
    }

    public func findMacSpeakerDevice() -> AudioDeviceInfo? {
        let devices = allOutputDevices()
        if let builtIn = devices.first(where: { $0.uid == "BuiltInSpeakerDevice" && $0.hasVolume }) {
            return builtIn
        }
        if let builtInTransport = devices.first(where: {
            $0.transportType == kAudioDeviceTransportTypeBuiltIn && $0.hasVolume && !$0.isAggregate
        }) {
            return builtInTransport
        }
        return devices.first(where: { !$0.isAggregate && $0.hasVolume })
    }

    public static let marcMultiOutputUID = "com.srilok.marc.multioutput"

    public func findMultiOutputDevice() -> AudioDeviceInfo? {
        let devices = allOutputDevices()
        return devices.first(where: { $0.isAggregate && $0.uid.contains("StackedOutput") })
            ?? devices.first(where: { $0.isAggregate && $0.uid == Self.marcMultiOutputUID })
            ?? devices.first(where: { $0.isAggregate })
    }

    @discardableResult
    public func createOrUpdateMARCMultiOutput(subdeviceUIDs: [String], primaryUID: String) -> AudioDeviceID? {
        guard subdeviceUIDs.count >= 2 else { return nil }

        // If MARC's own aggregate device exists, recreate it cleanly so subdevice list matches
        if let existing = allOutputDevices().first(where: { $0.uid == Self.marcMultiOutputUID }) {
            let currentSubUIDs = Set(existing.subdeviceIDs.compactMap { subID in
                getStringProperty(subID, selector: kAudioDevicePropertyDeviceUID)
            })
            if currentSubUIDs == Set(subdeviceUIDs) {
                return existing.id
            }
            _ = AudioHardwareDestroyAggregateDevice(existing.id)
        }

        let subdevices: [[String: Any]] = subdeviceUIDs.map { uid in
            [
                kAudioSubDeviceUIDKey: uid,
                kAudioSubDeviceDriftCompensationKey: (uid != primaryUID) ? 1 : 0
            ]
        }

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MARC Multi-Output",
            kAudioAggregateDeviceUIDKey: Self.marcMultiOutputUID,
            kAudioAggregateDeviceIsPrivateKey: 0,
            kAudioAggregateDeviceIsStackedKey: 1,
            kAudioAggregateDeviceMainSubDeviceKey: primaryUID,
            kAudioAggregateDeviceSubDeviceListKey: subdevices
        ]

        var newDeviceID: AudioDeviceID = 0
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &newDeviceID)
        guard status == noErr, newDeviceID != 0 else {
            return nil
        }
        return newDeviceID
    }

    // MARK: - Volume & Mute Control

    public func getVolume(deviceID: AudioDeviceID) -> Double? {
        if let v = getScalarVolume(deviceID, element: kAudioObjectPropertyElementMain) {
            return Double(v)
        }
        if let ch1 = getScalarVolume(deviceID, element: 1) {
            if let ch2 = getScalarVolume(deviceID, element: 2) {
                return Double((ch1 + ch2) * 0.5)
            }
            return Double(ch1)
        }
        return nil
    }

    @discardableResult
    public func setVolume(deviceID: AudioDeviceID, volume: Double) -> Bool {
        let clamped = Float32(min(max(volume, 0.0), 1.0))
        if setScalarVolume(deviceID, element: kAudioObjectPropertyElementMain, value: clamped) {
            return true
        }
        let s1 = setScalarVolume(deviceID, element: 1, value: clamped)
        let s2 = setScalarVolume(deviceID, element: 2, value: clamped)
        return s1 || s2
    }

    public func getMute(deviceID: AudioDeviceID) -> Bool? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return nil }
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &muted) == noErr else { return nil }
        return muted != 0
    }

    @discardableResult
    public func setMute(deviceID: AudioDeviceID, muted: Bool) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return false }
        var isSettable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceID, &addr, &isSettable) == noErr, isSettable.boolValue else {
            return false
        }
        var val: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &val) == noErr
    }

    // MARK: - Stereo L/R Balance & Input Discovery

    public func supportsBalance(deviceID: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainBalance,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &addr) {
            var settable: DarwinBoolean = false
            if AudioObjectIsPropertySettable(deviceID, &addr, &settable) == noErr, settable.boolValue {
                return true
            }
        }
        return supportsPerChannelVolume(deviceID)
    }

    /// Sets Left/Right balance (0.0 = full Left, 0.5 = Center, 1.0 = full Right).
    @discardableResult
    public func setBalance(deviceID: AudioDeviceID, balance: Double, baseVolume: Double? = nil) -> Bool {
        let clamped = Float32(min(max(balance, 0.0), 1.0))
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainBalance,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &addr) {
            var settable: DarwinBoolean = false
            if AudioObjectIsPropertySettable(deviceID, &addr, &settable) == noErr, settable.boolValue {
                var val = clamped
                if AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &val) == noErr {
                    return true
                }
            }
        }

        // Fallback for stereo devices with independent Ch 1 (Left) & Ch 2 (Right) volume scalars
        if supportsPerChannelVolume(deviceID) {
            let base = Float32(min(max(baseVolume ?? (getVolume(deviceID: deviceID) ?? 0.5), 0.0), 1.0))
            let leftGain = clamped <= 0.5 ? Float32(1.0) : max(0.0, (1.0 - clamped) * 2.0)
            let rightGain = clamped >= 0.5 ? Float32(1.0) : max(0.0, clamped * 2.0)
            let s1 = setScalarVolume(deviceID, element: 1, value: base * leftGain)
            let s2 = setScalarVolume(deviceID, element: 2, value: base * rightGain)
            return s1 || s2
        }
        return false
    }

    public func defaultInputDeviceInfo() -> (id: AudioDeviceID, name: String, channels: Int)? {
        guard let inID = getUInt32Property(AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDefaultInputDevice),
              inID != 0 else {
            return nil
        }
        let ch = inputChannelCount(inID)
        guard ch > 0 else { return nil }
        let name = getStringProperty(inID, selector: kAudioObjectPropertyName) ?? "Microphone"
        return (inID, name, ch)
    }

    /// Returns the best physical microphone for spatial calibration (skipping virtual loopback drivers such as MARC Spatial Audio),
    /// preferring multi-channel (>=2ch) non-Bluetooth mics over 1ch / Bluetooth HFP mics.
    public func physicalInputDeviceInfo() -> (id: AudioDeviceID, name: String, channels: Int)? {
        struct Candidate {
            let id: AudioDeviceID
            let name: String
            let channels: Int
            let transport: UInt32
            let isDefault: Bool
        }

        let defID = getUInt32Property(AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDefaultInputDevice) ?? 0

        let candidates: [Candidate] = allDeviceIDs().compactMap { id in
            guard id != 0 else { return nil }
            let ch = inputChannelCount(id)
            guard ch > 0 else { return nil }
            let transport = getUInt32Property(id, selector: kAudioDevicePropertyTransportType) ?? 0
            if transport == kAudioDeviceTransportTypeVirtual || transport == kAudioDeviceTransportTypeAggregate {
                return nil
            }
            let uid = getStringProperty(id, selector: kAudioDevicePropertyDeviceUID) ?? ""
            if uid == SpatialDriverInstaller.driverUID {
                return nil
            }
            let name = getStringProperty(id, selector: kAudioObjectPropertyName) ?? "Microphone"
            return Candidate(id: id, name: name, channels: ch, transport: transport, isDefault: id == defID)
        }

        let best = candidates.max { lhs, rhs in
            let lhsStereo = lhs.channels >= 2
            let rhsStereo = rhs.channels >= 2
            if lhsStereo != rhsStereo { return !lhsStereo }

            let lhsBT = (lhs.transport == kAudioDeviceTransportTypeBluetooth || lhs.transport == kAudioDeviceTransportTypeBluetoothLE)
            let rhsBT = (rhs.transport == kAudioDeviceTransportTypeBluetooth || rhs.transport == kAudioDeviceTransportTypeBluetoothLE)
            if lhsBT != rhsBT { return lhsBT }

            if lhs.isDefault != rhs.isDefault { return !lhs.isDefault }
            return lhs.channels < rhs.channels
        }

        guard let best else { return nil }
        return (best.id, best.name, best.channels)
    }

    /// Queries CoreAudio output device latency + safety offset + stream latency in milliseconds.
    public func outputLatencyMs(deviceID: AudioDeviceID) -> Double {
        let rate = getFloat64Property(deviceID, selector: kAudioDevicePropertyNominalSampleRate) ?? 48000.0
        guard rate > 0 else { return 0 }
        let devLatency = Double(getUInt32Property(deviceID, scope: kAudioDevicePropertyScopeOutput, selector: kAudioDevicePropertyLatency) ?? 0)
        let safetyOffset = Double(getUInt32Property(deviceID, scope: kAudioDevicePropertyScopeOutput, selector: kAudioDevicePropertySafetyOffset) ?? 0)
        return ((devLatency + safetyOffset) / rate) * 1000.0
    }

    private func supportsPerChannelVolume(_ id: AudioDeviceID) -> Bool {
        var addr1 = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput, mElement: 1)
        var addr2 = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput, mElement: 2)
        guard AudioObjectHasProperty(id, &addr1), AudioObjectHasProperty(id, &addr2) else { return false }
        var s1: DarwinBoolean = false
        var s2: DarwinBoolean = false
        return AudioObjectIsPropertySettable(id, &addr1, &s1) == noErr && s1.boolValue
            && AudioObjectIsPropertySettable(id, &addr2, &s2) == noErr && s2.boolValue
    }

    private func inputChannelCount(_ id: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let buf = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { buf.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, buf) == noErr else { return 0 }
        let abl = buf.assumingMemoryBound(to: AudioBufferList.self)
        let list = UnsafeMutableAudioBufferListPointer(abl)
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    // MARK: - Listeners (C function pointers, zero block leaks)

    public func startObserving(deviceIDs: [AudioDeviceID]) {
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let sysID = AudioObjectID(kAudioObjectSystemObject)

        if !systemListenerInstalled {
            var devAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectAddPropertyListener(sysID, &devAddr, coreAudioListenerProc, selfPtr)

            var defAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectAddPropertyListener(sysID, &defAddr, coreAudioListenerProc, selfPtr)
            systemListenerInstalled = true
        }

        let targetSet = Set(deviceIDs.filter { $0 != 0 })
        guard targetSet != monitoredDeviceIDs else { return }

        removeDeviceListeners(selfPtr: selfPtr)

        for targetID in targetSet {
            var volAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectAddPropertyListener(targetID, &volAddr, coreAudioListenerProc, selfPtr)

            var muteAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectAddPropertyListener(targetID, &muteAddr, coreAudioListenerProc, selfPtr)
        }
        monitoredDeviceIDs = targetSet
    }

    public func startObserving(macDeviceID: AudioDeviceID?) {
        if let id = macDeviceID, id != 0 {
            startObserving(deviceIDs: [id])
        } else {
            startObserving(deviceIDs: [])
        }
    }

    public func removeAllListeners() {
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let sysID = AudioObjectID(kAudioObjectSystemObject)
        if systemListenerInstalled {
            var devAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListener(sysID, &devAddr, coreAudioListenerProc, selfPtr)

            var defAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListener(sysID, &defAddr, coreAudioListenerProc, selfPtr)
            systemListenerInstalled = false
        }
        removeDeviceListeners(selfPtr: selfPtr)
    }

    private func removeDeviceListeners(selfPtr: UnsafeMutableRawPointer) {
        guard !monitoredDeviceIDs.isEmpty else { return }
        let oldIDs = monitoredDeviceIDs
        monitoredDeviceIDs.removeAll()

        for oldID in oldIDs {
            var volAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListener(oldID, &volAddr, coreAudioListenerProc, selfPtr)

            var muteAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListener(oldID, &muteAddr, coreAudioListenerProc, selfPtr)
        }
    }

    fileprivate func scheduleOnChange() {
        notifyLock.lock()
        pendingNotifyWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.onChange?()
        }
        pendingNotifyWorkItem = item
        notifyLock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: item)
    }

    // MARK: - Private Helpers

    private func getScalarVolume(_ id: AudioDeviceID, element: AudioObjectPropertyElement) -> Float32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: element
        )
        guard AudioObjectHasProperty(id, &addr) else { return nil }
        var val: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &val) == noErr else { return nil }
        return val
    }

    private func setScalarVolume(_ id: AudioDeviceID, element: AudioObjectPropertyElement, value: Float32) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: element
        )
        guard AudioObjectHasProperty(id, &addr) else { return false }
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(id, &addr, &settable) == noErr, settable.boolValue else { return false }
        var v = value
        return AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v) == noErr
    }

    private func supportsSettableVolume(_ id: AudioDeviceID) -> Bool {
        for elem in [kAudioObjectPropertyElementMain, 1] {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: elem
            )
            if AudioObjectHasProperty(id, &addr) {
                var settable: DarwinBoolean = false
                if AudioObjectIsPropertySettable(id, &addr, &settable) == noErr, settable.boolValue {
                    return true
                }
            }
        }
        return false
    }

    private func supportsSettableMute(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(id, &addr) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(id, &addr, &settable) == noErr && settable.boolValue
    }

    private func outputChannelCount(_ id: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let buf = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { buf.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, buf) == noErr else { return 0 }
        let abl = buf.assumingMemoryBound(to: AudioBufferList.self)
        let list = UnsafeMutableAudioBufferListPointer(abl)
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private func aggregateSubdevices(_ id: AudioDeviceID) -> [AudioDeviceID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioAggregateDevicePropertyActiveSubDeviceList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var subs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &subs) == noErr else { return [] }
        return subs
    }

    public func getDataSourceCode(_ id: AudioDeviceID) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(id, &addr) else { return nil }
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &val) == noErr else { return nil }
        return val
    }

    public func isJackConnected(_ id: AudioDeviceID) -> Bool? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyJackIsConnected,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(id, &addr) else { return nil }
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &val) == noErr else { return nil }
        return val != 0
    }

    private func getStringProperty(_ id: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(id, &addr) else { return nil }
        var val: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &val) == noErr,
              let cf = val?.takeRetainedValue() else {
            return nil
        }
        return cf as String
    }

    private func getUInt32Property(
        _ id: AudioObjectID,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        selector: AudioObjectPropertySelector
    ) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(id, &addr) else { return nil }
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &val) == noErr else { return nil }
        return val
    }

    private func getFloat64Property(
        _ id: AudioObjectID,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        selector: AudioObjectPropertySelector
    ) -> Double? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(id, &addr) else { return nil }
        var val: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &val) == noErr else { return nil }
        return val
    }
}
