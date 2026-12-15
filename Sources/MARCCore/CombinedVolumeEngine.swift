import Foundation
import CoreAudio

public struct MultiVolumeSnapshot: Codable, Equatable, Sendable {
    public let combinedVolume: Double
    public let combinedMuted: Bool
    public let macName: String
    public let macAvailable: Bool
    public let macVolume: Double
    public let macMuted: Bool
    public let desktopName: String
    public let desktopAvailable: Bool
    public let desktopVolume: Double
    public let desktopRawVolume: Int
    public let desktopMaxVolume: Int
    public let desktopMuted: Bool
    public let activeOutputName: String
    public let isMultiOutputActive: Bool
    public let balanceMode: BalanceMode
}

public final class CombinedVolumeEngine: @unchecked Sendable {
    public let coreAudio: CoreAudioController
    public let benq: BenQDisplayController

    public init(
        coreAudio: CoreAudioController = CoreAudioController(),
        benq: BenQDisplayController = BenQDisplayController()
    ) {
        self.coreAudio = coreAudio
        self.benq = benq
    }

    public func readSnapshot(includeDDC: Bool = true) -> MultiVolumeSnapshot {
        let cfg = VolumeStateStore.load()
        let macDev = coreAudio.findMacSpeakerDevice()
        let macVol = macDev.flatMap { coreAudio.getVolume(deviceID: $0.id) } ?? 0.0
        let macMuted = macDev.flatMap { coreAudio.getMute(deviceID: $0.id) } ?? false

        let ddcState = includeDDC ? benq.readState() : .disconnected
        let deskVol = ddcState.connected ? ddcState.normalizedVolume : 0.0
        let deskMuted = ddcState.connected ? ddcState.isMuted : false

        let combinedVol: Double
        if macDev != nil && ddcState.connected {
            combinedVol = computeCombinedFromDevices(mac: macVol, desktop: deskVol, config: cfg)
        } else if macDev != nil {
            combinedVol = macVol
        } else {
            combinedVol = deskVol
        }

        let combinedMuted: Bool
        if macDev != nil && ddcState.connected {
            combinedMuted = macMuted && deskMuted
        } else if macDev != nil {
            combinedMuted = macMuted
        } else {
            combinedMuted = deskMuted
        }

        let defaultID = coreAudio.defaultOutputDeviceID()
        let allOut = coreAudio.allOutputDevices()
        let activeOut = allOut.first(where: { $0.id == defaultID })
        let activeName = activeOut?.name ?? "Unknown Output"
        let isMulti = activeOut?.isAggregate ?? false

        return MultiVolumeSnapshot(
            combinedVolume: combinedVol,
            combinedMuted: combinedMuted,
            macName: macDev?.name ?? "Mac mini Speakers",
            macAvailable: macDev != nil,
            macVolume: macVol,
            macMuted: macMuted,
            desktopName: ddcState.displayName,
            desktopAvailable: ddcState.connected,
            desktopVolume: deskVol,
            desktopRawVolume: ddcState.rawVolume,
            desktopMaxVolume: ddcState.maxVolume,
            desktopMuted: deskMuted,
            activeOutputName: activeName,
            isMultiOutputActive: isMulti,
            balanceMode: cfg.balanceMode
        )
    }

    public func refreshAnchorsFromCurrentHardware() {
        var cfg = VolumeStateStore.load()
        let snap = readSnapshot(includeDDC: true)
        guard snap.macAvailable || snap.desktopAvailable else { return }
        cfg.anchorMac = snap.macVolume
        cfg.anchorDesktop = snap.desktopVolume
        let avg = (snap.macVolume + snap.desktopVolume) * 0.5
        cfg.anchorMaster = min(max(avg, 0.05), 0.95)
        VolumeStateStore.save(cfg)
    }

    // MARK: - Mapping Math

    public func mapMasterToDevice(master: Double, anchorMaster: Double, anchorDevice: Double) -> Double {
        let m = clamp01(master)
        let aM = clamp01(anchorMaster)
        let aD = clamp01(anchorDevice)

        if aM <= 0.001 {
            return m
        }
        if aM >= 0.999 {
            return m * aD
        }
        if m <= aM {
            return clamp01(aD * (m / aM))
        } else {
            return clamp01(aD + (1.0 - aD) * ((m - aM) / (1.0 - aM)))
        }
    }

    public func computeCombinedFromDevices(mac: Double, desktop: Double, config: SharedVolumeConfig) -> Double {
        if config.balanceMode == .flat {
            return clamp01((mac + desktop) * 0.5)
        }
        // Inverse of piecewise linear mapping when both are near anchor, fallback to average
        let aM = clamp01(config.anchorMaster)
        let macEst = inverseMap(device: mac, anchorMaster: aM, anchorDevice: config.anchorMac)
        let deskEst = inverseMap(device: desktop, anchorMaster: aM, anchorDevice: config.anchorDesktop)
        return clamp01((macEst + deskEst) * 0.5)
    }

    private func inverseMap(device: Double, anchorMaster: Double, anchorDevice: Double) -> Double {
        let d = clamp01(device)
        let aM = clamp01(anchorMaster)
        let aD = clamp01(anchorDevice)
        if d <= aD {
            if aD <= 0.001 { return aM * d }
            return clamp01(aM * (d / aD))
        } else {
            if (1.0 - aD) <= 0.001 { return aM }
            return clamp01(aM + (1.0 - aM) * ((d - aD) / (1.0 - aD)))
        }
    }

    // MARK: - Combined Actions

    @discardableResult
    public func setCombinedVolume(
        _ target: Double,
        cachedSnapshot: MultiVolumeSnapshot? = nil,
        syncDDC: Bool = false
    ) -> (mac: Double, desktop: Double) {
        let m = clamp01(target)
        let cfg = VolumeStateStore.load()

        let macTarget: Double
        let deskTarget: Double
        switch cfg.balanceMode {
        case .flat:
            macTarget = m
            deskTarget = m
        case .stereoMix, .voice:
            macTarget = mapMasterToDevice(master: m, anchorMaster: cfg.anchorMaster, anchorDevice: cfg.anchorMac)
            deskTarget = mapMasterToDevice(master: m, anchorMaster: cfg.anchorMaster, anchorDevice: cfg.anchorDesktop)
        }

        if let macDev = coreAudio.findMacSpeakerDevice() {
            coreAudio.setVolume(deviceID: macDev.id, volume: macTarget)
            if m > 0.001 && (cachedSnapshot?.macMuted ?? coreAudio.getMute(deviceID: macDev.id) ?? false) {
                coreAudio.setMute(deviceID: macDev.id, muted: false)
            }
        }

        if syncDDC {
            benq.setVolumeSync(deskTarget)
        } else {
            benq.scheduleVolume(deskTarget)
            if m > 0.001 && (cachedSnapshot?.desktopMuted ?? false) {
                benq.scheduleMute(false)
            }
        }

        return (macTarget, deskTarget)
    }

    public func setCombinedMute(_ muted: Bool, syncDDC: Bool = false) {
        if let macDev = coreAudio.findMacSpeakerDevice() {
            coreAudio.setMute(deviceID: macDev.id, muted: muted)
        }
        if syncDDC {
            benq.setMuteSync(muted)
        } else {
            benq.scheduleMute(muted)
        }
    }

    // MARK: - Individual Device Actions

    public func setMacVolume(_ target: Double, updateAnchor: Bool = true) {
        let v = clamp01(target)
        if let macDev = coreAudio.findMacSpeakerDevice() {
            coreAudio.setVolume(deviceID: macDev.id, volume: v)
            if v > 0.001, coreAudio.getMute(deviceID: macDev.id) == true {
                coreAudio.setMute(deviceID: macDev.id, muted: false)
            }
        }
        if updateAnchor {
            updateAnchors(newMac: v, newDesktop: nil)
        }
    }

    public func setMacMute(_ muted: Bool) {
        if let macDev = coreAudio.findMacSpeakerDevice() {
            coreAudio.setMute(deviceID: macDev.id, muted: muted)
        }
    }

    public func setDesktopVolume(_ target: Double, syncDDC: Bool = false, updateAnchor: Bool = true) {
        let v = clamp01(target)
        if syncDDC {
            benq.setVolumeSync(v)
        } else {
            benq.scheduleVolume(v)
        }
        if updateAnchor {
            updateAnchors(newMac: nil, newDesktop: v)
        }
    }

    public func setDesktopMute(_ muted: Bool, syncDDC: Bool = false) {
        if syncDDC {
            benq.setMuteSync(muted)
        } else {
            benq.scheduleMute(muted)
        }
    }

    @discardableResult
    public func applyBalanceMode(
        _ mode: BalanceMode,
        currentCombined: Double,
        syncDDC: Bool = false
    ) -> (mac: Double, desktop: Double) {
        let targetMac: Double
        let targetDesk: Double
        if let preset = mode.presetLevels {
            targetMac = preset.mac
            targetDesk = preset.desktop
        } else {
            let level = clamp01(currentCombined)
            targetMac = level
            targetDesk = level
        }

        var cfg = VolumeStateStore.load()
        cfg.balanceMode = mode
        cfg.anchorMac = clamp01(targetMac)
        cfg.anchorDesktop = clamp01(targetDesk)
        cfg.anchorMaster = min(max((targetMac + targetDesk) * 0.5, 0.05), 0.95)
        VolumeStateStore.save(cfg)

        if let macDev = coreAudio.findMacSpeakerDevice() {
            coreAudio.setVolume(deviceID: macDev.id, volume: targetMac)
            if targetMac > 0.001, coreAudio.getMute(deviceID: macDev.id) == true {
                coreAudio.setMute(deviceID: macDev.id, muted: false)
            }
        }
        if syncDDC {
            benq.setVolumeSync(targetDesk)
        } else {
            benq.scheduleVolume(targetDesk)
            if targetDesk > 0.001 {
                benq.scheduleMute(false)
            }
        }
        return (targetMac, targetDesk)
    }

    private func updateAnchors(newMac: Double?, newDesktop: Double?) {
        var cfg = VolumeStateStore.load()
        if let m = newMac { cfg.anchorMac = clamp01(m) }
        if let d = newDesktop { cfg.anchorDesktop = clamp01(d) }
        let avg = (cfg.anchorMac + cfg.anchorDesktop) * 0.5
        cfg.anchorMaster = min(max(avg, 0.05), 0.95)
        VolumeStateStore.save(cfg)
    }

    private func clamp01(_ v: Double) -> Double {
        min(max(v, 0.0), 1.0)
    }
}
