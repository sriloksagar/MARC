import Foundation
import IOKit

@_silgen_name("IOAVServiceCreateWithService")
private func IOAVServiceCreateWithService(_ allocator: CFAllocator?, _ service: io_service_t) -> Unmanaged<CFTypeRef>?

@_silgen_name("IOAVServiceReadI2C")
private func IOAVServiceReadI2C(
    _ service: CFTypeRef,
    _ chipAddress: UInt32,
    _ offset: UInt32,
    _ outputBuffer: UnsafeMutablePointer<UInt8>,
    _ outputBufferSize: UInt32
) -> IOReturn

@_silgen_name("IOAVServiceWriteI2C")
private func IOAVServiceWriteI2C(
    _ service: CFTypeRef,
    _ chipAddress: UInt32,
    _ offset: UInt32,
    _ inputBuffer: UnsafeMutablePointer<UInt8>,
    _ inputBufferSize: UInt32
) -> IOReturn

public struct DDCDisplayDevice: Equatable, Sendable {
    public let key: String          // Stable key e.g. "ddc-unit-0" or registry entry ID
    public let unit: Int
    public let edidHexPrefix: String?
    public let supportsAudioVolume: Bool
    public let rawVolume: Int
    public let maxVolume: Int
    public let normalizedVolume: Double
    public let isMuted: Bool

    public init(
        key: String,
        unit: Int,
        edidHexPrefix: String?,
        supportsAudioVolume: Bool,
        rawVolume: Int,
        maxVolume: Int,
        normalizedVolume: Double,
        isMuted: Bool
    ) {
        self.key = key
        self.unit = unit
        self.edidHexPrefix = edidHexPrefix
        self.supportsAudioVolume = supportsAudioVolume
        self.rawVolume = rawVolume
        self.maxVolume = maxVolume
        self.normalizedVolume = normalizedVolume
        self.isMuted = isMuted
    }
}

public protocol DDCDisplayQuerying: Sendable {
    func discoverAllDisplays(probeAudio: Bool) -> [DDCDisplayDevice]
    func cachedDisplays() -> [DDCDisplayDevice]
}

public final class DDCDisplayManager: DDCDisplayQuerying, @unchecked Sendable {
    /// Converts a normalized 0.0–1.0 scalar volume into a clamped hardware DDC/CI VCP value in 0...max(maxVolume, 1).
    public static func rawVolume(from normalized: Double, maxVolume: Int) -> UInt16 {
        let clamped = min(max(normalized, 0.0), 1.0)
        let safeMax = max(maxVolume, 1)
        let scaled = Int(round(clamped * Double(safeMax)))
        return UInt16(min(max(scaled, 0), safeMax))
    }

    /// Converts a raw hardware DDC/CI volume reading into a clamped normalized 0.0–1.0 value.
    public static func normalizedVolume(from raw: Int, maxVolume: Int) -> Double {
        let safeMax = max(maxVolume, 1)
        let clampedRaw = min(max(raw, 0), safeMax)
        return min(max(Double(clampedRaw) / Double(safeMax), 0.0), 1.0)
    }

    /// Builds a 6-byte DDC/CI VCP write payload with big-endian 16-bit value and XOR checksum.
    public static func vcpWritePacket(vcp: UInt8, value: UInt16) -> [UInt8] {
        let hi = UInt8((value >> 8) & 0xFF)
        let lo = UInt8(value & 0xFF)
        var buf: [UInt8] = [0x84, 0x03, vcp, hi, lo, 0]
        buf[5] = 0x6E ^ 0x51 ^ buf[0] ^ buf[1] ^ buf[2] ^ buf[3] ^ buf[4]
        return buf
    }

    /// Decodes an 11-byte DDC/CI VCP Get Feature reply into big-endian current and maximum values.
    public static func parseVCPReply(_ reply: [UInt8], expectedVCP: UInt8) -> (current: UInt16, max: UInt16)? {
        guard reply.count >= 10, reply[2] == 0x02, reply[4] == expectedVCP else {
            return nil
        }
        let maxVal = (UInt16(reply[6]) << 8) | UInt16(reply[7])
        let curVal = (UInt16(reply[8]) << 8) | UInt16(reply[9])
        return (curVal, maxVal)
    }
    private enum VCP {
        static let audioVolume: UInt8 = 0x62
        static let audioMute: UInt8 = 0x8D
    }

    private final class DisplayChannel: @unchecked Sendable {
        let key: String
        let unit: Int
        let edidHexPrefix: String?
        let service: CFTypeRef
        var maxVolume: Int
        var pendingVolume: Double?
        var pendingMute: Bool?
        var writeScheduled = false

        init(key: String, unit: Int, edidHexPrefix: String?, service: CFTypeRef, maxVolume: Int) {
            self.key = key
            self.unit = unit
            self.edidHexPrefix = edidHexPrefix
            self.service = service
            self.maxVolume = maxVolume
        }
    }

    private let ddcQueue = DispatchQueue(label: "com.srilok.marc.ddc", qos: .userInteractive)
    private let stateLock = NSLock()
    private var channelsByKey: [String: DisplayChannel] = [:]
    private var cachedDevicesByKey: [String: DDCDisplayDevice] = [:]

    public init() {}

    public func cachedDisplays() -> [DDCDisplayDevice] {
        stateLock.withLock {
            cachedDevicesByKey.values.sorted { $0.unit < $1.unit }
        }
    }

    public func discoverAllDisplays(probeAudio: Bool = true) -> [DDCDisplayDevice] {
        if !probeAudio {
            let cached = cachedDisplays()
            if !cached.isEmpty {
                return cached
            }
        }
        return ddcQueue.sync {
            discoverLocked(probeAudio: probeAudio)
        }
    }

    public func discoverAllDisplaysAsync(probeAudio: Bool = true, completion: @escaping @Sendable ([DDCDisplayDevice]) -> Void) {
        ddcQueue.async {
            let list = self.discoverLocked(probeAudio: probeAudio)
            DispatchQueue.main.async {
                completion(list)
            }
        }
    }

    public func readState(forKey key: String) -> DDCDisplayDevice? {
        ddcQueue.sync {
            guard let ch = channelsByKey[key] ?? discoverAndGetChannelLocked(key: key) else {
                return nil
            }
            return readChannelStateLocked(ch)
        }
    }

    public func readStatesAsync(keys: [String], completion: @escaping @Sendable ([String: DDCDisplayDevice]) -> Void) {
        ddcQueue.async {
            var result: [String: DDCDisplayDevice] = [:]
            for k in keys {
                if let ch = self.channelsByKey[k] ?? self.discoverAndGetChannelLocked(key: k),
                   let state = self.readChannelStateLocked(ch) {
                    result[k] = state
                }
            }
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    public func scheduleVolume(forKey key: String, normalized: Double) {
        let clamped = min(max(normalized, 0.0), 1.0)
        stateLock.lock()
        updateCachedDeviceLocked(key: key, volume: clamped, muted: clamped > 0.001 ? false : nil)
        guard let ch = channelsByKey[key] else {
            stateLock.unlock()
            ddcQueue.async { [weak self] in
                guard let self, let refreshed = self.discoverAndGetChannelLocked(key: key) else { return }
                let raw = Self.rawVolume(from: clamped, maxVolume: refreshed.maxVolume)
                _ = self.writeVCPLocked(refreshed.service, vcp: VCP.audioVolume, value: raw)
            }
            return
        }
        ch.pendingVolume = clamped
        let shouldSchedule = !ch.writeScheduled
        if shouldSchedule {
            ch.writeScheduled = true
        }
        stateLock.unlock()

        if shouldSchedule {
            ddcQueue.async { [weak self] in
                self?.drainChannelWrites(ch)
            }
        }
    }

    public func scheduleMute(forKey key: String, muted: Bool) {
        stateLock.lock()
        updateCachedDeviceLocked(key: key, volume: nil, muted: muted)
        guard let ch = channelsByKey[key] else {
            stateLock.unlock()
            ddcQueue.async { [weak self] in
                guard let self, let refreshed = self.discoverAndGetChannelLocked(key: key) else { return }
                _ = self.writeVCPLocked(refreshed.service, vcp: VCP.audioMute, value: muted ? 1 : 2)
            }
            return
        }
        ch.pendingMute = muted
        let shouldSchedule = !ch.writeScheduled
        if shouldSchedule {
            ch.writeScheduled = true
        }
        stateLock.unlock()

        if shouldSchedule {
            ddcQueue.async { [weak self] in
                self?.drainChannelWrites(ch)
            }
        }
    }

    @discardableResult
    public func setVolumeSync(forKey key: String, normalized: Double) -> Bool {
        let clamped = min(max(normalized, 0.0), 1.0)
        return ddcQueue.sync {
            guard let ch = channelsByKey[key] ?? discoverAndGetChannelLocked(key: key) else {
                return false
            }
            if let vol = readVCPLocked(ch.service, vcp: VCP.audioVolume), vol.max > 0 {
                ch.maxVolume = Int(vol.max)
            }
            let raw = Self.rawVolume(from: clamped, maxVolume: ch.maxVolume)
            let ok = writeVCPLocked(ch.service, vcp: VCP.audioVolume, value: raw)
            if ok {
                stateLock.withLock {
                    updateCachedDeviceLocked(key: key, volume: clamped, muted: clamped > 0 ? false : nil)
                }
            }
            if ok && clamped > 0 {
                if let mute = readVCPLocked(ch.service, vcp: VCP.audioMute), mute.current == 1 {
                    usleep(25_000)
                    _ = writeVCPLocked(ch.service, vcp: VCP.audioMute, value: 2)
                }
            }
            return ok
        }
    }

    @discardableResult
    public func setMuteSync(forKey key: String, muted: Bool) -> Bool {
        ddcQueue.sync {
            guard let ch = channelsByKey[key] ?? discoverAndGetChannelLocked(key: key) else {
                return false
            }
            let ok = writeVCPLocked(ch.service, vcp: VCP.audioMute, value: muted ? 1 : 2)
            if ok {
                stateLock.withLock {
                    updateCachedDeviceLocked(key: key, volume: nil, muted: muted)
                }
            }
            return ok
        }
    }

    // MARK: - Internal DDC Operations (ddcQueue only)

    private func discoverAndGetChannelLocked(key: String) -> DisplayChannel? {
        _ = discoverLocked(probeAudio: true)
        return channelsByKey[key]
    }

    private func discoverLocked(probeAudio: Bool) -> [DDCDisplayDevice] {
        let matching = IOServiceMatching("DCPAVServiceProxy")
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == kIOReturnSuccess else {
            return []
        }
        defer { IOObjectRelease(iter) }

        var newChannels: [String: DisplayChannel] = [:]
        var devices: [DDCDisplayDevice] = []
        var index = 0

        var svc = IOIteratorNext(iter)
        while svc != 0 {
            defer {
                IOObjectRelease(svc)
                svc = IOIteratorNext(iter)
            }

            var propsRef: Unmanaged<CFMutableDictionary>?
            IORegistryEntryCreateCFProperties(svc, &propsRef, kCFAllocatorDefault, 0)
            let props = propsRef?.takeRetainedValue() as? [String: Any]
            let location = props?["Location"] as? String ?? ""
            guard location == "External" || location.isEmpty else { continue }

            let unit = (props?["Unit"] as? Int) ?? index
            index += 1

            var entryID: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(svc, &entryID)
            let key = "ddc-unit-\(unit)"
            let edidPrefix = extractEDIDPrefix(from: svc)

            guard let av = IOAVServiceCreateWithService(kCFAllocatorDefault, svc)?.takeRetainedValue() else {
                continue
            }

            if probeAudio, let vol = readVCPLocked(av, vcp: VCP.audioVolume) {
                let maxVal = max(Int(vol.max), 1)
                let ch = DisplayChannel(key: key, unit: unit, edidHexPrefix: edidPrefix, service: av, maxVolume: maxVal)
                newChannels[key] = ch
                usleep(20_000)
                let mute = readVCPLocked(av, vcp: VCP.audioMute)
                let isMuted = (mute?.current == 1)
                let norm = Self.normalizedVolume(from: Int(vol.current), maxVolume: maxVal)
                let dev = DDCDisplayDevice(
                    key: key,
                    unit: unit,
                    edidHexPrefix: edidPrefix,
                    supportsAudioVolume: true,
                    rawVolume: Int(vol.current),
                    maxVolume: maxVal,
                    normalizedVolume: norm,
                    isMuted: isMuted
                )
                devices.append(dev)
                stateLock.withLock {
                    cachedDevicesByKey[key] = dev
                }
            } else if let prev = stateLock.withLock({ cachedDevicesByKey[key] }), prev.supportsAudioVolume {
                let ch = DisplayChannel(key: key, unit: unit, edidHexPrefix: edidPrefix, service: av, maxVolume: prev.maxVolume)
                newChannels[key] = ch
                devices.append(prev)
            } else {
                devices.append(DDCDisplayDevice(
                    key: key,
                    unit: unit,
                    edidHexPrefix: edidPrefix,
                    supportsAudioVolume: false,
                    rawVolume: 0,
                    maxVolume: 100,
                    normalizedVolume: 0,
                    isMuted: false
                ))
            }
        }

        stateLock.lock()
        channelsByKey = newChannels
        stateLock.unlock()

        return devices
    }

    private func updateCachedDeviceLocked(key: String, volume: Double?, muted: Bool?) {
        guard let existing = cachedDevicesByKey[key] else { return }
        let nextVol = volume ?? existing.normalizedVolume
        let nextRaw = volume.map { Int(Self.rawVolume(from: $0, maxVolume: existing.maxVolume)) } ?? existing.rawVolume
        let nextMuted = muted ?? existing.isMuted
        cachedDevicesByKey[key] = DDCDisplayDevice(
            key: key,
            unit: existing.unit,
            edidHexPrefix: existing.edidHexPrefix,
            supportsAudioVolume: existing.supportsAudioVolume,
            rawVolume: nextRaw,
            maxVolume: existing.maxVolume,
            normalizedVolume: nextVol,
            isMuted: nextMuted
        )
    }

    private func readChannelStateLocked(_ ch: DisplayChannel) -> DDCDisplayDevice? {
        guard let vol = readVCPLocked(ch.service, vcp: VCP.audioVolume) else {
            return nil
        }
        let maxVal = max(Int(vol.max), 1)
        ch.maxVolume = maxVal
        usleep(20_000)
        let mute = readVCPLocked(ch.service, vcp: VCP.audioMute)
        let isMuted = (mute?.current == 1)
        let norm = Self.normalizedVolume(from: Int(vol.current), maxVolume: maxVal)
        return DDCDisplayDevice(
            key: ch.key,
            unit: ch.unit,
            edidHexPrefix: ch.edidHexPrefix,
            supportsAudioVolume: true,
            rawVolume: Int(vol.current),
            maxVolume: maxVal,
            normalizedVolume: norm,
            isMuted: isMuted
        )
    }

    private func drainChannelWrites(_ ch: DisplayChannel) {
        while true {
            stateLock.lock()
            let nextVol = ch.pendingVolume
            let nextMute = ch.pendingMute
            ch.pendingVolume = nil
            ch.pendingMute = nil
            if nextVol == nil && nextMute == nil {
                ch.writeScheduled = false
                stateLock.unlock()
                return
            }
            stateLock.unlock()

            if let muteTarget = nextMute, !muteTarget {
                // Unmute BEFORE writing volume so displays (e.g., BenQ) don't discard volume updates while muted
                _ = writeVCPLocked(ch.service, vcp: VCP.audioMute, value: 2)
                usleep(50_000)
                if let volTarget = nextVol {
                    let raw = Self.rawVolume(from: volTarget, maxVolume: ch.maxVolume)
                    _ = writeVCPLocked(ch.service, vcp: VCP.audioVolume, value: raw)
                    usleep(40_000)
                }
            } else {
                if let volTarget = nextVol {
                    let raw = Self.rawVolume(from: volTarget, maxVolume: ch.maxVolume)
                    _ = writeVCPLocked(ch.service, vcp: VCP.audioVolume, value: raw)
                    usleep(40_000)
                }
                if let muteTarget = nextMute {
                    _ = writeVCPLocked(ch.service, vcp: VCP.audioMute, value: muteTarget ? 1 : 2)
                    usleep(40_000)
                }
            }
        }
    }

    /// Walks up the IORegistry parents of DCPAVServiceProxy looking for EDID vendor/product bytes if exposed.
    private func extractEDIDPrefix(from service: io_service_t) -> String? {
        var current = service
        IOObjectRetain(current)
        for _ in 0..<5 {
            if let edidData = IORegistryEntryCreateCFProperty(current, "EDID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Data,
               edidData.count >= 12 {
                // EDID bytes 8..11: 2-byte big-endian manufacturer, 2-byte little-endian product
                let prefix = edidData[8..<12].map { String(format: "%02X", $0) }.joined()
                IOObjectRelease(current)
                return prefix
            }
            var parent: io_registry_entry_t = 0
            let kr = IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent)
            IOObjectRelease(current)
            if kr != kIOReturnSuccess || parent == 0 {
                break
            }
            current = parent
        }
        return nil
    }

    private func readVCPLocked(_ service: CFTypeRef, vcp: UInt8) -> (current: UInt16, max: UInt16)? {
        for attempt in 0..<2 {
            var buf: [UInt8] = [0x82, 0x01, vcp, 0]
            buf[3] = 0x6E ^ 0x51 ^ buf[0] ^ buf[1] ^ buf[2]
            guard IOAVServiceWriteI2C(service, 0x37, 0x51, &buf, UInt32(buf.count)) == kIOReturnSuccess else {
                if attempt == 0 { usleep(30_000) }
                continue
            }
            usleep(45_000)
            var reply = [UInt8](repeating: 0, count: 11)
            guard IOAVServiceReadI2C(service, 0x37, 0x51, &reply, UInt32(reply.count)) == kIOReturnSuccess else {
                if attempt == 0 { usleep(30_000) }
                continue
            }
            if let parsed = Self.parseVCPReply(reply, expectedVCP: vcp) {
                return parsed
            }
            if attempt == 0 { usleep(30_000) }
        }
        return nil
    }

    private func writeVCPLocked(_ service: CFTypeRef, vcp: UInt8, value: UInt16) -> Bool {
        var buf = Self.vcpWritePacket(vcp: vcp, value: value)
        for attempt in 0..<2 {
            if IOAVServiceWriteI2C(service, 0x37, 0x51, &buf, UInt32(buf.count)) == kIOReturnSuccess {
                return true
            }
            if attempt == 0 { usleep(30_000) }
        }
        return false
    }
}
