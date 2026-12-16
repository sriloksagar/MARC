import Foundation
import CoreAudio

public struct MultiVolumeSnapshot: Codable, Equatable, Sendable {
    public let combinedVolume: Double
    public let combinedMuted: Bool
    public let endpoints: [AudioEndpoint]
    public let excludedEndpoints: [AudioEndpoint]
    public let activeOutputName: String
    public let isMultiOutputActive: Bool
    public let balanceMode: BalanceMode
    public let discoverySummary: String

    // Legacy convenience properties for CLI / HUD / quick inspection
    public var macEndpoint: AudioEndpoint? {
        endpoints.first(where: { $0.role == .nearFieldCenter }) ?? endpoints.first
    }

    public var desktopEndpoint: AudioEndpoint? {
        endpoints.first(where: { $0.role == .displayStereo })
    }
}

public final class CombinedVolumeEngine: @unchecked Sendable {
    public let coreAudio: CoreAudioController
    public let ddcManager: DDCDisplayManager
    public let discovery: DeviceDiscoveryEngine
    public let acousticLocator: AcousticLocator
    public let spatialDSP: SpatialDSPRouter

    public init(
        coreAudio: CoreAudioController = CoreAudioController(),
        ddcManager: DDCDisplayManager = DDCDisplayManager()
    ) {
        self.coreAudio = coreAudio
        self.ddcManager = ddcManager
        self.discovery = DeviceDiscoveryEngine(coreAudio: coreAudio, ddcManager: ddcManager)
        self.acousticLocator = AcousticLocator(coreAudio: coreAudio, ddcManager: ddcManager)
        self.spatialDSP = SpatialDSPRouter()
    }

    // MARK: - Discovery & Snapshot

    public func detectAndReadSnapshot(probeDDC: Bool = true) -> MultiVolumeSnapshot {
        var cfg = VolumeStateStore.load()
        let disc = discovery.detectOutputs(probeDDC: probeDDC, config: cfg)

        // Ensure every controllable endpoint has anchor/custom entries initialized cleanly
        let controllable = disc.permittedEndpoints.filter { $0.isControllable }
        if !controllable.isEmpty {
            var changed = false
            for ep in controllable {
                if cfg.customLevels[ep.id] == nil {
                    cfg.customLevels[ep.id] = ep.volume
                    changed = true
                }
                if cfg.anchorLevels[ep.id] == nil {
                    cfg.anchorLevels[ep.id] = computeTargetLevel(for: ep, mode: cfg.balanceMode, allEndpoints: controllable, config: cfg)
                    changed = true
                }
            }
            if changed {
                let vals = controllable.compactMap { cfg.anchorLevels[$0.id] }
                if !vals.isEmpty {
                    cfg.anchorMaster = clampMaster(vals.max() ?? 0.60)
                }
                VolumeStateStore.save(cfg)
            }
        }

        let combinedVol = computeCombined(endpoints: disc.permittedEndpoints, config: cfg)
        let controllableActive = activeEndpoints(from: disc.permittedEndpoints)
        let combinedMuted = !controllableActive.isEmpty && controllableActive.allSatisfy { $0.isMuted }

        // Keep managed Multi-Output / Spatial Audio routing synchronized on hotplug
        // (e.g., when a Bluetooth speaker connects/disconnects) without overriding headphones.
        let defaultID = coreAudio.defaultOutputDeviceID() ?? 0
        let allOut = coreAudio.allOutputDevices()
        let isManaged = allOut.first(where: { $0.id == defaultID }).map {
            $0.uid == SpatialDriverInstaller.driverUID || $0.isAggregate
        } ?? false
        if isManaged && disc.permittedEndpoints.count >= 2 {
            _ = ensureMultiOutputDevice(switchToIt: true, forceSwitch: false)
        } else {
            syncSpatialDSPRouter(endpoints: disc.permittedEndpoints, config: cfg)
        }

        return MultiVolumeSnapshot(
            combinedVolume: combinedVol,
            combinedMuted: combinedMuted,
            endpoints: disc.permittedEndpoints,
            excludedEndpoints: disc.excludedEndpoints,
            activeOutputName: disc.activeOutputName,
            isMultiOutputActive: disc.isMultiOutputActive,
            balanceMode: cfg.balanceMode,
            discoverySummary: disc.summary
        )
    }

    /// Ensures a Multi-Output aggregate device exists when 2+ permitted outputs are connected.
    /// Leaves any existing user-created Multi-Output Device intact; otherwise creates/updates "MARC Multi-Output".
    @discardableResult
    public func ensureMultiOutputDevice(switchToIt: Bool = true, forceSwitch: Bool = false) -> AudioDeviceID? {
        let cfg = VolumeStateStore.load()
        let disc = discovery.detectOutputs(probeDDC: false, config: cfg)
        let permitted = disc.permittedEndpoints
        guard permitted.count >= 2 else { return nil }

        let defaultID = coreAudio.defaultOutputDeviceID() ?? 0
        let isOnHeadphones = disc.excludedEndpoints.contains(where: { $0.coreAudioID == defaultID })

        let allDevices = coreAudio.allOutputDevices()
        let needsDSP = cfg.spatialDSPEnabled && SpatialMatrixCalculator.requiresDSP(
            endpoints: permitted,
            config: cfg,
            coreAudio: coreAudio
        )

        // Only route through MARCAudio.driver (which exposes a loopback input stream)
        // when real-time L/R pan matrix, delay compensation, or software gain is actually needed.
        if needsDSP,
           let virtualDev = allDevices.first(where: { $0.uid == SpatialDriverInstaller.driverUID }) {
            if (forceSwitch || (switchToIt && !isOnHeadphones)) && defaultID != virtualDev.id {
                coreAudio.setDefaultOutputDevice(virtualDev.id)
            }
            if forceSwitch || !isOnHeadphones {
                syncSpatialDSPRouter(endpoints: permitted, config: cfg)
                return virtualDev.id
            }
        }

        spatialDSP.stop()

        // Only reuse an existing Audio MIDI Setup Multi-Output if it contains every currently permitted speaker
        let requiredIDs = Set(permitted.map(\.coreAudioID))
        if let userMulti = allDevices.first(where: {
            $0.isAggregate && $0.uid != CoreAudioController.marcMultiOutputUID &&
            requiredIDs.isSubset(of: Set($0.subdeviceIDs))
        }) {
            if (forceSwitch || (switchToIt && !isOnHeadphones)) && defaultID != userMulti.id {
                coreAudio.setDefaultOutputDevice(userMulti.id)
            }
            return userMulti.id
        }

        // Otherwise create or update "MARC Multi-Output" with all permitted speakers
        let subUIDs = permitted.map { $0.id }
        let primaryUID = permitted.first(where: { $0.role == .nearFieldCenter })?.id ?? permitted[0].id
        guard let marcMultiID = coreAudio.createOrUpdateMARCMultiOutput(subdeviceUIDs: subUIDs, primaryUID: primaryUID) else {
            return nil
        }
        if (forceSwitch || (switchToIt && !isOnHeadphones)) && defaultID != marcMultiID {
            coreAudio.setDefaultOutputDevice(marcMultiID)
        }
        return marcMultiID
    }

    /// Recomputes preset ratios for Flat, Stereo-Mix, and Voice across currently detected endpoints,
    /// ensures a Multi-Output Device exists for 2+ speakers, and applies the active profile.
    @discardableResult
    public func recalibrateFromDetection(syncDDC: Bool = true) -> MultiVolumeSnapshot {
        _ = ensureMultiOutputDevice(switchToIt: true, forceSwitch: false)
        var cfg = VolumeStateStore.load()
        let disc = discovery.detectOutputs(probeDDC: true, config: cfg)
        let controllable = activeEndpoints(from: disc.permittedEndpoints)

        // Populate customLevels for newly discovered devices without overwriting existing custom levels
        for ep in controllable where cfg.customLevels[ep.id] == nil {
            cfg.customLevels[ep.id] = ep.volume
        }

        let currentCombined = computeCombined(endpoints: disc.permittedEndpoints, config: cfg)
        let resolved = resolvedTargets(for: cfg.balanceMode, endpoints: controllable, fallbackCombined: currentCombined, config: &cfg)
        if !resolved.isEmpty {
            VolumeStateStore.save(cfg)
        }

        // If currently on a preset mode (not Custom), apply the newly computed ratios scaled to this mode's saved level
        if cfg.balanceMode != .custom {
            for ep in controllable {
                if let target = resolved[ep.id] {
                    writeEndpointVolume(ep, volume: target, syncDDC: syncDDC)
                }
            }
            return detectAndReadSnapshot(probeDDC: true)
        }

        let combinedVol = computeCombined(endpoints: disc.permittedEndpoints, config: cfg)
        let combinedMuted = !controllable.isEmpty && controllable.allSatisfy { $0.isMuted }
        return MultiVolumeSnapshot(
            combinedVolume: combinedVol,
            combinedMuted: combinedMuted,
            endpoints: disc.permittedEndpoints,
            excludedEndpoints: disc.excludedEndpoints,
            activeOutputName: disc.activeOutputName,
            isMultiOutputActive: disc.isMultiOutputActive,
            balanceMode: cfg.balanceMode,
            discoverySummary: disc.summary
        )
    }

    // MARK: - Role-Based Mix Ratios

    public func computePresetLevels(
        for mode: BalanceMode,
        endpoints: [AudioEndpoint],
        fallbackLevel: Double,
        config: SharedVolumeConfig
    ) -> [String: Double] {
        let controllable = endpoints.filter { $0.isControllable }
        guard !controllable.isEmpty else { return [:] }

        var result: [String: Double] = [:]
        for ep in controllable {
            result[ep.id] = computeTargetLevel(for: ep, mode: mode, allEndpoints: controllable, fallbackLevel: fallbackLevel, config: config)
        }
        return result
    }

    private func computeTargetLevel(
        for ep: AudioEndpoint,
        mode: BalanceMode,
        allEndpoints: [AudioEndpoint],
        fallbackLevel: Double = 0.60,
        config: SharedVolumeConfig
    ) -> Double {
        let hasExternalFullRange = allEndpoints.contains { $0.role == .externalFullRange }
        let hasBuiltInCenter = allEndpoints.contains { $0.role == .nearFieldCenter }
        let placement = config.spatialPlacements[ep.id] ?? .default

        // Check if any controllable speaker is explicitly placed at Center (useful for Voice routing)
        let centeredSpeakerIDs = Set(allEndpoints.filter {
            (config.spatialPlacements[$0.id]?.direction ?? .center).isCenteredHorizontally
        }.map { $0.id })

        let base: Double
        switch mode {
        case .flat:
            base = clamp01(fallbackLevel)

        case .stereoMix:
            if hasExternalFullRange {
                switch ep.role {
                case .externalFullRange: base = 0.75
                case .displayStereo:     base = 0.45
                case .bluetoothSpeaker:  base = 0.55
                case .nearFieldCenter:   base = 0.30
                }
            } else {
                switch ep.role {
                case .nearFieldCenter:   base = 0.75
                case .displayStereo:     base = 0.45
                case .bluetoothSpeaker:  base = 0.55
                case .externalFullRange: base = 0.75
                }
            }

        case .voice:
            // Prefer centered near-field speaker; if Mac was moved Left/Right while Display is Center, favor Center!
            if !centeredSpeakerIDs.isEmpty && centeredSpeakerIDs.count < allEndpoints.count {
                base = centeredSpeakerIDs.contains(ep.id) ? 0.80 : 0.22
            } else if hasBuiltInCenter {
                switch ep.role {
                case .nearFieldCenter:   base = 0.80
                case .displayStereo:     base = 0.20
                case .externalFullRange: base = 0.25
                case .bluetoothSpeaker:  base = 0.20
                }
            } else if hasExternalFullRange {
                let firstExtID = allEndpoints.first(where: { $0.role == .externalFullRange })?.id
                base = (ep.id == firstExtID) ? 0.80 : 0.25
            } else {
                base = 0.65
            }

        case .custom:
            return clamp01(config.customLevels[ep.id] ?? ep.volume)
        }

        // Up / Down / Center preserve exact preset levels (75% / 45%)
        var adjusted = base
        if (placement.direction == .left || placement.direction == .right),
           mode == .stereoMix && !centeredSpeakerIDs.isEmpty {
            adjusted -= 0.05
        }
        return clamp01(adjusted)
    }

    // MARK: - Mapping Math

    public func mapMasterToDevice(
        master: Double,
        anchorMaster: Double,
        anchorDevice: Double,
        topDevice: Double = 1.0
    ) -> Double {
        let m = clamp01(master)
        let aM = clamp01(anchorMaster)
        let aD = clamp01(anchorDevice)
        let top = clamp01(max(topDevice, aD))

        if aM <= 0.001 { return m }
        if aM >= 0.999 { return m * aD }
        if m <= aM {
            return clamp01(aD * (m / aM))
        } else {
            return clamp01(aD + (top - aD) * ((m - aM) / (1.0 - aM)))
        }
    }

    /// Computes each endpoint's linear scale ratio relative to the loudest anchored speaker
    /// so presets (Stereo-Mix 75:45, Voice 80:20, Custom) keep their exact mix all the way to 100%.
    private func proportionalRatios(for endpoints: [AudioEndpoint], config: SharedVolumeConfig) -> [String: Double] {
        guard config.balanceMode != .flat else {
            return Dictionary(uniqueKeysWithValues: endpoints.map { ($0.id, 1.0) })
        }
        let anchors = endpoints.map { ($0.id, clamp01(config.anchorLevels[$0.id] ?? $0.volume)) }
        let maxAnchor = anchors.map(\.1).max() ?? 0.0
        guard maxAnchor > 0.001 else {
            return Dictionary(uniqueKeysWithValues: endpoints.map { ($0.id, 1.0) })
        }
        return Dictionary(uniqueKeysWithValues: anchors.map { ($0.0, clamp01($0.1 / maxAnchor)) })
    }

    public func computeCombined(endpoints: [AudioEndpoint], config: SharedVolumeConfig) -> Double {
        let active = activeEndpoints(from: endpoints)
        guard !active.isEmpty else { return 0.0 }

        let ratios = proportionalRatios(for: active, config: config)
        let ratioSum = active.reduce(0.0) { $0 + (ratios[$1.id] ?? 1.0) }
        guard ratioSum > 0.001 else {
            let sum = active.reduce(0.0) { $0 + $1.volume }
            return clamp01(sum / Double(active.count))
        }
        let volSum = active.reduce(0.0) { $0 + $1.volume }
        return clamp01(volSum / ratioSum)
    }

    // MARK: - Combined & Mode Controls

    @discardableResult
    public func setCombinedVolume(
        _ target: Double,
        endpoints: [AudioEndpoint],
        syncDDC: Bool = false,
        persistModeLevel: Bool = true
    ) -> [String: Double] {
        let m = clamp01(target)
        var cfg = VolumeStateStore.load()
        let active = activeEndpoints(from: endpoints)
        let ratios = proportionalRatios(for: active, config: cfg)
        var applied: [String: Double] = [:]

        for ep in active {
            let devTarget = clamp01(m * (ratios[ep.id] ?? 1.0))
            applied[ep.id] = devTarget
            writeEndpointVolume(ep, volume: devTarget, syncDDC: syncDDC)
            if m > 0.001 && ep.isMuted {
                writeEndpointMute(ep, muted: false, syncDDC: syncDDC)
            }
        }

        if persistModeLevel {
            if cfg.balanceMode == .custom {
                for (id, val) in applied {
                    cfg.customLevels[id] = val
                    cfg.anchorLevels[id] = val
                }
                if !applied.isEmpty {
                    cfg.anchorMaster = clampMaster(applied.values.max() ?? 0.60)
                }
            } else {
                cfg.modeCombinedLevels[cfg.balanceMode.rawValue] = m
            }
            VolumeStateStore.save(cfg)
        }
        return applied
    }

    public func setCombinedMute(_ muted: Bool, endpoints: [AudioEndpoint], syncDDC: Bool = false) {
        for ep in activeEndpoints(from: endpoints) {
            writeEndpointMute(ep, muted: muted, syncDDC: syncDDC)
        }
    }

    public func restoreEndpointVolumes(_ volumes: [String: Double], endpoints: [AudioEndpoint], syncDDC: Bool = false) {
        for ep in activeEndpoints(from: endpoints) {
            if let vol = volumes[ep.id] {
                writeEndpointVolume(ep, volume: clamp01(vol), syncDDC: syncDDC)
            }
        }
    }

    private func resolvedTargets(
        for mode: BalanceMode,
        endpoints: [AudioEndpoint],
        fallbackCombined: Double,
        config: inout SharedVolumeConfig
    ) -> [String: Double] {
        let presetAnchors = computePresetLevels(for: mode, endpoints: endpoints, fallbackLevel: fallbackCombined, config: config)
        for (id, val) in presetAnchors {
            config.anchorLevels[id] = clamp01(val)
        }
        guard !presetAnchors.isEmpty else { return [:] }

        let maxAnchor = presetAnchors.values.max() ?? 0.60
        config.anchorMaster = clampMaster(maxAnchor)

        if mode == .custom {
            return presetAnchors
        }

        let targetCombined: Double
        if let saved = config.modeCombinedLevels[mode.rawValue] {
            targetCombined = clamp01(saved)
        } else {
            targetCombined = clamp01(maxAnchor)
            config.modeCombinedLevels[mode.rawValue] = targetCombined
        }

        if mode == .flat {
            return Dictionary(uniqueKeysWithValues: endpoints.map { ($0.id, targetCombined) })
        }

        let ratios = proportionalRatios(for: endpoints, config: config)
        return Dictionary(uniqueKeysWithValues: endpoints.map { ($0.id, clamp01(targetCombined * (ratios[$0.id] ?? 1.0))) })
    }

    @discardableResult
    public func applyBalanceMode(
        _ mode: BalanceMode,
        endpoints: [AudioEndpoint],
        currentCombined: Double,
        syncDDC: Bool = false
    ) -> [String: Double] {
        var cfg = VolumeStateStore.load()
        let active = activeEndpoints(from: endpoints)
        let previousMode = cfg.balanceMode
        if previousMode != mode && previousMode != .custom {
            cfg.modeCombinedLevels[previousMode.rawValue] = clamp01(currentCombined)
        }
        cfg.balanceMode = mode

        let targets = resolvedTargets(for: mode, endpoints: active, fallbackCombined: currentCombined, config: &cfg)
        VolumeStateStore.save(cfg)

        for ep in active {
            if let val = targets[ep.id] {
                writeEndpointVolume(ep, volume: val, syncDDC: syncDDC)
                if val > 0.001 && ep.isMuted {
                    writeEndpointMute(ep, muted: false, syncDDC: syncDDC)
                }
            }
        }
        applySpatialBalance(endpoints: active, config: cfg)
        return targets
    }

    // MARK: - Spatial Placement & L/R Balance

    public func setSpatialMode(_ mode: SpatialArrangementMode) {
        var cfg = VolumeStateStore.load()
        cfg.spatialMode = mode
        VolumeStateStore.save(cfg)
    }

    @discardableResult
    public func setSpatialPlacementsBatch(
        _ updates: [String: SpatialPlacement],
        endpoints: [AudioEndpoint],
        currentCombined: Double,
        syncDDC: Bool = false
    ) -> [String: Double] {
        var cfg = VolumeStateStore.load()
        for (id, placement) in updates {
            cfg.spatialPlacements[id] = placement
        }
        VolumeStateStore.save(cfg)

        let active = activeEndpoints(from: endpoints)
        applySpatialBalance(endpoints: active, config: cfg)
        if cfg.balanceMode != .custom {
            return applyBalanceMode(cfg.balanceMode, endpoints: active, currentCombined: currentCombined, syncDDC: syncDDC)
        }
        return [:]
    }

    @discardableResult
    public func setSpatialPlacement(
        endpointID: String,
        placement: SpatialPlacement,
        endpoints: [AudioEndpoint],
        currentCombined: Double,
        syncDDC: Bool = false
    ) -> [String: Double] {
        var cfg = VolumeStateStore.load()
        cfg.spatialPlacements[endpointID] = placement
        VolumeStateStore.save(cfg)

        let active = activeEndpoints(from: endpoints)
        applySpatialBalance(endpoints: active, config: cfg)
        if cfg.balanceMode != .custom {
            return applyBalanceMode(cfg.balanceMode, endpoints: active, currentCombined: currentCombined, syncDDC: syncDDC)
        }
        return [:]
    }

    @discardableResult
    public func applyAcousticScanResults(
        _ report: AcousticScanReport,
        endpoints: [AudioEndpoint],
        currentCombined: Double,
        syncDDC: Bool = false
    ) -> [String: Double] {
        var cfg = VolumeStateStore.load()
        cfg.spatialMode = .automatic
        for res in report.results {
            cfg.spatialPlacements[res.endpointID] = res.placement
        }
        VolumeStateStore.save(cfg)

        let active = activeEndpoints(from: endpoints)
        applySpatialBalance(endpoints: active, config: cfg)
        if cfg.balanceMode != .custom {
            return applyBalanceMode(cfg.balanceMode, endpoints: active, currentCombined: currentCombined, syncDDC: syncDDC)
        }
        return [:]
    }

    /// Adjusts Left/Right stereo balance on CoreAudio balance-capable devices, or updates live SpatialDSPRouter routes when virtual driver is active.
    public func applySpatialBalance(endpoints: [AudioEndpoint], config: SharedVolumeConfig) {
        let active = activeEndpoints(from: endpoints)
        guard !active.isEmpty else {
            spatialDSP.stop()
            return
        }

        // Automatically switch between MARC Spatial Audio and direct Multi-Output when DSP necessity changes
        let allDevices = coreAudio.allOutputDevices()
        let defaultID = coreAudio.defaultOutputDeviceID() ?? 0
        let isManagedOutput = allDevices.first(where: { $0.id == defaultID }).map {
            $0.uid == SpatialDriverInstaller.driverUID || $0.isAggregate
        } ?? false
        if isManagedOutput && active.count >= 2 {
            _ = ensureMultiOutputDevice(switchToIt: true, forceSwitch: false)
        }

        if syncSpatialDSPRouter(endpoints: active, config: config) {
            // Virtual DSP handles L/R panning & delay compensation cleanly; keep CoreAudio device balance centered
            for ep in active where ep.controlKind == .coreAudio {
                if coreAudio.supportsBalance(deviceID: ep.coreAudioID) {
                    coreAudio.setBalance(deviceID: ep.coreAudioID, balance: 0.50, baseVolume: ep.volume)
                }
            }
            return
        }

        // Fallback when virtual driver is not installed/active: use CoreAudio hardware balance directly
        let netPan = active.reduce(0.0) { acc, ep in
            let p = config.spatialPlacements[ep.id] ?? .default
            return acc + p.direction.panX
        } / Double(active.count)

        for ep in active where ep.controlKind == .coreAudio {
            guard coreAudio.supportsBalance(deviceID: ep.coreAudioID) else { continue }
            let p = config.spatialPlacements[ep.id] ?? .default
            let targetBalance: Double
            if p.direction == .left {
                targetBalance = 0.25
            } else if p.direction == .right {
                targetBalance = 0.75
            } else {
                targetBalance = min(max(0.50 - netPan * 0.25, 0.15), 0.85)
            }
            coreAudio.setBalance(deviceID: ep.coreAudioID, balance: targetBalance, baseVolume: ep.volume)
        }
    }

    private func fallbackFromVirtualDeviceIfNeeded(virtualID: AudioDeviceID, endpoints: [AudioEndpoint]) {
        guard coreAudio.defaultOutputDeviceID() == virtualID else { return }
        let permitted = endpoints.filter { $0.isIncluded && $0.coreAudioID != 0 }
        let allDevices = coreAudio.allOutputDevices()
        if permitted.count >= 2 {
            let requiredIDs = Set(permitted.map(\.coreAudioID))
            if let userMulti = allDevices.first(where: {
                $0.isAggregate && $0.uid != CoreAudioController.marcMultiOutputUID &&
                requiredIDs.isSubset(of: Set($0.subdeviceIDs))
            }) {
                coreAudio.setDefaultOutputDevice(userMulti.id)
                return
            }
            let subUIDs = permitted.map { $0.id }
            let primaryUID = permitted.first(where: { $0.role == .nearFieldCenter })?.id ?? permitted[0].id
            if let marcMultiID = coreAudio.createOrUpdateMARCMultiOutput(subdeviceUIDs: subUIDs, primaryUID: primaryUID) {
                coreAudio.setDefaultOutputDevice(marcMultiID)
                return
            }
        }
        if let first = permitted.first {
            coreAudio.setDefaultOutputDevice(first.coreAudioID)
        }
    }

    @discardableResult
    public func syncSpatialDSPRouter(endpoints: [AudioEndpoint], config: SharedVolumeConfig) -> Bool {
        let virtualID = SpatialDriverInstaller.virtualDeviceID(coreAudio: coreAudio)
        guard config.spatialDSPEnabled,
              SpatialMatrixCalculator.requiresDSP(endpoints: endpoints, config: config, coreAudio: coreAudio),
              let virtualID else {
            spatialDSP.stop()
            if let virtualID {
                fallbackFromVirtualDeviceIfNeeded(virtualID: virtualID, endpoints: endpoints)
            }
            return false
        }
        let defaultID = coreAudio.defaultOutputDeviceID() ?? 0
        guard defaultID == virtualID else {
            spatialDSP.stop()
            return false
        }
        let routes = SpatialMatrixCalculator.computeRoutes(
            endpoints: endpoints,
            config: config,
            coreAudio: coreAudio
        )
        guard !routes.isEmpty else {
            spatialDSP.stop()
            fallbackFromVirtualDeviceIfNeeded(virtualID: virtualID, endpoints: endpoints)
            return false
        }
        return spatialDSP.configureAndStart(virtualDeviceID: virtualID, routes: routes)
    }

    // MARK: - Individual Endpoint Controls (Custom Mode)

    public func setEndpointVolume(
        _ ep: AudioEndpoint,
        volume: Double,
        allEndpoints: [AudioEndpoint],
        syncDDC: Bool = false
    ) {
        let v = clamp01(volume)
        writeEndpointVolume(ep, volume: v, syncDDC: syncDDC)
        if v > 0.001 && ep.isMuted {
            writeEndpointMute(ep, muted: false, syncDDC: syncDDC)
        }

        var cfg = VolumeStateStore.load()
        cfg.customLevels[ep.id] = v
        cfg.anchorLevels[ep.id] = v
        let active = activeEndpoints(from: allEndpoints)
        for other in active where other.id != ep.id {
            if cfg.customLevels[other.id] == nil { cfg.customLevels[other.id] = other.volume }
            if cfg.anchorLevels[other.id] == nil { cfg.anchorLevels[other.id] = other.volume }
        }
        let activeVals = active.map { $0.id == ep.id ? v : ($0.volume) }
        if !activeVals.isEmpty {
            cfg.anchorMaster = clampMaster(activeVals.max() ?? 0.60)
        }
        VolumeStateStore.save(cfg)
    }

    public func setEndpointMute(_ ep: AudioEndpoint, muted: Bool, syncDDC: Bool = false) {
        writeEndpointMute(ep, muted: muted, syncDDC: syncDDC)
    }

    public func setEndpointOverride(id: String, include: Bool) {
        var cfg = VolumeStateStore.load()
        if include {
            cfg.forceIncludedIDs.insert(id)
            cfg.forceExcludedIDs.remove(id)
        } else {
            cfg.forceExcludedIDs.insert(id)
            cfg.forceIncludedIDs.remove(id)
        }
        VolumeStateStore.save(cfg)
    }

    // MARK: - Low-Level Endpoint Dispatch

    private func writeEndpointVolume(_ ep: AudioEndpoint, volume: Double, syncDDC: Bool) {
        switch ep.controlKind {
        case .coreAudio:
            coreAudio.setVolume(deviceID: ep.coreAudioID, volume: volume)
        case .ddc:
            guard let key = ep.ddcKey else { return }
            if syncDDC {
                ddcManager.setVolumeSync(forKey: key, normalized: volume)
            } else {
                ddcManager.scheduleVolume(forKey: key, normalized: volume)
            }
        case .unsupported:
            break
        }
    }

    private func writeEndpointMute(_ ep: AudioEndpoint, muted: Bool, syncDDC: Bool) {
        switch ep.controlKind {
        case .coreAudio:
            coreAudio.setMute(deviceID: ep.coreAudioID, muted: muted)
        case .ddc:
            guard let key = ep.ddcKey else { return }
            if syncDDC {
                ddcManager.setMuteSync(forKey: key, muted: muted)
            } else {
                ddcManager.scheduleMute(forKey: key, muted: muted)
            }
        case .unsupported:
            break
        }
    }

    private func activeEndpoints(from endpoints: [AudioEndpoint]) -> [AudioEndpoint] {
        let controllable = endpoints.filter { $0.isControllable }
        let inMulti = controllable.filter { $0.inActiveMultiOutput }
        return inMulti.isEmpty ? controllable : inMulti
    }

    private func clamp01(_ v: Double) -> Double {
        min(max(v, 0.0), 1.0)
    }

    private func clampMaster(_ v: Double) -> Double {
        min(max(v, 0.05), 0.95)
    }
}
