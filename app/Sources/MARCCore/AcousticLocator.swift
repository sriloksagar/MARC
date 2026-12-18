import Foundation
import AVFoundation
import Accelerate
import AudioToolbox
import CoreAudio

public struct AcousticRawMeasurement: Sendable {
    public let endpoint: AudioEndpoint
    public let rmsDB: Double
    public let peakDB: Double
    public let ildDB: Double?
    public let snrDB: Double
    public let leftChRMSDB: Double?
    public let rightChRMSDB: Double?
    public let leftChILD: Double?
    public let rightChILD: Double?

    public init(
        endpoint: AudioEndpoint,
        rmsDB: Double,
        peakDB: Double,
        ildDB: Double?,
        snrDB: Double,
        leftChRMSDB: Double? = nil,
        rightChRMSDB: Double? = nil,
        leftChILD: Double? = nil,
        rightChILD: Double? = nil
    ) {
        self.endpoint = endpoint
        self.rmsDB = rmsDB
        self.peakDB = peakDB
        self.ildDB = ildDB
        self.snrDB = snrDB
        self.leftChRMSDB = leftChRMSDB
        self.rightChRMSDB = rightChRMSDB
        self.leftChILD = leftChILD
        self.rightChILD = rightChILD
    }
}

public final class AcousticLocator: @unchecked Sendable {
    private let coreAudio: CoreAudioController
    private let ddcManager: DDCDisplayManager

    private enum ChannelMode {
        case both
        case leftOnly
        case rightOnly
    }

    private struct ToneSpec {
        let label: String
        let startHz: Double
        let endHz: Double
        let durationSec: Double
        let amplitude: Float
        let channelMode: ChannelMode
    }

    private struct ProbeMeasurement {
        let rmsDB: Double
        let peakDB: Double
        let ildDB: Double?
    }

    private static let widebandTones: [ToneSpec] = [
        ToneSpec(label: "low-mid sweep", startHz: 220.0, endHz: 650.0, durationSec: 0.28, amplitude: 0.34, channelMode: .both),
        ToneSpec(label: "reference chirp", startHz: 700.0, endHz: 3600.0, durationSec: 0.36, amplitude: 0.32, channelMode: .both),
        ToneSpec(label: "high spatial probe", startHz: 3200.0, endHz: 6800.0, durationSec: 0.28, amplitude: 0.28, channelMode: .both)
    ]

    private static let stereoChannelTones: [ToneSpec] = [
        ToneSpec(label: "left-channel probe", startHz: 850.0, endHz: 3400.0, durationSec: 0.24, amplitude: 0.32, channelMode: .leftOnly),
        ToneSpec(label: "right-channel probe", startHz: 850.0, endHz: 3400.0, durationSec: 0.24, amplitude: 0.32, channelMode: .rightOnly)
    ]

    public init(coreAudio: CoreAudioController, ddcManager: DDCDisplayManager) {
        self.coreAudio = coreAudio
        self.ddcManager = ddcManager
    }

    public func runScan(
        endpoints: [AudioEndpoint],
        existingPlacements: [String: SpatialPlacement] = [:],
        progress: @escaping @Sendable (String) -> Void
    ) async -> AcousticScanReport {
        _ = existingPlacements
        let controllable = endpoints.filter { $0.isControllable }
        guard !controllable.isEmpty else {
            return AcousticScanReport(
                success: false,
                inputDeviceName: nil,
                inputChannels: 0,
                results: [],
                message: "No controllable audio outputs found."
            )
        }

        // 1. Select a real physical microphone (never MARC Spatial Audio virtual loopback) ONLY for this setup scan
        guard let inputInfo = coreAudio.physicalInputDeviceInfo() else {
            return AcousticScanReport(
                success: false,
                inputDeviceName: nil,
                inputChannels: 0,
                results: [],
                message: "No physical microphone detected. Applied default layout; connect a mic for acoustic L/R calibration."
            )
        }

        let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if authStatus == .notDetermined {
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            if !granted {
                return AcousticScanReport(
                    success: false,
                    inputDeviceName: inputInfo.name,
                    inputChannels: inputInfo.channels,
                    results: [],
                    message: "Microphone permission denied. Allow MARC in System Settings → Privacy & Security → Microphone."
                )
            }
        } else if authStatus == .denied || authStatus == .restricted {
            return AcousticScanReport(
                success: false,
                inputDeviceName: inputInfo.name,
                inputChannels: inputInfo.channels,
                results: [],
                message: "Microphone permission blocked. Enable MARC in System Settings → Privacy & Security → Microphone."
            )
        }

        // Snapshot original hardware volumes & mutes so we always restore them
        let savedStates: [(AudioEndpoint, Double, Bool)] = controllable.map { ($0, $0.volume, $0.isMuted) }
        defer {
            for (ep, vol, muted) in savedStates {
                setEndpoint(ep, volume: vol, muted: muted)
            }
        }

        // Open capture engine strictly inside this scan and tear it down unconditionally in defer
        let captureEngine = AVAudioEngine()
        let inputNode = captureEngine.inputNode
        if let defaultIn = coreAudio.defaultInputDeviceInfo(),
           defaultIn.id != inputInfo.id,
           let inputUnit = inputNode.audioUnit {
            var inDev = inputInfo.id
            _ = AudioUnitSetProperty(
                inputUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &inDev,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
        }

        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.channelCount > 0, inputFormat.sampleRate > 0 else {
            return AcousticScanReport(
                success: false,
                inputDeviceName: inputInfo.name,
                inputChannels: inputInfo.channels,
                results: [],
                message: "Microphone input format unavailable (\(inputInfo.name))."
            )
        }

        let activeInputChannels = min(inputInfo.channels, Int(inputFormat.channelCount))
        let collector = SampleCollector()

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, _ in
            collector.append(buffer)
        }

        defer {
            inputNode.removeTap(onBus: 0)
            captureEngine.stop()
            captureEngine.reset()
        }

        do {
            try captureEngine.start()
        } catch {
            return AcousticScanReport(
                success: false,
                inputDeviceName: inputInfo.name,
                inputChannels: activeInputChannels,
                results: [],
                message: "Could not start microphone capture (\(error.localizedDescription))."
            )
        }

        // Stage 0: Ambient noise floor baseline (0.28s silence)
        progress("Measuring room ambient noise…")
        collector.clear()
        try? await Task.sleep(nanoseconds: 280_000_000)
        let ambient = analyzeCaptured(collector: collector, inputChannels: activeInputChannels)
        let noiseFloorDB = ambient.rmsDB

        var rawMeasurements: [AcousticRawMeasurement] = []

        for (index, target) in controllable.enumerated() {
            // Mute all other speakers and set target to calibration level 0.60
            for other in controllable where other.id != target.id {
                setEndpoint(other, volume: other.volume, muted: true)
            }
            setEndpoint(target, volume: 0.68, muted: false)
            let isDDC: Bool
            if case .ddc = target.controlKind { isDDC = true } else { isDDC = false }
            let settleNs: UInt64 = target.role == .bluetoothSpeaker ? 320_000_000 : (isDDC ? 260_000_000 : 150_000_000)
            try? await Task.sleep(nanoseconds: settleNs)

            var toneMeasurements: [ProbeMeasurement] = []
            for (toneIdx, tone) in Self.widebandTones.enumerated() {
                progress("\(target.name) (\(index + 1)/\(controllable.count)): \(tone.label) (\(toneIdx + 1)/\(Self.widebandTones.count))…")
                collector.clear()
                await playToneOnDevice(deviceID: target.coreAudioID, tone: tone)
                try? await Task.sleep(nanoseconds: 90_000_000)
                let meas = analyzeCaptured(collector: collector, inputChannels: activeInputChannels)
                toneMeasurements.append(meas)
                try? await Task.sleep(nanoseconds: 60_000_000)
            }

            // Probe dedicated Left & Right hardware channels on 2-channel speakers
            progress("\(target.name) (\(index + 1)/\(controllable.count)): L/R channel check…")
            var leftMeas: ProbeMeasurement?
            var rightMeas: ProbeMeasurement?
            for chTone in Self.stereoChannelTones {
                collector.clear()
                await playToneOnDevice(deviceID: target.coreAudioID, tone: chTone)
                try? await Task.sleep(nanoseconds: 80_000_000)
                let meas = analyzeCaptured(collector: collector, inputChannels: activeInputChannels)
                if chTone.channelMode == .leftOnly {
                    leftMeas = meas
                } else if chTone.channelMode == .rightOnly {
                    rightMeas = meas
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }

            // Composite weighted multi-band loudness: 20% low-mid, 50% wideband chirp, 30% high spatial probe
            let lowMid = toneMeasurements[0]
            let midSweep = toneMeasurements[1]
            let highProbe = toneMeasurements[2]
            let compositeRMSDB = 0.20 * lowMid.rmsDB + 0.50 * midSweep.rmsDB + 0.30 * highProbe.rmsDB
            let compositePeakDB = max(lowMid.peakDB, max(midSweep.peakDB, highProbe.peakDB))

            var weightedILD: Double?
            if activeInputChannels >= 2 {
                if let mILD = midSweep.ildDB, let hILD = highProbe.ildDB {
                    weightedILD = 0.40 * mILD + 0.60 * hILD
                } else {
                    weightedILD = midSweep.ildDB ?? highProbe.ildDB
                }
            }

            let snrDB = compositeRMSDB - noiseFloorDB
            rawMeasurements.append(
                AcousticRawMeasurement(
                    endpoint: target,
                    rmsDB: compositeRMSDB,
                    peakDB: compositePeakDB,
                    ildDB: weightedILD,
                    snrDB: snrDB,
                    leftChRMSDB: leftMeas?.rmsDB,
                    rightChRMSDB: rightMeas?.rmsDB,
                    leftChILD: leftMeas?.ildDB,
                    rightChILD: rightMeas?.ildDB
                )
            )
        }

        let resolvedPlacements = Self.computeAutomaticPlacements(
            measurements: rawMeasurements,
            inputChannels: activeInputChannels
        )

        var results: [AcousticProbeResult] = []
        var lowSNRNames: [String] = []
        for m in rawMeasurements {
            if m.snrDB < 6.0 {
                lowSNRNames.append(m.endpoint.name)
            }
            let placement = resolvedPlacements[m.endpoint.id] ?? .default
            results.append(
                AcousticProbeResult(
                    endpointID: m.endpoint.id,
                    endpointName: m.endpoint.name,
                    placement: placement,
                    peakDB: m.peakDB,
                    rmsDB: m.rmsDB,
                    ildDB: m.ildDB
                )
            )
        }

        let micDesc = "\(inputInfo.name) (\(activeInputChannels)ch)"
        let stereoSplitActive = results.contains { $0.placement.direction == .left }
            && results.contains { $0.placement.direction == .right }

        let baseSummary: String
        if activeInputChannels >= 2 {
            baseSummary = stereoSplitActive
                ? "Calibrated \(results.count) speakers (L/R stereo split) via \(micDesc) • Mic off."
                : "Calibrated \(results.count) speakers via \(micDesc) • Mic off."
        } else {
            baseSummary = stereoSplitActive
                ? "Tested \(results.count) speakers via mono \(micDesc) • 1ch mic can't sense L/R azimuth (use Manual or 2ch mic) • Mic off."
                : "Tested \(results.count) speakers via mono \(micDesc) • 1ch mic can't sense L/R (placed default side; use Manual or 2ch mic) • Mic off."
        }

        let note = lowSNRNames.isEmpty
            ? baseSummary
            : "\(baseSummary) Low pickup: \(lowSNRNames.joined(separator: ", "))."

        return AcousticScanReport(
            success: true,
            inputDeviceName: inputInfo.name,
            inputChannels: activeInputChannels,
            results: results,
            message: note
        )
    }

    // MARK: - Automatic Spatial Placement Solver (Ignores Manual Drag State)

    /// Computes non-overlapping 3x3 grid placements deterministically from acoustic probe
    /// measurements and hardware topology. Never preserves random Manual positions.
    public static func computeAutomaticPlacements(
        measurements: [AcousticRawMeasurement],
        inputChannels: Int
    ) -> [String: SpatialPlacement] {
        guard !measurements.isEmpty else { return [:] }

        var output: [String: SpatialPlacement] = [:]
        var usedCells = Set<SpatialGridCell>()

        func assign(_ m: AcousticRawMeasurement, preferredDirection: SpatialDirection, exactCell: SpatialGridCell? = nil) {
            let candidates: [SpatialGridCell]
            if let exact = exactCell {
                candidates = [exact] + SpatialGridCell.preferredCells(for: preferredDirection)
            } else {
                candidates = SpatialGridCell.preferredCells(for: preferredDirection)
            }
            let chosen = candidates.first(where: { !usedCells.contains($0) }) ?? SpatialGridCell.from(direction: preferredDirection)
            usedCells.insert(chosen)
            output[m.endpoint.id] = SpatialPlacement(
                direction: chosen.direction,
                distance: .normal,
                measuredDB: m.rmsDB,
                gridCol: chosen.col,
                gridRow: chosen.row
            )
        }

        // Single speaker: place Center unless a stereo mic detects strong off-axis placement
        if measurements.count == 1, let only = measurements.first {
            let dir: SpatialDirection
            if inputChannels >= 2, let ild = only.ildDB {
                if ild <= -2.0 { dir = .left }
                else if ild >= 2.0 { dir = .right }
                else { dir = .center }
            } else {
                dir = .center
            }
            assign(only, preferredDirection: dir)
            return output
        }

        // Check whether individual speakers respond predominantly to only L or R channel (split stereo wiring)
        func hardWiredSide(for m: AcousticRawMeasurement) -> SpatialDirection? {
            guard let lDB = m.leftChRMSDB, let rDB = m.rightChRMSDB else { return nil }
            let chDelta = rDB - lDB
            if chDelta <= -6.0 { return .left }
            if chDelta >= 6.0 { return .right }
            return nil
        }

        // Two-speaker setup
        if measurements.count == 2 {
            let a = measurements[0]
            let b = measurements[1]

            // 1. Wired L/R hardware split (works even with a mono microphone)
            if let sideA = hardWiredSide(for: a), let sideB = hardWiredSide(for: b), sideA != sideB {
                assign(a, preferredDirection: sideA)
                assign(b, preferredDirection: sideB)
                return output
            }

            let hasNearField = measurements.contains(where: { $0.endpoint.role == .nearFieldCenter })
            let hasDisplay = measurements.contains(where: { $0.endpoint.role == .displayStereo })
            let isVerticalDeskStack = hasNearField && hasDisplay

            // 2. Stereo mic azimuth resolution (absolute ILD or relative ILD spread >= 1.4 dB)
            if inputChannels >= 2, let ildA = a.ildDB, let ildB = b.ildDB {
                let leftCand = ildA <= ildB ? a : b
                let rightCand = ildA <= ildB ? b : a
                let leftILD = min(ildA, ildB)
                let rightILD = max(ildA, ildB)
                let spread = rightILD - leftILD

                if isVerticalDeskStack {
                    // Preserve vertical monitor + Mac mini desk stack only when both are centered
                    // or one is strongly centered with positive internal L/R stereo span.
                    let bothCentered = (spread < 1.5 && abs(leftILD) < 1.5 && abs(rightILD) < 1.5)
                    let leftIsCentered = abs(leftILD) < 1.1 && ((leftCand.rightChILD ?? 0) - (leftCand.leftChILD ?? 0) >= 0.8)
                    let rightIsCentered = abs(rightILD) < 1.1 && ((rightCand.rightChILD ?? 0) - (rightCand.leftChILD ?? 0) >= 0.8)

                    if bothCentered {
                        let nf = measurements.first(where: { $0.endpoint.role == .nearFieldCenter })!
                        let disp = measurements.first(where: { $0.endpoint.role == .displayStereo })!
                        assign(nf, preferredDirection: .center, exactCell: SpatialGridCell(col: 1, row: 1))
                        assign(disp, preferredDirection: .up, exactCell: SpatialGridCell(col: 1, row: 0))
                        return output
                    } else if leftIsCentered && rightILD >= 1.6 {
                        let centerDir: SpatialDirection = leftCand.endpoint.role == .displayStereo ? .up : .center
                        assign(leftCand, preferredDirection: centerDir)
                        assign(rightCand, preferredDirection: .right)
                        return output
                    } else if rightIsCentered && leftILD <= -1.6 {
                        let centerDir: SpatialDirection = rightCand.endpoint.role == .displayStereo ? .up : .center
                        assign(rightCand, preferredDirection: centerDir)
                        assign(leftCand, preferredDirection: .left)
                        return output
                    }
                }

                if spread >= 1.4 || abs(leftILD) >= 1.5 || abs(rightILD) >= 1.5 {
                    assign(leftCand, preferredDirection: .left, exactCell: SpatialGridCell(col: 0, row: 1))
                    assign(rightCand, preferredDirection: .right, exactCell: SpatialGridCell(col: 2, row: 1))
                    return output
                }
            }

            // 3. Topology + stereo pairing fallback (mono mic or symmetric centered placement)
            if isVerticalDeskStack {
                let nf = measurements.first(where: { $0.endpoint.role == .nearFieldCenter })!
                let disp = measurements.first(where: { $0.endpoint.role == .displayStereo })!
                assign(nf, preferredDirection: .center, exactCell: SpatialGridCell(col: 1, row: 1))
                assign(disp, preferredDirection: .up, exactCell: SpatialGridCell(col: 1, row: 0))
            } else {
                // Any 2 discrete speakers (dual monitors, dual Bluetooth/external speakers, or mixed discrete pair):
                // arrange cleanly across Middle-Left & Middle-Right so stereo L/R splits across both speakers.
                let ordered = deterministicStereoOrder([a, b])
                assign(ordered[0], preferredDirection: .left, exactCell: SpatialGridCell(col: 0, row: 1))
                assign(ordered[1], preferredDirection: .right, exactCell: SpatialGridCell(col: 2, row: 1))
            }
            return output
        }

        // 3+ speakers: anchor desk center/display unless stereo mic resolves strong off-axis angle,
        // and distribute lateral/discrete speakers cleanly across Left & Right.
        var assignedIDs = Set<String>()

        if let nf = measurements.first(where: { $0.endpoint.role == .nearFieldCenter }) {
            let side = hardWiredSide(for: nf)
            let ildDir: SpatialDirection? = (inputChannels >= 2 && abs(nf.ildDB ?? 0) >= 1.8)
                ? ((nf.ildDB ?? 0) < 0 ? .left : .right)
                : nil
            let dir = side ?? ildDir ?? .center
            assign(nf, preferredDirection: dir)
            assignedIDs.insert(nf.endpoint.id)
        }

        let displays = measurements.filter { $0.endpoint.role == .displayStereo && !assignedIDs.contains($0.endpoint.id) }
        if displays.count == 1, let disp = displays.first {
            let side = hardWiredSide(for: disp)
            let ildDir: SpatialDirection? = (inputChannels >= 2 && abs(disp.ildDB ?? 0) >= 1.8)
                ? ((disp.ildDB ?? 0) < 0 ? .left : .right)
                : nil
            let dir = side ?? ildDir ?? .up
            assign(disp, preferredDirection: dir)
            assignedIDs.insert(disp.endpoint.id)
        }

        var remaining = measurements.filter { !assignedIDs.contains($0.endpoint.id) }
        for m in remaining where hardWiredSide(for: m) != nil {
            if let side = hardWiredSide(for: m) {
                assign(m, preferredDirection: side)
                assignedIDs.insert(m.endpoint.id)
            }
        }

        remaining = measurements.filter { !assignedIDs.contains($0.endpoint.id) }
        if inputChannels >= 2 {
            // Sort by measured Left-to-Right acoustic ILD
            let sorted = remaining.sorted { ($0.ildDB ?? 0) < ($1.ildDB ?? 0) }
            let leftSlots = [SpatialGridCell(col: 0, row: 1), SpatialGridCell(col: 0, row: 0), SpatialGridCell(col: 0, row: 2)]
            let rightSlots = [SpatialGridCell(col: 2, row: 1), SpatialGridCell(col: 2, row: 0), SpatialGridCell(col: 2, row: 2)]
            let half = sorted.count / 2
            for (idx, m) in sorted.enumerated() {
                if let ild = m.ildDB, abs(ild) >= 1.6 {
                    assign(m, preferredDirection: ild < 0 ? .left : .right)
                } else if idx < half || (sorted.count == 2 && idx == 0) {
                    let cell = leftSlots.first(where: { !usedCells.contains($0) })
                    assign(m, preferredDirection: .left, exactCell: cell)
                } else {
                    let cell = rightSlots.first(where: { !usedCells.contains($0) })
                    assign(m, preferredDirection: .right, exactCell: cell)
                }
            }
        } else {
            let ordered = deterministicStereoOrder(remaining)
            let alternatingDirs: [SpatialDirection] = [.right, .left, .up, .down, .center]
            for (idx, m) in ordered.enumerated() {
                let dir = alternatingDirs[idx % alternatingDirs.count]
                assign(m, preferredDirection: dir)
            }
        }

        return output
    }

    /// Generates default Automatic layout purely from hardware topology (when no mic is available).
    public static func fallbackAutomaticPlacements(endpoints: [AudioEndpoint]) -> [String: SpatialPlacement] {
        let active = endpoints.filter { $0.isIncluded && $0.coreAudioID != 0 }
        let synthetic = active.enumerated().map { idx, ep in
            AcousticRawMeasurement(
                endpoint: ep,
                rmsDB: -30.0 - Double(idx),
                peakDB: -20.0,
                ildDB: nil,
                snrDB: 20.0 - Double(idx)
            )
        }
        return computeAutomaticPlacements(measurements: synthetic, inputChannels: 0)
    }

    private static func deterministicStereoOrder(_ list: [AcousticRawMeasurement]) -> [AcousticRawMeasurement] {
        list.sorted { lhs, rhs in
            if lhs.endpoint.role != rhs.endpoint.role {
                let rank: (EndpointRole) -> Int = { role in
                    switch role {
                    case .nearFieldCenter: return 0
                    case .displayStereo: return 1
                    case .externalFullRange: return 2
                    case .bluetoothSpeaker: return 3
                    }
                }
                return rank(lhs.endpoint.role) < rank(rhs.endpoint.role)
            }
            if abs(lhs.snrDB - rhs.snrDB) >= 0.5 {
                return lhs.snrDB > rhs.snrDB
            }
            return lhs.endpoint.name.localizedCaseInsensitiveCompare(rhs.endpoint.name) == .orderedAscending
        }
    }

    // MARK: - Playback + Mic Analysis

    private final class SampleCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var ch0: [Float] = []
        private var ch1: [Float] = []

        func clear() {
            lock.withLock {
                ch0.removeAll(keepingCapacity: true)
                ch1.removeAll(keepingCapacity: true)
            }
        }

        func append(_ buffer: AVAudioPCMBuffer) {
            guard let data = buffer.floatChannelData else { return }
            let count = Int(buffer.frameLength)
            lock.withLock {
                ch0.append(contentsOf: UnsafeBufferPointer(start: data[0], count: count))
                if buffer.format.channelCount >= 2 {
                    ch1.append(contentsOf: UnsafeBufferPointer(start: data[1], count: count))
                }
            }
        }

        func drain() -> ([Float], [Float]) {
            lock.withLock {
                let copy0 = ch0
                let copy1 = ch1
                ch0.removeAll(keepingCapacity: true)
                ch1.removeAll(keepingCapacity: true)
                return (copy0, copy1)
            }
        }
    }

    private func playToneOnDevice(deviceID: AudioDeviceID, tone: ToneSpec) async {
        // Attempt direct HAL pinning first; if AUHAL pinning fails, temporarily route via default output device.
        let directWorked = await runPlayEngine(deviceID: deviceID, pinViaHAL: true, tone: tone)
        if !directWorked && deviceID != 0 {
            _ = await runPlayEngine(deviceID: deviceID, pinViaHAL: false, tone: tone)
        }
    }

    private func runPlayEngine(deviceID: AudioDeviceID, pinViaHAL: Bool, tone: ToneSpec) async -> Bool {
        let playEngine = AVAudioEngine()
        let player = AVAudioPlayerNode()

        var prevDefaultOut: AudioDeviceID?
        if pinViaHAL, deviceID != 0 {
            var dev = deviceID
            if let audioUnit = playEngine.outputNode.audioUnit {
                let status = AudioUnitSetProperty(
                    audioUnit,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global,
                    0,
                    &dev,
                    UInt32(MemoryLayout<AudioDeviceID>.size)
                )
                if status != noErr {
                    return false
                }
            } else {
                return false
            }
        } else if deviceID != 0 {
            prevDefaultOut = coreAudio.defaultOutputDeviceID()
            if prevDefaultOut != deviceID {
                coreAudio.setDefaultOutputDevice(deviceID)
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
        }
        defer {
            if let prev = prevDefaultOut, prev != 0, prev != deviceID {
                coreAudio.setDefaultOutputDevice(prev)
            }
        }

        let hwFormat = playEngine.outputNode.outputFormat(forBus: 0)
        let sampleRate = hwFormat.sampleRate > 0 ? hwFormat.sampleRate : 48000.0
        let channels: AVAudioChannelCount = hwFormat.channelCount >= 2 ? 2 : max(hwFormat.channelCount, 1)
        guard let playFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels) else {
            return false
        }

        playEngine.attach(player)
        playEngine.connect(player, to: playEngine.mainMixerNode, format: playFormat)
        playEngine.connect(playEngine.mainMixerNode, to: playEngine.outputNode, format: nil)

        guard let buffer = buildSweepBuffer(format: playFormat, tone: tone) else {
            return false
        }

        var started = false
        do {
            try playEngine.start()
            started = true
            player.play()
            player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
            let waitNs = UInt64((tone.durationSec + 0.08) * 1_000_000_000.0)
            try? await Task.sleep(nanoseconds: waitNs)
        } catch {
            started = false
        }

        player.stop()
        playEngine.stop()
        playEngine.reset()
        return started
    }

    private func analyzeCaptured(collector: SampleCollector, inputChannels: Int) -> ProbeMeasurement {
        let (s0, s1) = collector.drain()
        let rms0 = computeRMS(s0)
        let peak0 = computePeak(s0)
        let rmsDB = 20.0 * log10(max(rms0, 1e-6))
        let peakDB = 20.0 * log10(max(peak0, 1e-6))

        var ildDB: Double?
        if inputChannels >= 2 && !s1.isEmpty {
            let rms1 = computeRMS(s1)
            let leftDB = 20.0 * log10(max(rms0, 1e-6))
            let rightDB = 20.0 * log10(max(rms1, 1e-6))
            ildDB = rightDB - leftDB
        }
        return ProbeMeasurement(rmsDB: rmsDB, peakDB: peakDB, ildDB: ildDB)
    }

    private func buildSweepBuffer(format: AVAudioFormat, tone: ToneSpec) -> AVAudioPCMBuffer? {
        let sampleRate = max(format.sampleRate, 44100.0)
        let frameCount = AVAudioFrameCount(sampleRate * tone.durationSec)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            return nil
        }
        buffer.frameLength = frameCount
        guard let channelData = buffer.floatChannelData else { return nil }

        let fadeFrames = max(Int(sampleRate * 0.025), 1)
        let total = Int(frameCount)
        let k = (tone.endHz - tone.startHz) / max(tone.durationSec, 0.001)
        let channelCount = Int(format.channelCount)

        for i in 0..<total {
            let t = Double(i) / sampleRate
            let phase = 2.0 * Double.pi * (tone.startHz * t + 0.5 * k * t * t)
            var env: Float = 1.0
            if i < fadeFrames {
                env = Float(0.5 * (1.0 - cos(Double.pi * Double(i) / Double(fadeFrames))))
            } else if i > total - fadeFrames {
                let rem = total - i
                env = Float(0.5 * (1.0 - cos(Double.pi * Double(rem) / Double(fadeFrames))))
            }
            let sample = tone.amplitude * env * Float(sin(phase))
            for ch in 0..<channelCount {
                switch tone.channelMode {
                case .both:
                    channelData[ch][i] = sample
                case .leftOnly:
                    channelData[ch][i] = (ch == 0) ? sample : 0.0
                case .rightOnly:
                    channelData[ch][i] = (channelCount >= 2 ? (ch == 1 ? sample : 0.0) : sample)
                }
            }
        }
        return buffer
    }

    private func computeRMS(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0.0 }
        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(samples.count))
        return Double(rms)
    }

    private func computePeak(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0.0 }
        var peak: Float = 0
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(samples.count))
        return Double(peak)
    }

    private func setEndpoint(_ ep: AudioEndpoint, volume: Double, muted: Bool) {
        switch ep.controlKind {
        case .coreAudio:
            coreAudio.setVolume(deviceID: ep.coreAudioID, volume: volume)
            coreAudio.setMute(deviceID: ep.coreAudioID, muted: muted)
        case .ddc:
            if let key = ep.ddcKey {
                ddcManager.setVolumeSync(forKey: key, normalized: volume)
                ddcManager.setMuteSync(forKey: key, muted: muted)
            }
        case .unsupported:
            break
        }
    }
}
