import Foundation
import Darwin
import CoreAudio
import AudioToolbox
import os.lock

/// Real-time 2x2 stereo routing + gain + delay entry for one physical output endpoint.
public struct SpatialEndpointRoute: Equatable, Sendable {
    public let endpointID: String
    public let endpointName: String
    public let coreAudioID: AudioDeviceID
    public let lToL: Float
    public let rToL: Float
    public let lToR: Float
    public let rToR: Float
    public let softwareGain: Float
    public let isMuted: Bool
    public let estimatedLatencyMs: Double
    public let delaySamples: Int

    public init(
        endpointID: String,
        endpointName: String,
        coreAudioID: AudioDeviceID,
        lToL: Float,
        rToL: Float,
        lToR: Float,
        rToR: Float,
        softwareGain: Float,
        isMuted: Bool,
        estimatedLatencyMs: Double,
        delaySamples: Int
    ) {
        self.endpointID = endpointID
        self.endpointName = endpointName
        self.coreAudioID = coreAudioID
        self.lToL = lToL
        self.rToL = rToL
        self.lToR = lToR
        self.rToR = rToR
        self.softwareGain = softwareGain
        self.isMuted = isMuted
        self.estimatedLatencyMs = estimatedLatencyMs
        self.delaySamples = delaySamples
    }
}

/// Computes per-device L/R channel routing matrices and delay sync offsets from Spatial placements.
public enum SpatialMatrixCalculator {
    public static let sampleRateHz: Double = 48000.0
    public static let maxDelaySamples: Int = 48000 // up to 1.0s delay alignment

    public static func computeRoutes(
        endpoints: [AudioEndpoint],
        config: SharedVolumeConfig,
        coreAudio: CoreAudioController
    ) -> [SpatialEndpointRoute] {
        let active = endpoints.filter { $0.isIncluded && $0.coreAudioID != 0 }
        guard !active.isEmpty else { return [] }

        let placements: [String: SpatialPlacement] = Dictionary(
            uniqueKeysWithValues: active.map { ($0.id, config.spatialPlacements[$0.id] ?? .default) }
        )

        let hasLeft = active.contains { placements[$0.id]?.direction == .left }
        let hasRight = active.contains { placements[$0.id]?.direction == .right }

        struct ProvisionalRoute {
            let ep: AudioEndpoint
            let lToL: Float
            let rToL: Float
            let lToR: Float
            let rToR: Float
            let softwareGain: Float
            let totalLatencyMs: Double
        }

        let provisional: [ProvisionalRoute] = active.map { ep in
            let p = placements[ep.id] ?? .default
            let matrix: (Float, Float, Float, Float)

            switch p.direction {
            case .left:
                if hasRight {
                    // Dedicated Left monitor/speaker in dual-side or L+C+R layout
                    matrix = (1.0, 0.0, 1.0, 0.0)
                } else {
                    // Single Left speaker + Center speaker: feed strong Left + subtle Right fill
                    matrix = (1.0, 0.22, 1.0, 0.22)
                }
            case .right:
                if hasLeft {
                    // Dedicated Right monitor/speaker in dual-side or L+C+R layout
                    matrix = (0.0, 1.0, 0.0, 1.0)
                } else {
                    // Single Right speaker + Center speaker: feed strong Right + subtle Left fill
                    matrix = (0.22, 1.0, 0.22, 1.0)
                }
            case .center, .up, .down:
                if hasLeft && hasRight {
                    // Center fill between dedicated Left and Right monitors
                    if config.balanceMode == .voice {
                        matrix = (0.707, 0.707, 0.707, 0.707)
                    } else {
                        matrix = (0.65, 0.35, 0.35, 0.65)
                    }
                } else if hasLeft {
                    // Compensate opposite when only a Left side speaker is placed
                    matrix = (0.20, 0.10, 0.10, 1.0)
                } else if hasRight {
                    // Compensate opposite when only a Right side speaker is placed
                    matrix = (1.0, 0.10, 0.10, 0.20)
                } else {
                    // All speakers centered: transparent stereo L->L, R->R
                    matrix = (1.0, 0.0, 0.0, 1.0)
                }
            }

            // Use hardware volume when device supports CoreAudio or DDC; fall back to software DSP gain when unsupported
            let swGain: Float
            if ep.isMuted {
                swGain = 0.0
            } else if ep.controlKind == .unsupported {
                swGain = Float(min(max(ep.volume, 0.0), 1.0))
            } else {
                swGain = 1.0
            }

            var baseLatencyMs = coreAudio.outputLatencyMs(deviceID: ep.coreAudioID)
            if ep.role == .bluetoothSpeaker && baseLatencyMs < 40.0 {
                // Bluetooth A2DP buffering is typically ~150ms even when CoreAudio reports minimal local latency
                baseLatencyMs = 150.0
            }
            let userTrimMs = config.customDelayMs[ep.id] ?? 0.0
            let totalLatencyMs = max(0.0, baseLatencyMs + userTrimMs)

            return ProvisionalRoute(
                ep: ep,
                lToL: matrix.0,
                rToL: matrix.1,
                lToR: matrix.2,
                rToR: matrix.3,
                softwareGain: swGain,
                totalLatencyMs: totalLatencyMs
            )
        }

        let maxLatencyMs = provisional.map(\.totalLatencyMs).max() ?? 0.0
        return provisional.map { item in
            let extraDelayMs = max(0.0, maxLatencyMs - item.totalLatencyMs)
            let delaySamples = min(max(Int(round(extraDelayMs * (sampleRateHz / 1000.0))), 0), maxDelaySamples)
            return SpatialEndpointRoute(
                endpointID: item.ep.id,
                endpointName: item.ep.name,
                coreAudioID: item.ep.coreAudioID,
                lToL: item.lToL,
                rToL: item.rToL,
                lToR: item.lToR,
                rToR: item.rToR,
                softwareGain: item.softwareGain,
                isMuted: item.ep.isMuted,
                estimatedLatencyMs: item.totalLatencyMs,
                delaySamples: delaySamples
            )
        }
    }

    /// Returns true only when active speakers require real-time virtual DSP
    /// (L/R crossfeed/panning, Bluetooth/custom delay alignment, >12ms latency spread, or software volume).
    /// When false, native CoreAudio Multi-Output gives bit-exact routing with zero loopback input stream.
    public static func requiresDSP(
        endpoints: [AudioEndpoint],
        config: SharedVolumeConfig,
        coreAudio: CoreAudioController
    ) -> Bool {
        let active = endpoints.filter { $0.isIncluded && $0.coreAudioID != 0 }
        guard !active.isEmpty else { return false }

        let routes = computeRoutes(endpoints: active, config: config, coreAudio: coreAudio)
        if routes.contains(where: { r in
            abs(r.lToL - 1.0) > 0.001 || abs(r.rToL) > 0.001 ||
            abs(r.lToR) > 0.001 || abs(r.rToR - 1.0) > 0.001
        }) {
            return true
        }
        if active.contains(where: { ep in
            ep.controlKind == .unsupported ||
            ep.role == .bluetoothSpeaker ||
            abs(config.customDelayMs[ep.id] ?? 0.0) > 0.5
        }) {
            return true
        }
        if let maxL = routes.map(\.estimatedLatencyMs).max(),
           let minL = routes.map(\.estimatedLatencyMs).min(),
           (maxL - minL) > 12.0 {
            return true
        }
        return false
    }
}

/// Lock-minimal interleaved stereo Float32 ring buffer written by the virtual driver input unit
/// and read concurrently at per-device delay offsets by each physical output AUHAL unit.
final class SpatialRingBuffer: @unchecked Sendable {
    static let capacityFrames = 131072 // ~2.73s at 48 kHz (power of 2)
    static let capacityMask = capacityFrames - 1

    private let buffer: UnsafeMutablePointer<Float>
    private var cursorLock = os_unfair_lock()
    private var _writeHead: Int64 = 0

    init() {
        buffer = UnsafeMutablePointer<Float>.allocate(capacity: Self.capacityFrames * 2)
        buffer.initialize(repeating: 0, count: Self.capacityFrames * 2)
    }

    deinit {
        buffer.deinitialize(count: Self.capacityFrames * 2)
        buffer.deallocate()
    }

    func reset() {
        os_unfair_lock_lock(&cursorLock)
        buffer.initialize(repeating: 0, count: Self.capacityFrames * 2)
        _writeHead = 0
        os_unfair_lock_unlock(&cursorLock)
    }

    func writeInterleaved(_ src: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        os_unfair_lock_lock(&cursorLock)
        let startHead = _writeHead
        os_unfair_lock_unlock(&cursorLock)

        for i in 0..<frameCount {
            let slot = Int((startHead + Int64(i)) & Int64(Self.capacityMask)) * 2
            buffer[slot]     = src[i * 2]
            buffer[slot + 1] = src[i * 2 + 1]
        }

        os_unfair_lock_lock(&cursorLock)
        _writeHead = startHead + Int64(frameCount)
        os_unfair_lock_unlock(&cursorLock)
    }

    func currentWriteHead() -> Int64 {
        os_unfair_lock_lock(&cursorLock)
        let head = _writeHead
        os_unfair_lock_unlock(&cursorLock)
        return head
    }

    func readInterleaved(
        startingAt startSample: Int64,
        frameCount: Int,
        into dst: UnsafeMutablePointer<Float>,
        lToL: Float,
        rToL: Float,
        lToR: Float,
        rToR: Float,
        gain: Float
    ) {
        if gain <= 0.0001 {
            memset(dst, 0, frameCount * 2 * MemoryLayout<Float>.size)
            return
        }
        for i in 0..<frameCount {
            let slot = Int((startSample + Int64(i)) & Int64(Self.capacityMask)) * 2
            let inL = buffer[slot]
            let inR = buffer[slot + 1]
            let rawL = (inL * lToL + inR * rToL) * gain
            let rawR = (inL * lToR + inR * rToR) * gain
            // Soft safety clamp to prevent clipping on center sum
            dst[i * 2]     = rawL > 1.0 || rawL < -1.0 ? tanhf(rawL) : rawL
            dst[i * 2 + 1] = rawR > 1.0 || rawR < -1.0 ? tanhf(rawR) : rawR
        }
    }
}

private final class InputUnitContext {
    weak var ring: SpatialRingBuffer?
    var unit: AudioUnit?
    var scratch: UnsafeMutablePointer<Float>
    var scratchFrames: Int = 4096
    private var signalLock = os_unfair_lock()
    private var lastSignalMachTime: UInt64

    init(ring: SpatialRingBuffer) {
        self.ring = ring
        self.scratch = UnsafeMutablePointer<Float>.allocate(capacity: 4096 * 2)
        self.scratch.initialize(repeating: 0, count: 4096 * 2)
        self.lastSignalMachTime = mach_absolute_time()
    }

    deinit {
        scratch.deinitialize(count: scratchFrames * 2)
        scratch.deallocate()
    }

    func markSignal() {
        os_unfair_lock_lock(&signalLock)
        lastSignalMachTime = mach_absolute_time()
        os_unfair_lock_unlock(&signalLock)
    }

    func lastSignalTime() -> UInt64 {
        os_unfair_lock_lock(&signalLock)
        let t = lastSignalMachTime
        os_unfair_lock_unlock(&signalLock)
        return t
    }
}

private final class OutputUnitContext {
    weak var ring: SpatialRingBuffer?
    let endpointID: String
    var lock = os_unfair_lock()
    var route: SpatialEndpointRoute
    var readCursor: Int64 = -1

    init(ring: SpatialRingBuffer, route: SpatialEndpointRoute) {
        self.ring = ring
        self.endpointID = route.endpointID
        self.route = route
    }

    func updateRoute(_ next: SpatialEndpointRoute) {
        os_unfair_lock_lock(&lock)
        self.route = next
        os_unfair_lock_unlock(&lock)
    }

    func snapshotRoute() -> SpatialEndpointRoute {
        os_unfair_lock_lock(&lock)
        let r = self.route
        os_unfair_lock_unlock(&lock)
        return r
    }
}

private let spatialInputRenderProc: AURenderCallback = { inRefCon, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, _ in
    let ctx = Unmanaged<InputUnitContext>.fromOpaque(inRefCon).takeUnretainedValue()
    guard let unit = ctx.unit, let ring = ctx.ring else { return noErr }
    let frames = Int(inNumberFrames)
    if frames > ctx.scratchFrames {
        return noErr
    }

    var abl = AudioBufferList(
        mNumberBuffers: 1,
        mBuffers: AudioBuffer(
            mNumberChannels: 2,
            mDataByteSize: UInt32(frames * 2 * MemoryLayout<Float>.size),
            mData: UnsafeMutableRawPointer(ctx.scratch)
        )
    )
    let status = AudioUnitRender(unit, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, &abl)
    if status == noErr {
        let count = frames * 2
        var hasAudio = false
        for i in 0..<count {
            let v = ctx.scratch[i]
            if v > 1e-5 || v < -1e-5 {
                hasAudio = true
                break
            }
        }
        if hasAudio {
            ctx.markSignal()
        }
        ring.writeInterleaved(ctx.scratch, frameCount: frames)
    }
    return noErr
}

private let spatialOutputRenderProc: AURenderCallback = { inRefCon, _, _, _, inNumberFrames, ioData in
    guard let ioData else { return noErr }
    let ctx = Unmanaged<OutputUnitContext>.fromOpaque(inRefCon).takeUnretainedValue()
    let abl = UnsafeMutableAudioBufferListPointer(ioData)
    guard let firstBuf = abl.first, let rawDst = firstBuf.mData else { return noErr }
    let dst = rawDst.assumingMemoryBound(to: Float.self)
    let frames = Int(inNumberFrames)

    guard let ring = ctx.ring else {
        memset(dst, 0, frames * 2 * MemoryLayout<Float>.size)
        return noErr
    }

    let route = ctx.snapshotRoute()
    let writeHead = ring.currentWriteHead()
    let baseLeadFrames: Int64 = 2048 // ~42.7ms headroom so 44.1kHz Bluetooth A2DP SRC bursts never underrun
    let desiredRead = writeHead - baseLeadFrames - Int64(route.delaySamples)

    if ctx.readCursor < 0 || abs(ctx.readCursor - desiredRead) > 6144 {
        ctx.readCursor = desiredRead
    }
    // Never read ahead of the ring buffer's written head
    if ctx.readCursor + Int64(frames) > writeHead {
        memset(dst, 0, frames * 2 * MemoryLayout<Float>.size)
        ctx.readCursor = writeHead - baseLeadFrames - Int64(route.delaySamples)
        return noErr
    }

    ring.readInterleaved(
        startingAt: ctx.readCursor,
        frameCount: frames,
        into: dst,
        lToL: route.lToL,
        rToL: route.rToL,
        lToR: route.lToR,
        rToR: route.rToR,
        gain: route.isMuted ? 0.0 : route.softwareGain
    )
    ctx.readCursor += Int64(frames)
    return noErr
}

/// Real-time CoreAudio AUHAL engine bridging `MARC Spatial Audio` input to per-speaker DSP output streams.
public final class SpatialDSPRouter: @unchecked Sendable {
    public private(set) var isRunning: Bool = false
    public private(set) var isStandby: Bool = false
    public private(set) var activeRoutes: [SpatialEndpointRoute] = []
    public var onRunningStateChanged: (@Sendable () -> Void)?

    // `opLock` serializes lifecycle transitions (`configureAndStart`, `stop`, standby/wake) without ever being acquired inside CoreAudio listener callbacks.
    // `lock` guards only in-memory Swift state for microseconds and is NEVER held across CoreAudio HAL/AudioUnit API calls.
    private let opLock = NSLock()
    private let lock = NSLock()
    private let ringBuffer = SpatialRingBuffer()
    private var virtualInputID: AudioDeviceID = 0
    private var inputUnit: AudioUnit?
    private var inputContext: InputUnitContext?
    private var outputUnits: [(unit: AudioUnit, context: OutputUnitContext)] = []

    // Standby-on-silence support (prevents keeping macOS mic/input indicator lit during silence)
    private var configuredVirtualID: AudioDeviceID = 0
    private var configuredRoutes: [SpatialEndpointRoute] = []
    private var idleTimer: DispatchSourceTimer?
    private var wakeListenerBlock: AudioObjectPropertyListenerBlock?
    private var wakeListenerDeviceID: AudioDeviceID = 0
    private var standbyEnteredMachTime: UInt64 = 0
    private let listenerQueue = DispatchQueue(label: "com.srilok.marc.dsp.listener", qos: .userInteractive)
    private let wakeQueue = DispatchQueue(label: "com.srilok.marc.dsp.standby", qos: .userInteractive)
    private static let idleTimeoutSeconds: Double = 1.8
    private static let timebaseNumerDenom: (UInt32, UInt32) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (info.numer, max(info.denom, 1))
    }()

    public init() {}

    deinit {
        stop()
    }

    @discardableResult
    public func configureAndStart(virtualDeviceID: AudioDeviceID, routes: [SpatialEndpointRoute]) -> Bool {
        guard !routes.isEmpty else {
            stop()
            return false
        }

        // Fast lock-free matrix update if physical topology didn't change
        lock.lock()
        let existingIDs = outputUnits.map { $0.context.route.coreAudioID }
        let newIDs = routes.map { $0.coreAudioID }
        if isRunning && virtualInputID == virtualDeviceID && existingIDs == newIDs {
            for (idx, r) in routes.enumerated() {
                outputUnits[idx].context.updateRoute(r)
            }
            activeRoutes = routes
            configuredRoutes = routes
            lock.unlock()
            return true
        }
        let configuredIDs = configuredRoutes.map { $0.coreAudioID }
        if isStandby && configuredVirtualID == virtualDeviceID && configuredIDs == newIDs {
            configuredRoutes = routes
            activeRoutes = routes
            lock.unlock()
            return true
        }
        lock.unlock()

        opLock.lock()
        // Re-check under opLock in case a wake/standby happened concurrently
        lock.lock()
        let recheckExistingIDs = outputUnits.map { $0.context.route.coreAudioID }
        if isRunning && virtualInputID == virtualDeviceID && recheckExistingIDs == newIDs {
            for (idx, r) in routes.enumerated() {
                outputUnits[idx].context.updateRoute(r)
            }
            activeRoutes = routes
            configuredRoutes = routes
            lock.unlock()
            opLock.unlock()
            return true
        }
        lock.unlock()

        removeWakeListenersAndTimer()
        tearDownAudioUnits()

        lock.lock()
        configuredVirtualID = virtualDeviceID
        configuredRoutes = routes
        lock.unlock()

        // If HAL driver supports standby-wake and no app is currently playing audio,
        // enter Standby directly without opening AUHAL input (keeps macOS mic indicator OFF during Manual tile drags).
        let canAutoStandby = SpatialDriverInstaller.installedDriverVersion >= 2
        let startedOrStandby: Bool
        if canAutoStandby && !isDriverPlaybackActive(deviceID: virtualDeviceID) {
            lock.lock()
            standbyEnteredMachTime = mach_absolute_time()
            activeRoutes = routes
            isRunning = false
            isStandby = true
            lock.unlock()
            installWakeListenersAndTimer(virtualDeviceID: virtualDeviceID)
            startedOrStandby = true
        } else {
            let started = startAudioUnits(virtualDeviceID: virtualDeviceID, routes: routes)
            if started {
                installWakeListenersAndTimer(virtualDeviceID: virtualDeviceID)
            } else {
                lock.lock()
                configuredVirtualID = 0
                configuredRoutes = []
                lock.unlock()
            }
            startedOrStandby = started
        }
        let callback = onRunningStateChanged
        opLock.unlock()
        callback?()
        return startedOrStandby
    }

    public func stop() {
        opLock.lock()
        removeWakeListenersAndTimer()
        tearDownAudioUnits()
        lock.lock()
        configuredVirtualID = 0
        configuredRoutes = []
        activeRoutes = []
        isStandby = false
        let callback = onRunningStateChanged
        lock.unlock()
        opLock.unlock()
        callback?()
    }

    private func startAudioUnits(virtualDeviceID: AudioDeviceID, routes: [SpatialEndpointRoute]) -> Bool {
        ringBuffer.reset()

        guard let (inUnit, inCtx) = createInputUnit(deviceID: virtualDeviceID) else {
            return false
        }

        var createdOutputs: [(unit: AudioUnit, context: OutputUnitContext)] = []
        for route in routes {
            if let pair = createOutputUnit(for: route) {
                createdOutputs.append(pair)
            }
        }

        guard !createdOutputs.isEmpty else {
            AudioComponentInstanceDispose(inUnit)
            return false
        }

        AudioOutputUnitStart(inUnit)
        for pair in createdOutputs {
            AudioOutputUnitStart(pair.unit)
        }

        lock.lock()
        inputUnit = inUnit
        inputContext = inCtx
        outputUnits = createdOutputs
        virtualInputID = virtualDeviceID
        activeRoutes = routes
        isRunning = true
        isStandby = false
        lock.unlock()
        return true
    }

    private func tearDownAudioUnits() {
        lock.lock()
        let inUnit = inputUnit
        let outs = outputUnits
        inputUnit = nil
        inputContext = nil
        outputUnits.removeAll()
        virtualInputID = 0
        isRunning = false
        lock.unlock()

        // Dispose CoreAudio units strictly outside any lock to avoid AB-BA deadlocks with HAL threads
        if let inUnit {
            AudioOutputUnitStop(inUnit)
            AudioUnitUninitialize(inUnit)
            AudioComponentInstanceDispose(inUnit)
        }
        for pair in outs {
            AudioOutputUnitStop(pair.unit)
            AudioUnitUninitialize(pair.unit)
            AudioComponentInstanceDispose(pair.unit)
        }
    }

    private func installWakeListenersAndTimer(virtualDeviceID: AudioDeviceID) {
        removeWakeListenersAndTimer()

        // Only auto-standby when the installed HAL driver supports v2+ wake notifications
        guard SpatialDriverInstaller.installedDriverVersion >= 2 else { return }

        // Dispatch asynchronously so CoreAudio HAL property barriers never block on opLock/lock
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.wakeQueue.async {
                self?.handleDriverWakeNotification()
            }
        }

        var runningSomewhereAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var runningAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunning,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(virtualDeviceID, &runningSomewhereAddr, listenerQueue, listener)
        AudioObjectAddPropertyListenerBlock(virtualDeviceID, &runningAddr, listenerQueue, listener)

        let timer = DispatchSource.makeTimerSource(queue: wakeQueue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            self?.checkSilenceForStandby()
        }
        timer.resume()

        lock.lock()
        wakeListenerBlock = listener
        wakeListenerDeviceID = virtualDeviceID
        idleTimer = timer
        lock.unlock()
    }

    private func removeWakeListenersAndTimer() {
        lock.lock()
        let timer = idleTimer
        let block = wakeListenerBlock
        let devID = wakeListenerDeviceID
        idleTimer = nil
        wakeListenerBlock = nil
        wakeListenerDeviceID = 0
        lock.unlock()

        timer?.cancel()
        if let block, devID != 0 {
            var runningSomewhereAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var runningAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunning,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(devID, &runningSomewhereAddr, listenerQueue, block)
            AudioObjectRemovePropertyListenerBlock(devID, &runningAddr, listenerQueue, block)
        }
    }

    private func checkSilenceForStandby() {
        opLock.lock()
        lock.lock()
        let shouldStandby: Bool
        if isRunning, !isStandby, let ctx = inputContext,
           SpatialDriverInstaller.installedDriverVersion >= 2 {
            let nowTicks = mach_absolute_time()
            let lastTicks = ctx.lastSignalTime()
            let deltaTicks = nowTicks >= lastTicks ? (nowTicks - lastTicks) : 0
            let elapsedSec = Double(deltaTicks) * Double(Self.timebaseNumerDenom.0) / Double(Self.timebaseNumerDenom.1) / 1_000_000_000.0
            shouldStandby = elapsedSec >= Self.idleTimeoutSeconds
        } else {
            shouldStandby = false
        }
        lock.unlock()

        guard shouldStandby else {
            opLock.unlock()
            return
        }

        // Stop AUHAL input/output units during silence so macOS mic indicator turns OFF
        lock.lock()
        standbyEnteredMachTime = mach_absolute_time()
        lock.unlock()
        tearDownAudioUnits()
        lock.lock()
        if configuredVirtualID != 0 {
            standbyEnteredMachTime = mach_absolute_time()
            isStandby = true
        }
        let callback = onRunningStateChanged
        lock.unlock()
        opLock.unlock()
        callback?()
    }

    private func handleDriverWakeNotification() {
        opLock.lock()
        lock.lock()
        let canWake = isStandby && configuredVirtualID != 0 && !configuredRoutes.isEmpty
        let devID = configuredVirtualID
        let routes = configuredRoutes
        let enteredTicks = standbyEnteredMachTime
        lock.unlock()

        guard canWake else {
            opLock.unlock()
            return
        }

        // Ignore StopIO echoes right as we entered standby, and never wake unless real playback is active
        let nowTicks = mach_absolute_time()
        let deltaTicks = nowTicks >= enteredTicks ? (nowTicks - enteredTicks) : 0
        let elapsedSinceStandby = Double(deltaTicks) * Double(Self.timebaseNumerDenom.0) / Double(Self.timebaseNumerDenom.1) / 1_000_000_000.0
        guard elapsedSinceStandby >= 0.25, isDriverPlaybackActive(deviceID: devID) else {
            opLock.unlock()
            return
        }

        let started = startAudioUnits(virtualDeviceID: devID, routes: routes)
        let callback = onRunningStateChanged
        opLock.unlock()
        if started {
            callback?()
        }
    }

    private func isDriverPlaybackActive(deviceID: AudioDeviceID) -> Bool {
        // kAudioDevicePropertyDeviceIsRunningSomewhere ('gone') reports 1 whenever ANY external app
        // is playing IO on MARC Spatial Audio (whereas kAudioDevicePropertyDeviceIsRunning is per-process).
        var somewhereAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var runningSomewhere: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectGetPropertyData(deviceID, &somewhereAddr, 0, nil, &size, &runningSomewhere) == noErr {
            return runningSomewhere != 0
        }
        return false
    }

    private static func stereoCanonicalASBD() -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: SpatialMatrixCalculator.sampleRateHz,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }

    private func createAUHAL() -> AudioUnit? {
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else { return nil }
        var unit: AudioUnit?
        guard AudioComponentInstanceNew(comp, &unit) == noErr else { return nil }
        return unit
    }

    private func createInputUnit(deviceID: AudioDeviceID) -> (AudioUnit, InputUnitContext)? {
        guard let unit = createAUHAL() else { return nil }

        var enableIO: UInt32 = 1
        var disableIO: UInt32 = 0
        var dev = deviceID
        var asbd = Self.stereoCanonicalASBD()

        guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enableIO, 4) == noErr,
              AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disableIO, 4) == noErr,
              AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, 4) == noErr,
              AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &asbd, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)) == noErr else {
            AudioComponentInstanceDispose(unit)
            return nil
        }
        var maxFrames: UInt32 = 4096
        AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, 4)

        let ctx = InputUnitContext(ring: ringBuffer)
        ctx.unit = unit
        var cb = AURenderCallbackStruct(
            inputProc: spatialInputRenderProc,
            inputProcRefCon: Unmanaged.passUnretained(ctx).toOpaque()
        )
        guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size)) == noErr,
              AudioUnitInitialize(unit) == noErr else {
            AudioComponentInstanceDispose(unit)
            return nil
        }
        return (unit, ctx)
    }

    private func createOutputUnit(for route: SpatialEndpointRoute) -> (unit: AudioUnit, context: OutputUnitContext)? {
        guard let unit = createAUHAL() else { return nil }

        var dev = route.coreAudioID
        var asbd = Self.stereoCanonicalASBD()
        guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, 4) == noErr,
              AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &asbd, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)) == noErr else {
            AudioComponentInstanceDispose(unit)
            return nil
        }
        var maxFrames: UInt32 = 4096
        AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, 4)

        let ctx = OutputUnitContext(ring: ringBuffer, route: route)
        var cb = AURenderCallbackStruct(
            inputProc: spatialOutputRenderProc,
            inputProcRefCon: Unmanaged.passUnretained(ctx).toOpaque()
        )
        guard AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size)) == noErr,
              AudioUnitInitialize(unit) == noErr else {
            AudioComponentInstanceDispose(unit)
            return nil
        }
        return (unit, ctx)
    }
}
