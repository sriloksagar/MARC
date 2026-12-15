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

public struct ExternalDisplayAudioState: Equatable, Sendable {
    public let connected: Bool
    public let displayName: String
    public let rawVolume: Int
    public let maxVolume: Int
    public let normalizedVolume: Double
    public let isMuted: Bool

    public static let disconnected = ExternalDisplayAudioState(
        connected: false,
        displayName: "BenQ MA270U",
        rawVolume: 0,
        maxVolume: 50,
        normalizedVolume: 0,
        isMuted: false
    )
}

public final class BenQDisplayController: @unchecked Sendable {
    private enum VCP {
        static let audioVolume: UInt8 = 0x62
        static let audioMute: UInt8 = 0x8D
    }

    private let ddcQueue = DispatchQueue(label: "com.srilok.marc.ddc", qos: .userInteractive)
    private let stateLock = NSLock()

    private var cachedService: CFTypeRef?
    private var cachedMaxVolume: Int = 50
    private var cachedDisplayName: String = "BenQ MA270U"

    // Coalescing state for smooth slider drags
    private var pendingNormalizedVolume: Double?
    private var pendingMuteState: Bool?
    private var writeScheduled = false

    public init() {}

    public func readState() -> ExternalDisplayAudioState {
        ddcQueue.sync {
            self.readStateLocked()
        }
    }

    public func readStateAsync(completion: @escaping @Sendable (ExternalDisplayAudioState) -> Void) {
        ddcQueue.async {
            let state = self.readStateLocked()
            DispatchQueue.main.async {
                completion(state)
            }
        }
    }

    /// Coalesced async write ideal for UI slider dragging.
    public func scheduleVolume(_ normalized: Double) {
        let clamped = min(max(normalized, 0.0), 1.0)
        stateLock.lock()
        pendingNormalizedVolume = clamped
        let shouldSchedule = !writeScheduled
        if shouldSchedule {
            writeScheduled = true
        }
        stateLock.unlock()

        if shouldSchedule {
            ddcQueue.async { [weak self] in
                self?.drainPendingWrites()
            }
        }
    }

    /// Coalesced async mute write for UI toggle.
    public func scheduleMute(_ muted: Bool) {
        stateLock.lock()
        pendingMuteState = muted
        let shouldSchedule = !writeScheduled
        if shouldSchedule {
            writeScheduled = true
        }
        stateLock.unlock()

        if shouldSchedule {
            ddcQueue.async { [weak self] in
                self?.drainPendingWrites()
            }
        }
    }

    /// Synchronous write for CLI / Shortcuts execution.
    @discardableResult
    public func setVolumeSync(_ normalized: Double) -> Bool {
        let clamped = min(max(normalized, 0.0), 1.0)
        return ddcQueue.sync {
            guard let service = ensureServiceLocked() else { return false }
            if let vol = readVCPLocked(service, vcp: VCP.audioVolume), vol.max > 0 {
                cachedMaxVolume = Int(vol.max)
            }
            let raw = UInt16(round(clamped * Double(cachedMaxVolume)))
            let ok = writeVCPLocked(service, vcp: VCP.audioVolume, value: raw)
            if ok && clamped > 0 {
                // Ensure monitor is unmuted if raising volume from mute
                if let mute = readVCPLocked(service, vcp: VCP.audioMute), mute.current == 1 {
                    usleep(25_000)
                    _ = writeVCPLocked(service, vcp: VCP.audioMute, value: 2)
                }
            }
            return ok
        }
    }

    @discardableResult
    public func setMuteSync(_ muted: Bool) -> Bool {
        ddcQueue.sync {
            guard let service = ensureServiceLocked() else { return false }
            // MCCS VCP 0x8D: 1 = Mute, 2 = Unmute
            return writeVCPLocked(service, vcp: VCP.audioMute, value: muted ? 1 : 2)
        }
    }

    public func invalidateCache() {
        ddcQueue.async {
            self.cachedService = nil
        }
    }

    // MARK: - Internal DDC Operations (ddcQueue only)

    private func drainPendingWrites() {
        while true {
            stateLock.lock()
            let nextVol = pendingNormalizedVolume
            let nextMute = pendingMuteState
            pendingNormalizedVolume = nil
            pendingMuteState = nil
            if nextVol == nil && nextMute == nil {
                writeScheduled = false
                stateLock.unlock()
                return
            }
            stateLock.unlock()

            guard let service = ensureServiceLocked() else { continue }

            if let volTarget = nextVol {
                let raw = UInt16(round(volTarget * Double(cachedMaxVolume)))
                _ = writeVCPLocked(service, vcp: VCP.audioVolume, value: raw)
                usleep(35_000)
            }
            if let muteTarget = nextMute {
                _ = writeVCPLocked(service, vcp: VCP.audioMute, value: muteTarget ? 1 : 2)
                usleep(35_000)
            }
        }
    }

    private func readStateLocked() -> ExternalDisplayAudioState {
        guard let service = ensureServiceLocked() else {
            return .disconnected
        }
        guard let vol = readVCPLocked(service, vcp: VCP.audioVolume) else {
            // Re-discover once in case display slept or reconnected
            cachedService = nil
            guard let fresh = ensureServiceLocked(),
                  let freshVol = readVCPLocked(fresh, vcp: VCP.audioVolume) else {
                return .disconnected
            }
            return buildState(service: fresh, vol: freshVol)
        }
        return buildState(service: service, vol: vol)
    }

    private func buildState(service: CFTypeRef, vol: (current: UInt16, max: UInt16)) -> ExternalDisplayAudioState {
        let maxVal = max(Int(vol.max), 1)
        cachedMaxVolume = maxVal
        let normalized = min(max(Double(vol.current) / Double(maxVal), 0.0), 1.0)
        usleep(20_000)
        let mute = readVCPLocked(service, vcp: VCP.audioMute)
        let isMuted = (mute?.current == 1)
        return ExternalDisplayAudioState(
            connected: true,
            displayName: cachedDisplayName,
            rawVolume: Int(vol.current),
            maxVolume: maxVal,
            normalizedVolume: normalized,
            isMuted: isMuted
        )
    }

    private func ensureServiceLocked() -> CFTypeRef? {
        if let existing = cachedService {
            return existing
        }

        let matching = IOServiceMatching("DCPAVServiceProxy")
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == kIOReturnSuccess else {
            return nil
        }
        defer { IOObjectRelease(iter) }

        var fallbackService: CFTypeRef?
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

            guard location == "External" || location.isEmpty else {
                continue
            }
            guard let av = IOAVServiceCreateWithService(kCFAllocatorDefault, svc)?.takeRetainedValue() else {
                continue
            }
            if let vol = readVCPLocked(av, vcp: VCP.audioVolume) {
                cachedMaxVolume = max(Int(vol.max), 1)
                cachedService = av
                return av
            }
            if fallbackService == nil {
                fallbackService = av
            }
        }

        cachedService = fallbackService
        return fallbackService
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
            if reply[2] == 0x02 && reply[4] == vcp {
                let maxVal = (UInt16(reply[6]) << 8) | UInt16(reply[7])
                let curVal = (UInt16(reply[8]) << 8) | UInt16(reply[9])
                return (curVal, maxVal)
            }
            if attempt == 0 { usleep(30_000) }
        }
        return nil
    }

    private func writeVCPLocked(_ service: CFTypeRef, vcp: UInt8, value: UInt16) -> Bool {
        let hi = UInt8((value >> 8) & 0xFF)
        let lo = UInt8(value & 0xFF)
        var buf: [UInt8] = [0x84, 0x03, vcp, hi, lo, 0]
        buf[5] = 0x6E ^ 0x51 ^ buf[0] ^ buf[1] ^ buf[2] ^ buf[3] ^ buf[4]
        for attempt in 0..<2 {
            if IOAVServiceWriteI2C(service, 0x37, 0x51, &buf, UInt32(buf.count)) == kIOReturnSuccess {
                return true
            }
            if attempt == 0 { usleep(30_000) }
        }
        return false
    }
}
