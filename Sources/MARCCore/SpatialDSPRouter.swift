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

    init(ring: SpatialRingBuffer) {
        self.ring = ring
        self.scratch = UnsafeMutablePointer<Float>.allocate(capacity: 4096 * 2)
        self.scratch.initialize(repeating: 0, count: 4096 * 2)
    }

    deinit {
        scratch.deinitialize(count: scratchFrames * 2)
        scratch.deallocate()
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
    let baseLeadFrames: Int64 = 512 // ~10.7ms steady jitter margin
    let desiredRead = writeHead - baseLeadFrames - Int64(route.delaySamples)

    if ctx.readCursor < 0 || abs(ctx.readCursor - desiredRead) > 2048 {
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
    public private(set) var activeRoutes: [SpatialEndpointRoute] = []

    private let lock = NSLock()
    private let ringBuffer = SpatialRingBuffer()
    private var virtualInputID: AudioDeviceID = 0
    private var inputUnit: AudioUnit?
    private var inputContext: InputUnitContext?
    private var outputUnits: [(unit: AudioUnit, context: OutputUnitContext)] = []

    public init() {}

    deinit {
        stop()
    }

    @discardableResult
    public func configureAndStart(virtualDeviceID: AudioDeviceID, routes: [SpatialEndpointRoute]) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard !routes.isEmpty else {
            stopLocked()
            return false
        }

        // Fast lock-free matrix update if physical topology didn't change
        let existingIDs = outputUnits.map { $0.context.route.coreAudioID }
        let newIDs = routes.map { $0.coreAudioID }
        if isRunning && virtualInputID == virtualDeviceID && existingIDs == newIDs {
            for (idx, r) in routes.enumerated() {
                outputUnits[idx].context.updateRoute(r)
            }
            activeRoutes = routes
            return true
        }

        stopLocked()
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

        inputUnit = inUnit
        inputContext = inCtx
        outputUnits = createdOutputs
        virtualInputID = virtualDeviceID
        activeRoutes = routes
        isRunning = true
        return true
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        stopLocked()
    }

    private func stopLocked() {
        if let inUnit = inputUnit {
            AudioOutputUnitStop(inUnit)
            AudioUnitUninitialize(inUnit)
            AudioComponentInstanceDispose(inUnit)
        }
        inputUnit = nil
        inputContext = nil

        for pair in outputUnits {
            AudioOutputUnitStop(pair.unit)
            AudioUnitUninitialize(pair.unit)
            AudioComponentInstanceDispose(pair.unit)
        }
        outputUnits.removeAll()
        virtualInputID = 0
        activeRoutes = []
        isRunning = false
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
