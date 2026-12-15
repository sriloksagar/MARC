import Foundation
import AVFoundation
import Accelerate
import CoreAudio

public final class AcousticLocator: @unchecked Sendable {
    private let coreAudio: CoreAudioController
    private let ddcManager: DDCDisplayManager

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

        // 1. Check microphone availability & permission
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

        // Snapshot original hardware volumes & mutes so we restore them cleanly
        let savedStates: [(AudioEndpoint, Double, Bool)] = controllable.map { ($0, $0.volume, $0.isMuted) }
        defer {
            for (ep, vol, muted) in savedStates {
                setEndpoint(ep, volume: vol, muted: muted)
            }
        }

        var rawMeasurements: [(endpoint: AudioEndpoint, rmsDB: Double, peakDB: Double, ildDB: Double?)] = []

        for (index, target) in controllable.enumerated() {
            progress("Playing test tone on \(target.name) (\(index + 1)/\(controllable.count))…")

            // Isolate this speaker by muting all others and setting target to calibration level 0.55
            for other in controllable where other.id != target.id {
                setEndpoint(other, volume: other.volume, muted: true)
            }
            setEndpoint(target, volume: 0.55, muted: false)
            try? await Task.sleep(nanoseconds: 160_000_000)

            let measurement = await captureChirpResponse(inputChannels: inputInfo.channels)
            rawMeasurements.append((target, measurement.rmsDB, measurement.peakDB, measurement.ildDB))
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        // Compute relative distances using median RMS dBFS
        let sortedRMS = rawMeasurements.map { $0.rmsDB }.sorted()
        let medianRMS = sortedRMS[sortedRMS.count / 2]

        var results: [AcousticProbeResult] = []
        for m in rawMeasurements {
            let delta = m.rmsDB - medianRMS
            let dist: SpatialDistance
            if delta >= 3.5 {
                dist = .close
            } else if delta <= -3.5 {
                dist = .far
            } else {
                dist = .normal
            }

            let prevDir = existingPlacements[m.endpoint.id]?.direction ?? .center
            let dir: SpatialDirection
            if inputInfo.channels >= 2, let ild = m.ildDB {
                if ild <= -2.0 {
                    dir = .left
                } else if ild >= 2.0 {
                    dir = .right
                } else {
                    dir = .center
                }
            } else {
                // Mono microphone cannot resolve Left vs Right physically
                dir = prevDir
            }

            let placement = SpatialPlacement(direction: dir, distance: dist, measuredDB: m.rmsDB)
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
        let note = inputInfo.channels >= 2
            ? "Scanned \(results.count) speakers via \(micDesc) (distance + L/R)."
            : "Scanned \(results.count) speakers via mono \(micDesc) (distance detected; set Left/Right manually if off-center)."

        return AcousticScanReport(
            success: true,
            inputDeviceName: inputInfo.name,
            inputChannels: inputInfo.channels,
            results: results,
            message: note
        )
    }

    // MARK: - Playback + Mic Capture

    private final class SampleCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var ch0: [Float] = []
        private var ch1: [Float] = []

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
            lock.withLock { (ch0, ch1) }
        }
    }

    private func captureChirpResponse(inputChannels: Int) async -> (rmsDB: Double, peakDB: Double, ildDB: Double?) {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        let outFormat = engine.mainMixerNode.outputFormat(forBus: 0)

        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: outFormat)

        guard let chirpBuffer = buildChirpBuffer(format: outFormat, duration: 0.45) else {
            return (-90.0, -90.0, nil)
        }

        let collector = SampleCollector()

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, _ in
            collector.append(buffer)
        }

        do {
            try engine.start()
            player.play()
            player.scheduleBuffer(chirpBuffer, at: nil, options: [], completionHandler: nil)
            try? await Task.sleep(nanoseconds: 620_000_000)
        } catch {
            inputNode.removeTap(onBus: 0)
            engine.stop()
            return (-90.0, -90.0, nil)
        }

        inputNode.removeTap(onBus: 0)
        player.stop()
        engine.stop()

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
        return (rmsDB, peakDB, ildDB)
    }

    private func buildChirpBuffer(format: AVAudioFormat, duration: Double) -> AVAudioPCMBuffer? {
        let sampleRate = format.sampleRate
        let frameCount = AVAudioFrameCount(sampleRate * duration)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            return nil
        }
        buffer.frameLength = frameCount
        guard let channelData = buffer.floatChannelData else { return nil }

        let f0 = 700.0
        let f1 = 2600.0
        let fadeFrames = Int(sampleRate * 0.03)
        let total = Int(frameCount)
        let amplitude: Float = 0.28

        for i in 0..<total {
            let t = Double(i) / sampleRate
            let phase = 2.0 * Double.pi * (f0 * t + (f1 - f0) * (t * t) / (2.0 * duration))
            var env: Float = 1.0
            if i < fadeFrames {
                env = Float(0.5 * (1.0 - cos(Double.pi * Double(i) / Double(fadeFrames))))
            } else if i > total - fadeFrames {
                let rem = total - i
                env = Float(0.5 * (1.0 - cos(Double.pi * Double(rem) / Double(fadeFrames))))
            }
            let sample = amplitude * env * Float(sin(phase))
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
