import Foundation
import AVFoundation
import Accelerate
import AudioToolbox
import CoreAudio

public final class AcousticLocator: @unchecked Sendable {
    private let coreAudio: CoreAudioController
    private let ddcManager: DDCDisplayManager

    private struct ToneSpec {
        let label: String
        let startHz: Double
        let endHz: Double
        let durationSec: Double
        let amplitude: Float
    }

    private struct ProbeMeasurement {
        let rmsDB: Double
        let peakDB: Double
        let ildDB: Double?
    }

    private static let testTones: [ToneSpec] = [
        ToneSpec(label: "low-mid sweep", startHz: 220.0, endHz: 650.0, durationSec: 0.32, amplitude: 0.30),
        ToneSpec(label: "reference chirp", startHz: 700.0, endHz: 3600.0, durationSec: 0.42, amplitude: 0.28),
        ToneSpec(label: "high spatial probe", startHz: 3200.0, endHz: 6800.0, durationSec: 0.32, amplitude: 0.24)
    ]

    public init(coreAudio: CoreAudioController, ddcManager: DDCDisplayManager) {
        self.coreAudio = coreAudio
        self.ddcManager = ddcManager
    }

    public func runScan(
        endpoints: [AudioEndpoint],
        existingPlacements: [String: SpatialPlacement],
        progress: @escaping @Sendable (String) -> Void
    ) async -> AcousticScanReport {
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

        // 1. Check physical microphone availability & TCC permission ONLY for this setup scan
        guard let inputInfo = coreAudio.defaultInputDeviceInfo() else {
            return AcousticScanReport(
                success: false,
                inputDeviceName: nil,
                inputChannels: 0,
                results: [],
                message: "No microphone detected. Connect a USB/webcam/display mic for Automatic scan, or use Manual 5-key placement."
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
        let inputFormat = inputNode.outputFormat(forBus: 0)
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
                inputChannels: inputInfo.channels,
                results: [],
                message: "Could not start microphone capture (\(error.localizedDescription))."
            )
        }

        // Stage 0: Ambient noise floor baseline (0.28s silence)
        progress("Measuring room ambient noise…")
        collector.clear()
        try? await Task.sleep(nanoseconds: 280_000_000)
        let ambient = analyzeCaptured(collector: collector, inputChannels: inputInfo.channels)
        let noiseFloorDB = ambient.rmsDB

        var rawMeasurements: [(endpoint: AudioEndpoint, rmsDB: Double, peakDB: Double, ildDB: Double?, snrDB: Double)] = []

        for (index, target) in controllable.enumerated() {
            // Mute all other speakers and set target to calibration level 0.58
            for other in controllable where other.id != target.id {
                setEndpoint(other, volume: other.volume, muted: true)
            }
            setEndpoint(target, volume: 0.58, muted: false)
            try? await Task.sleep(nanoseconds: 140_000_000)

            var toneMeasurements: [ProbeMeasurement] = []
            for (toneIdx, tone) in Self.testTones.enumerated() {
                progress("\(target.name) (\(index + 1)/\(controllable.count)): \(tone.label) (\(toneIdx + 1)/\(Self.testTones.count))…")
                collector.clear()
                await playToneOnDevice(deviceID: target.coreAudioID, tone: tone)
                // Brief tail window so direct arrival + early desk reflections finish
                try? await Task.sleep(nanoseconds: 90_000_000)
                let meas = analyzeCaptured(collector: collector, inputChannels: inputInfo.channels)
                toneMeasurements.append(meas)
                try? await Task.sleep(nanoseconds: 70_000_000)
            }

            // Composite weighted multi-band loudness: 20% low-mid, 50% wideband chirp, 30% high spatial probe
            let lowMid = toneMeasurements[0]
            let midSweep = toneMeasurements[1]
            let highProbe = toneMeasurements[2]
            let compositeRMSDB = 0.20 * lowMid.rmsDB + 0.50 * midSweep.rmsDB + 0.30 * highProbe.rmsDB
            let compositePeakDB = max(lowMid.peakDB, max(midSweep.peakDB, highProbe.peakDB))

            var weightedILD: Double?
            if inputInfo.channels >= 2, let mILD = midSweep.ildDB, let hILD = highProbe.ildDB {
                weightedILD = 0.40 * mILD + 0.60 * hILD
            } else {
                weightedILD = midSweep.ildDB ?? highProbe.ildDB
            }

            let snrDB = compositeRMSDB - noiseFloorDB
            rawMeasurements.append((target, compositeRMSDB, compositePeakDB, weightedILD, snrDB))
        }

        var results: [AcousticProbeResult] = []
        var lowSNRNames: [String] = []
        var usedCells = Set<SpatialGridCell>()

        for m in rawMeasurements {
            if m.snrDB < 6.0 {
                lowSNRNames.append(m.endpoint.name)
            }

            let hasNearField = controllable.contains(where: { $0.role == .nearFieldCenter })
            let defaultMonoDir: SpatialDirection = (m.endpoint.role == .displayStereo && hasNearField) ? .up : .center
            let prevDir = existingPlacements[m.endpoint.id]?.direction ?? defaultMonoDir
            let dir: SpatialDirection
            if inputInfo.channels >= 2, let ild = m.ildDB {
                if ild <= -1.8 {
                    dir = .left
                } else if ild >= 1.8 {
                    dir = .right
                } else {
                    dir = .center
                }
            } else {
                // Mono microphone cannot physically resolve Left vs Right
                dir = prevDir
            }

            let preferred = SpatialGridCell.preferredCells(for: dir)
            let chosenCell = preferred.first(where: { !usedCells.contains($0) }) ?? SpatialGridCell.from(direction: dir)
            usedCells.insert(chosenCell)

            let placement = SpatialPlacement(
                direction: chosenCell.direction,
                distance: .normal,
                measuredDB: m.rmsDB,
                gridCol: chosenCell.col,
                gridRow: chosenCell.row
            )
            results.append(AcousticProbeResult(
                endpointID: m.endpoint.id,
                endpointName: m.endpoint.name,
                placement: placement,
                peakDB: m.peakDB,
                rmsDB: m.rmsDB,
                ildDB: m.ildDB
            ))
        }

        let micDesc = "\(inputInfo.name) (\(inputInfo.channels)ch)"
        let baseSummary: String
        if inputInfo.channels >= 2 {
            baseSummary = "Tested \(results.count) speakers (3 sounds each) via \(micDesc) • Mic off."
        } else {
            baseSummary = "Tested \(results.count) speakers (3 sounds each) via mono \(micDesc) • Mic off. Set Left/Right in + layout if off-center."
        }

        let note = lowSNRNames.isEmpty
            ? baseSummary
            : "\(baseSummary) Faint pickup on: \(lowSNRNames.joined(separator: ", "))."

        return AcousticScanReport(
            success: true,
            inputDeviceName: inputInfo.name,
            inputChannels: inputInfo.channels,
            results: results,
            message: note
        )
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
        let playEngine = AVAudioEngine()
        let player = AVAudioPlayerNode()

        // Route playback straight to the physical target speaker even if MARC Spatial Audio was active
        var pinned = false
        if deviceID != 0, let audioUnit = playEngine.outputNode.audioUnit {
            var dev = deviceID
            let status = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &dev,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            pinned = (status == noErr)
        }

        var prevDefaultOut: AudioDeviceID?
        if !pinned, deviceID != 0 {
            prevDefaultOut = coreAudio.defaultOutputDeviceID()
            if prevDefaultOut != deviceID {
                coreAudio.setDefaultOutputDevice(deviceID)
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        defer {
            if let prev = prevDefaultOut, prev != 0, prev != deviceID {
                coreAudio.setDefaultOutputDevice(prev)
            }
        }

        let outFormat = playEngine.outputNode.outputFormat(forBus: 0)
        playEngine.attach(player)
        playEngine.connect(player, to: playEngine.mainMixerNode, format: outFormat)
        playEngine.connect(playEngine.mainMixerNode, to: playEngine.outputNode, format: outFormat)

        guard let buffer = buildSweepBuffer(format: outFormat, tone: tone) else {
            return
        }

        do {
            try playEngine.start()
            player.play()
            player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
            let waitNs = UInt64((tone.durationSec + 0.08) * 1_000_000_000.0)
            try? await Task.sleep(nanoseconds: waitNs)
        } catch {
            // Fall through cleanly so engine tears down
        }

        player.stop()
        playEngine.stop()
        playEngine.reset()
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
            for ch in 0..<Int(format.channelCount) {
                channelData[ch][i] = sample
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
