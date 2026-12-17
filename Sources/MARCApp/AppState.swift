import Foundation
import SwiftUI
import AppKit
import Combine
import CoreAudio
import ServiceManagement
import MARCCore

public enum ShortcutActionID: String, CaseIterable, Codable, Identifiable {
    case combinedUp
    case combinedDown
    case combinedMute
    case macUp
    case macDown
    case macMute
    case desktopUp
    case desktopDown
    case desktopMute

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .combinedUp: return "Combined Up"
        case .combinedDown: return "Combined Down"
        case .combinedMute: return "Combined Mute"
        case .macUp: return "Mac mini Up"
        case .macDown: return "Mac mini Down"
        case .macMute: return "Mac mini Mute"
        case .desktopUp: return "Display Up"
        case .desktopDown: return "Display Down"
        case .desktopMute: return "Display Mute"
        }
    }
}

public struct KeyCombo: Codable, Equatable {
    public var keyCode: UInt32
    public var modifiers: UInt32

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }
}

@MainActor
public final class AppState: ObservableObject {
    @Published public var combinedVolume: Double = 0.60
    @Published public var combinedMuted: Bool = false
    @Published public var isPowerOn: Bool = true

    @Published public var endpoints: [AudioEndpoint] = []
    @Published public var excludedEndpoints: [AudioEndpoint] = []
    @Published public var discoverySummary: String = ""
    @Published public var isDetecting: Bool = false

    @Published public var activeOutputName: String = "Multi-Output Device"
    @Published public var isMultiOutputActive: Bool = true
    @Published public var outputDevices: [AudioDeviceInfo] = []
    @Published public var defaultOutputID: AudioDeviceID = 0

    @Published public var balanceMode: BalanceMode = .stereoMix
    @Published public var popoverSize: CGSize = CGSize(width: 440, height: 435)
    @Published public var faderHeight: CGFloat = 152
    @Published public var showHiddenDevices: Bool = false {
        didSet {
            if oldValue != showHiddenDevices {
                updatePopoverSize(for: lastScreen)
            }
        }
    }
    @Published public var spatialMode: SpatialArrangementMode = .manual
    @Published public var spatialPlacements: [String: SpatialPlacement] = [:]
    @Published public var isAcousticScanning: Bool = false
    @Published public var acousticStatusMessage: String = ""
    @Published public var availableMicLabel: String = "Checking microphone…"
    @Published public var spatialDriverInstalled: Bool = false
    @Published public var spatialDriverUpdateAvailable: Bool = false
    @Published public var spatialDSPEnabled: Bool = true
    @Published public var spatialDSPActive: Bool = false
    @Published public var spatialDSPStandby: Bool = false
    @Published public var spatialDSPNeedsRouting: Bool = false
    @Published public var isInstallingDriver: Bool = false
    @Published public var driverStatusMessage: String = ""

    @Published public var magicKeysEnabled: Bool = true
    @Published public var magicKeysOnlyForMultiOutput: Bool = true
    @Published public var accessibilityGranted: Bool = false
    @Published public var mediaKeyTapActive: Bool = false {
        didSet {
            if oldValue != mediaKeyTapActive {
                updatePopoverSize(for: lastScreen)
            }
        }
    }
    @Published public var launchAtLogin: Bool = false
    @Published public var showHUD: Bool = true
    @Published public var bindings: [ShortcutActionID: KeyCombo] = [:]

    public let engine = CombinedVolumeEngine()
    private var ddcRefreshTimer: Timer?
    private var distributedObserver: NSObjectProtocol?
    private var accessibilityObserver: NSObjectProtocol?
    private var isDraggingCombined = false
    private var draggingEndpointID: String?
    private var preStandbyVolumes: [String: Double] = [:]
    private var stateEpoch: Int = 0
    private var ddcPostToggleWorkItem: DispatchWorkItem?
    private weak var lastScreen: NSScreen?
    private var lastSyncedVirtualVolume: Double?
    private var lastSyncedVirtualMuted: Bool?

    private let defaults = UserDefaults.standard
    private let bindingsKey = "com.srilok.marc.bindings"
    private let magicKeysKey = "com.srilok.marc.magicKeysEnabled"
    private let magicKeysMultiOnlyKey = "com.srilok.marc.magicKeysOnlyForMultiOutput"
    private let showHUDKey = "com.srilok.marc.showHUD"

    public init() {
        updatePopoverSize(for: NSScreen.main ?? NSScreen.screens.first)
        loadPreferences()
        setupCoreAudioCallbacks()
        setupDistributedNotifications()
        ensureMultiOutputThenRefresh()
        checkAccessibility()
        refreshLaunchAtLogin()
    }

    deinit {
        if let obs = distributedObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
        if let axObs = accessibilityObserver {
            DistributedNotificationCenter.default().removeObserver(axObs)
        }
    }

    // MARK: - Refresh & Detection

    public func refreshAll(probeDDC: Bool = true) {
        outputDevices = engine.coreAudio.allOutputDevices()
        defaultOutputID = engine.coreAudio.defaultOutputDeviceID() ?? 0
        refreshInputStatus()

        if !probeDDC {
            let snapFast = engine.detectAndReadSnapshot(probeDDC: false)
            applySnapshot(snapFast, preserveDDC: true)
            return
        }

        let eng = engine
        let capturedEpoch = stateEpoch
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let snap = eng.detectAndReadSnapshot(probeDDC: true)
            Task { @MainActor in
                guard let self, self.stateEpoch == capturedEpoch else { return }
                self.applySnapshot(snap, preserveDDC: false)
            }
        }
    }

    public func detectAudioOutputs() {
        guard !isDetecting else { return }
        isDetecting = true
        let eng = engine
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let snap = eng.recalibrateFromDetection(syncDDC: true)
            Task { @MainActor in
                guard let self else { return }
                self.isDetecting = false
                self.applySnapshot(snap, preserveDDC: false)
            }
        }
    }

    private func ensureMultiOutputThenRefresh() {
        let eng = engine
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // On first launch, only auto-create/switch if no Multi-Output exists yet and user isn't on headphones
            let existingMulti = eng.coreAudio.findMultiOutputDevice()
            if existingMulti == nil {
                _ = eng.ensureMultiOutputDevice(switchToIt: true, forceSwitch: false)
            }
            let snap = eng.detectAndReadSnapshot(probeDDC: true)
            Task { @MainActor in
                guard let self else { return }
                self.outputDevices = eng.coreAudio.allOutputDevices()
                self.defaultOutputID = eng.coreAudio.defaultOutputDeviceID() ?? 0
                self.applySnapshot(snap, preserveDDC: false)
            }
        }
    }

    public func routeToMultiOutput() {
        let eng = engine
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = eng.ensureMultiOutputDevice(switchToIt: true, forceSwitch: true)
            let snap = eng.detectAndReadSnapshot(probeDDC: true)
            Task { @MainActor in
                guard let self else { return }
                self.outputDevices = eng.coreAudio.allOutputDevices()
                self.defaultOutputID = eng.coreAudio.defaultOutputDeviceID() ?? 0
                self.applySnapshot(snap, preserveDDC: false)
            }
        }
    }

    public func toggleEndpointOverride(id: String, include: Bool) {
        engine.setEndpointOverride(id: id, include: include)
        detectAudioOutputs()
    }

    private func applySnapshot(_ snap: MultiVolumeSnapshot, preserveDDC: Bool) {
        activeOutputName = snap.activeOutputName
        isMultiOutputActive = snap.isMultiOutputActive
        balanceMode = snap.balanceMode
        excludedEndpoints = snap.excludedEndpoints
        if !snap.discoverySummary.isEmpty && (!preserveDDC || discoverySummary.isEmpty) {
            discoverySummary = snap.discoverySummary
        }

        var merged = snap.endpoints.map { ep -> AudioEndpoint in
            // Monitors such as BenQ MA270U can report 0 volume while muted over DDC; preserve remembered non-zero volume.
            if (ep.isMuted || !isPowerOn), ep.volume <= 0.001, let saved = preStandbyVolumes[ep.id], saved > 0.001 {
                let raw = ep.maxDDCVolume.map { Int(round(saved * Double(max($0, 1)))) }
                return AudioEndpoint(
                    id: ep.id,
                    coreAudioID: ep.coreAudioID,
                    ddcKey: ep.ddcKey,
                    name: ep.name,
                    role: ep.role,
                    controlKind: ep.controlKind,
                    transportLabel: ep.transportLabel,
                    isHeadphone: ep.isHeadphone,
                    exclusionReason: ep.exclusionReason,
                    isIncluded: ep.isIncluded,
                    volume: saved,
                    rawDDCVolume: raw,
                    maxDDCVolume: ep.maxDDCVolume,
                    isMuted: ep.isMuted,
                    inActiveMultiOutput: ep.inActiveMultiOutput
                )
            }
            return ep
        }
        if preserveDDC {
            let existingByID = Dictionary(uniqueKeysWithValues: endpoints.map { ($0.id, $0) })
            merged = merged.map { ep in
                if ep.controlKind == .unsupported,
                   let prev = existingByID[ep.id],
                   case .ddc = prev.controlKind {
                    var copy = ep
                    copy = AudioEndpoint(
                        id: ep.id,
                        coreAudioID: ep.coreAudioID,
                        ddcKey: prev.ddcKey,
                        name: ep.name,
                        role: ep.role,
                        controlKind: prev.controlKind,
                        transportLabel: ep.transportLabel,
                        isHeadphone: ep.isHeadphone,
                        exclusionReason: ep.exclusionReason,
                        isIncluded: ep.isIncluded,
                        volume: prev.volume,
                        rawDDCVolume: prev.rawDDCVolume,
                        maxDDCVolume: prev.maxDDCVolume,
                        isMuted: prev.isMuted,
                        inActiveMultiOutput: ep.inActiveMultiOutput
                    )
                    return copy
                }
                return ep
            }
        }

        if !isDraggingCombined && draggingEndpointID == nil {
            endpoints = merged
            var observedIDs = merged.filter { $0.controlKind == .coreAudio }.map { $0.coreAudioID }
            if let virtualID = SpatialDriverInstaller.virtualDeviceID(coreAudio: engine.coreAudio) {
                observedIDs.append(virtualID)
            }
            engine.coreAudio.startObserving(deviceIDs: observedIDs)
            recomputeCombinedDisplay()
            if let virtualID = SpatialDriverInstaller.virtualDeviceID(coreAudio: engine.coreAudio),
               defaultOutputID == virtualID,
               lastSyncedVirtualVolume == nil {
                syncVirtualDeviceState(volume: combinedVolume, muted: combinedMuted)
            }
        }
        refreshSpatialDriverStatus()
        updatePopoverSize(for: lastScreen)
    }

    private func recomputeCombinedDisplay() {
        guard !isDraggingCombined else { return }
        let cfg = VolumeStateStore.load()
        combinedVolume = engine.computeCombined(endpoints: endpoints, config: cfg)
        let active = activeEndpoints()
        combinedMuted = !active.isEmpty && active.allSatisfy { $0.isMuted }
        if !combinedMuted && !isPowerOn {
            isPowerOn = true
        }
    }

    private func activeEndpoints() -> [AudioEndpoint] {
        let controllable = endpoints.filter { $0.isControllable }
        let inMulti = controllable.filter { $0.inActiveMultiOutput }
        return inMulti.isEmpty ? controllable : inMulti
    }

    public func setPopoverOpen(_ open: Bool) {
        ddcRefreshTimer?.invalidate()
        ddcRefreshTimer = nil
        if open {
            refreshAll(probeDDC: true)
            checkAccessibility()
            if magicKeysEnabled && !mediaKeyTapActive && accessibilityGranted {
                HotkeyManager.shared.updateMediaKeyTap(enabled: true)
            }
            updatePopoverSize(for: lastScreen)
            ddcRefreshTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshAll(probeDDC: true)
                }
            }
        }
    }

    // MARK: - Interactive Slider Controls

    public func setCombinedSlider(_ value: Double, isEditing: Bool) {
        stateEpoch += 1
        ddcPostToggleWorkItem?.cancel()
        isDraggingCombined = isEditing
        let clamped = min(max(value, 0.0), 1.0)
        combinedVolume = clamped
        if clamped > 0.001 {
            combinedMuted = false
            isPowerOn = true
        }

        let applied = engine.setCombinedVolume(clamped, endpoints: endpoints, syncDDC: false, persistModeLevel: !isEditing)
        syncVirtualDeviceState(volume: clamped, muted: combinedMuted)
        for idx in endpoints.indices {
            let id = endpoints[idx].id
            if let newVol = applied[id] {
                endpoints[idx].volume = newVol
                if newVol > 0.001 {
                    preStandbyVolumes[id] = newVol
                }
                if let maxDDC = endpoints[idx].maxDDCVolume {
                    endpoints[idx].rawDDCVolume = Int(round(newVol * Double(max(maxDDC, 1))))
                }
                if clamped > 0.001 {
                    endpoints[idx].isMuted = false
                }
            }
        }
    }

    public func toggleCombinedMute() {
        applyMuteTransition(muted: !combinedMuted, updatePowerState: !combinedMuted ? true : isPowerOn)
    }

    public func performPowerHaptic() {
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }

    public func togglePower() {
        let nextPower = !isPowerOn
        applyMuteTransition(muted: !nextPower, updatePowerState: nextPower)
    }

    private func applyMuteTransition(muted: Bool, updatePowerState: Bool) {
        stateEpoch += 1
        ddcPostToggleWorkItem?.cancel()

        isPowerOn = updatePowerState
        combinedMuted = muted
        let activeIDs = Set(activeEndpoints().map { $0.id })

        if muted {
            for ep in endpoints where activeIDs.contains(ep.id) {
                if ep.volume > 0.001 || preStandbyVolumes[ep.id] == nil {
                    preStandbyVolumes[ep.id] = ep.volume
                }
            }
            for idx in endpoints.indices where activeIDs.contains(endpoints[idx].id) {
                endpoints[idx].isMuted = true
            }
            engine.setCombinedMute(true, endpoints: endpoints, syncDDC: false)
        } else {
            var volumesToRestore: [String: Double] = [:]
            for idx in endpoints.indices where activeIDs.contains(endpoints[idx].id) {
                let id = endpoints[idx].id
                let restoredVol: Double
                if endpoints[idx].volume > 0.001 {
                    restoredVol = endpoints[idx].volume
                } else if let saved = preStandbyVolumes[id], saved > 0.001 {
                    restoredVol = saved
                } else {
                    restoredVol = 0.0
                }
                endpoints[idx].volume = restoredVol
                endpoints[idx].isMuted = false
                if let maxDDC = endpoints[idx].maxDDCVolume {
                    endpoints[idx].rawDDCVolume = Int(round(restoredVol * Double(max(maxDDC, 1))))
                }
                if restoredVol > 0.001 {
                    preStandbyVolumes[id] = restoredVol
                    volumesToRestore[id] = restoredVol
                }
            }

            engine.setCombinedMute(false, endpoints: endpoints, syncDDC: false)
            if !volumesToRestore.isEmpty {
                engine.restoreEndpointVolumes(volumesToRestore, endpoints: endpoints, syncDDC: false)
            }
            recomputeCombinedDisplay()

            // Settle pass after rapid toggling so displays with slow DDC firmware (e.g. BenQ MA270U) lock in volume cleanly
            let epochAtSchedule = stateEpoch
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.stateEpoch == epochAtSchedule, self.isPowerOn, !self.combinedMuted else { return }
                self.engine.setCombinedMute(false, endpoints: self.endpoints, syncDDC: false)
                if !volumesToRestore.isEmpty {
                    self.engine.restoreEndpointVolumes(volumesToRestore, endpoints: self.endpoints, syncDDC: false)
                }
            }
            ddcPostToggleWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
        }
        _ = engine.syncSpatialDSPRouter(endpoints: endpoints, config: VolumeStateStore.load())
        syncVirtualDeviceState(volume: combinedVolume, muted: muted)
        refreshSpatialDriverStatus()
    }

    public func setEndpointSlider(id: String, value: Double, isEditing: Bool) {
        guard balanceMode.allowsIndividualControl else { return }
        stateEpoch += 1
        ddcPostToggleWorkItem?.cancel()
        draggingEndpointID = isEditing ? id : nil
        guard let idx = endpoints.firstIndex(where: { $0.id == id }) else { return }

        let clamped = min(max(value, 0.0), 1.0)
        endpoints[idx].volume = clamped
        if clamped > 0.001 {
            preStandbyVolumes[id] = clamped
        }
        if let maxDDC = endpoints[idx].maxDDCVolume {
            endpoints[idx].rawDDCVolume = Int(round(clamped * Double(max(maxDDC, 1))))
        }
        if clamped > 0.001 {
            endpoints[idx].isMuted = false
        }

        engine.setEndpointVolume(endpoints[idx], volume: clamped, allEndpoints: endpoints, syncDDC: false)
        _ = engine.syncSpatialDSPRouter(endpoints: endpoints, config: VolumeStateStore.load())
        recomputeCombinedDisplay()
        syncVirtualDeviceState(volume: combinedVolume, muted: combinedMuted)
        refreshSpatialDriverStatus()
    }

    public func toggleEndpointMute(id: String) {
        guard balanceMode.allowsIndividualControl else { return }
        guard let idx = endpoints.firstIndex(where: { $0.id == id }) else { return }

        let next = !endpoints[idx].isMuted
        endpoints[idx].isMuted = next
        engine.setEndpointMute(endpoints[idx], muted: next, syncDDC: false)
        _ = engine.syncSpatialDSPRouter(endpoints: endpoints, config: VolumeStateStore.load())
        recomputeCombinedDisplay()
        syncVirtualDeviceState(volume: combinedVolume, muted: combinedMuted)
        refreshSpatialDriverStatus()
    }

    public func setBalanceMode(_ mode: BalanceMode) {
        stateEpoch += 1
        ddcPostToggleWorkItem?.cancel()
        balanceMode = mode
        let applied = engine.applyBalanceMode(mode, endpoints: endpoints, currentCombined: combinedVolume, syncDDC: false)
        for idx in endpoints.indices {
            let id = endpoints[idx].id
            if let val = applied[id] {
                endpoints[idx].volume = val
                if let maxDDC = endpoints[idx].maxDDCVolume {
                    endpoints[idx].rawDDCVolume = Int(round(val * Double(max(maxDDC, 1))))
                }
                if val > 0.001 {
                    preStandbyVolumes[id] = val
                    endpoints[idx].isMuted = false
                    isPowerOn = true
                }
            }
        }
        recomputeCombinedDisplay()
        syncVirtualDeviceState(volume: combinedVolume, muted: combinedMuted)
    }

    public func selectOutputDevice(_ id: AudioDeviceID) {
        engine.coreAudio.setDefaultOutputDevice(id)
        refreshAll(probeDDC: true)
    }

    // MARK: - Shortcut / Hotkey Triggers

    public func performShortcutAction(_ action: ShortcutActionID, showHUDFeedback: Bool = true) {
        let step = 0.0625
        switch action {
        case .combinedUp:
            let next = min(combinedVolume + step, 1.0)
            setCombinedSlider(next, isEditing: false)
            if showHUDFeedback && showHUD {
                VolumeHUDPanel.shared.show(title: "Combined Volume", volume: next, muted: false, icon: "speaker.wave.3.fill")
            }
        case .combinedDown:
            let next = max(combinedVolume - step, 0.0)
            setCombinedSlider(next, isEditing: false)
            if showHUDFeedback && showHUD {
                VolumeHUDPanel.shared.show(title: "Combined Volume", volume: next, muted: next <= 0.001, icon: "speaker.wave.2.fill")
            }
        case .combinedMute:
            toggleCombinedMute()
            if showHUDFeedback && showHUD {
                VolumeHUDPanel.shared.show(title: "Combined Volume", volume: combinedVolume, muted: combinedMuted, icon: combinedMuted ? "speaker.slash.fill" : "speaker.wave.3.fill")
            }
        case .macUp, .macDown, .macMute:
            guard let ep = endpoints.first(where: { $0.role == .nearFieldCenter && $0.isControllable })
                    ?? endpoints.first(where: { $0.isControllable }) else { return }
            handleEndpointShortcut(ep: ep, action: action, step: step, showHUDFeedback: showHUDFeedback)
        case .desktopUp, .desktopDown, .desktopMute:
            guard let ep = endpoints.first(where: { $0.role == .displayStereo && $0.isControllable }) else { return }
            handleEndpointShortcut(ep: ep, action: action, step: step, showHUDFeedback: showHUDFeedback)
        }
    }

    private func handleEndpointShortcut(ep: AudioEndpoint, action: ShortcutActionID, step: Double, showHUDFeedback: Bool) {
        // Shortcut keys always let the user adjust individual target by auto-switching to Custom if needed
        if balanceMode != .custom {
            balanceMode = .custom
            var cfg = VolumeStateStore.load()
            cfg.balanceMode = .custom
            VolumeStateStore.save(cfg)
        }
        switch action {
        case .macUp, .desktopUp:
            let next = min(ep.volume + step, 1.0)
            setEndpointSlider(id: ep.id, value: next, isEditing: false)
            if showHUDFeedback && showHUD {
                VolumeHUDPanel.shared.show(title: ep.name, volume: next, muted: false, icon: ep.role.defaultSymbol)
            }
        case .macDown, .desktopDown:
            let next = max(ep.volume - step, 0.0)
            setEndpointSlider(id: ep.id, value: next, isEditing: false)
            if showHUDFeedback && showHUD {
                VolumeHUDPanel.shared.show(title: ep.name, volume: next, muted: next <= 0.001, icon: ep.role.defaultSymbol)
            }
        case .macMute, .desktopMute:
            toggleEndpointMute(id: ep.id)
            let updated = endpoints.first(where: { $0.id == ep.id })
            let mutedNow = updated?.isMuted ?? !ep.isMuted
            if showHUDFeedback && showHUD {
                VolumeHUDPanel.shared.show(title: ep.name, volume: updated?.volume ?? ep.volume, muted: mutedNow, icon: mutedNow ? "speaker.slash.fill" : ep.role.defaultSymbol)
            }
        default:
            break
        }
    }

    // MARK: - Preferences & Permissions

    public func updateBinding(_ action: ShortcutActionID, combo: KeyCombo?) {
        if let combo {
            bindings[action] = combo
        } else {
            bindings.removeValue(forKey: action)
        }
        saveBindings()
        HotkeyManager.shared.register(bindings: bindings)
    }

    public func resetDefaultBindings() {
        bindings = Self.defaultBindings
        saveBindings()
        HotkeyManager.shared.register(bindings: bindings)
    }

    public func setMagicKeysEnabled(_ enabled: Bool) {
        magicKeysEnabled = enabled
        defaults.set(enabled, forKey: magicKeysKey)
        HotkeyManager.shared.updateMediaKeyTap(enabled: enabled)
        updatePopoverSize(for: lastScreen)
    }

    public func setMagicKeysOnlyForMultiOutput(_ onlyMulti: Bool) {
        magicKeysOnlyForMultiOutput = onlyMulti
        defaults.set(onlyMulti, forKey: magicKeysMultiOnlyKey)
    }

    public func setShowHUD(_ show: Bool) {
        showHUD = show
        defaults.set(show, forKey: showHUDKey)
    }

    public func checkAccessibility() {
        accessibilityGranted = AXIsProcessTrusted()
    }

    public func requestAccessibilityPrompt() {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            self.checkAccessibility()
            HotkeyManager.shared.updateMediaKeyTap(enabled: self.magicKeysEnabled)
        }
    }

    public func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func refreshInputStatus() {
        if let mic = engine.coreAudio.physicalInputDeviceInfo() {
            availableMicLabel = "\(mic.name) (\(mic.channels)ch)"
        } else {
            availableMicLabel = "No microphone detected"
        }
    }

    // MARK: - Spatial Arrangement (Automatic & Manual 5-Key)

    public func setSpatialMode(_ mode: SpatialArrangementMode, triggerScan: Bool = false) {
        spatialMode = mode
        engine.setSpatialMode(mode)
        refreshInputStatus()
        if mode == .automatic && triggerScan {
            runAcousticSpatialScan()
        }
    }

    public func refreshSpatialDriverStatus() {
        let hasDevice = SpatialDriverInstaller.virtualDeviceID(coreAudio: engine.coreAudio) != nil
        spatialDriverInstalled = hasDevice || SpatialDriverInstaller.isInstalledOnDisk
        spatialDriverUpdateAvailable = SpatialDriverInstaller.isDriverUpdateAvailable
        let cfg = VolumeStateStore.load()
        spatialDSPEnabled = cfg.spatialDSPEnabled
        spatialDSPActive = engine.spatialDSP.isRunning
        spatialDSPStandby = engine.spatialDSP.isStandby
        spatialDSPNeedsRouting = SpatialMatrixCalculator.requiresDSP(
            endpoints: endpoints,
            config: cfg,
            coreAudio: engine.coreAudio
        )
    }

    public func setSpatialDSPEnabled(_ enabled: Bool) {
        var cfg = VolumeStateStore.load()
        cfg.spatialDSPEnabled = enabled
        VolumeStateStore.save(cfg)
        spatialDSPEnabled = enabled

        if enabled {
            _ = engine.ensureMultiOutputDevice(switchToIt: true, forceSwitch: true)
            _ = engine.syncSpatialDSPRouter(endpoints: endpoints, config: cfg)
        } else {
            engine.spatialDSP.stop()
            let permitted = endpoints.filter { $0.isIncluded }
            let subUIDs = permitted.map { $0.id }
            if let primaryUID = permitted.first(where: { $0.role == .nearFieldCenter })?.id ?? permitted.first?.id,
               let multiID = engine.coreAudio.createOrUpdateMARCMultiOutput(subdeviceUIDs: subUIDs, primaryUID: primaryUID) {
                engine.coreAudio.setDefaultOutputDevice(multiID)
            }
            engine.applySpatialBalance(endpoints: endpoints, config: cfg)
        }
        refreshSpatialDriverStatus()
        refreshAll(probeDDC: false)
    }

    public func installSpatialDriver() {
        guard !isInstallingDriver else { return }
        isInstallingDriver = true
        driverStatusMessage = "Requesting administrator permission…"

        Task {
            let result = await SpatialDriverInstaller.installWithAdminPrompt()
            await MainActor.run {
                self.isInstallingDriver = false
                self.driverStatusMessage = result.message
                if result.success {
                    var cfg = VolumeStateStore.load()
                    cfg.spatialDSPEnabled = true
                    VolumeStateStore.save(cfg)
                    _ = self.engine.ensureMultiOutputDevice(switchToIt: true, forceSwitch: true)
                    self.refreshAll(probeDDC: true)
                }
                self.refreshSpatialDriverStatus()
            }
        }
    }

    public func setSpatialDirection(endpointID: String, direction: SpatialDirection) {
        let cell = SpatialGridCell.from(direction: direction)
        setSpatialGridPosition(endpointID: endpointID, col: cell.col, row: cell.row, swapWithEndpointID: nil)
    }

    public func setSpatialGridPosition(
        endpointID: String,
        col: Int,
        row: Int,
        swapWithEndpointID: String?
    ) {
        let layout = SpatialPlacement.resolveGridLayout(endpoints: endpoints, placements: spatialPlacements)
        let prevCell = layout[endpointID] ?? .init(col: 1, row: 1)
        let targetCell = SpatialGridCell(col: col, row: row)

        var batch: [String: SpatialPlacement] = [:]
        var moved = spatialPlacements[endpointID] ?? .default
        moved.gridCol = targetCell.col
        moved.gridRow = targetCell.row
        moved.direction = targetCell.direction
        spatialPlacements[endpointID] = moved
        batch[endpointID] = moved

        if let swapID = swapWithEndpointID, swapID != endpointID {
            var swapped = spatialPlacements[swapID] ?? .default
            swapped.gridCol = prevCell.col
            swapped.gridRow = prevCell.row
            swapped.direction = prevCell.direction
            spatialPlacements[swapID] = swapped
            batch[swapID] = swapped
        }

        let applied = engine.setSpatialPlacementsBatch(
            batch,
            endpoints: endpoints,
            currentCombined: combinedVolume,
            syncDDC: false
        )
        applyUpdatedEndpointVolumes(applied)
        refreshSpatialDriverStatus()
    }

    public func runAcousticSpatialScan() {
        guard !isAcousticScanning else { return }
        isAcousticScanning = true
        acousticStatusMessage = "Running Microphone Test…"
        refreshInputStatus()

        let currentEndpoints = endpoints
        let existing = spatialPlacements
        let eng = engine
        let combinedNow = combinedVolume
        eng.spatialDSP.stop()

        Task {
            let report = await eng.acousticLocator.runScan(
                endpoints: currentEndpoints,
                existingPlacements: existing
            ) { statusText in
                Task { @MainActor in
                    self.acousticStatusMessage = statusText
                }
            }

            await MainActor.run {
                self.isAcousticScanning = false
                self.acousticStatusMessage = report.message
                if report.success && self.spatialMode == .automatic {
                    for res in report.results {
                        self.spatialPlacements[res.endpointID] = res.placement
                    }
                    let applied = eng.applyAcousticScanResults(
                        report,
                        endpoints: self.endpoints,
                        currentCombined: combinedNow,
                        syncDDC: true
                    )
                    self.applyUpdatedEndpointVolumes(applied)
                } else if self.spatialMode == .automatic {
                    let fallback = AcousticLocator.fallbackAutomaticPlacements(endpoints: self.endpoints)
                    for (id, placement) in fallback {
                        self.spatialPlacements[id] = placement
                    }
                    let applied = eng.setSpatialPlacementsBatch(
                        fallback,
                        endpoints: self.endpoints,
                        currentCombined: combinedNow,
                        syncDDC: true
                    )
                    self.applyUpdatedEndpointVolumes(applied)
                } else {
                    _ = eng.syncSpatialDSPRouter(endpoints: self.endpoints, config: VolumeStateStore.load())
                }
                self.refreshSpatialDriverStatus()
            }
        }
    }

    private func applyUpdatedEndpointVolumes(_ applied: [String: Double]) {
        guard !applied.isEmpty else { return }
        for idx in endpoints.indices {
            let id = endpoints[idx].id
            if let val = applied[id] {
                endpoints[idx].volume = val
                if let maxDDC = endpoints[idx].maxDDCVolume {
                    endpoints[idx].rawDDCVolume = Int(round(val * Double(max(maxDDC, 1))))
                }
                if val > 0.001 {
                    preStandbyVolumes[id] = val
                    endpoints[idx].isMuted = false
                    isPowerOn = true
                }
            }
        }
        recomputeCombinedDisplay()
    }

    public func updatePopoverSize(for screen: NSScreen?) {
        let resolvedScreen = screen ?? lastScreen ?? NSScreen.main ?? NSScreen.screens.first
        if let screen {
            lastScreen = screen
        } else if lastScreen == nil {
            lastScreen = resolvedScreen
        }
        let frame = resolvedScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let w = round(min(max(frame.width * 0.25, 390), 468))
        let fader = round(min(max(frame.height * 0.145, 134), 154))
        if faderHeight != fader {
            faderHeight = fader
        }

        // Exact base height fits header (68) + outer padding/spacing (40) + mixer boxes (171 + fader) + 2pt margin
        var h = 281 + fader
        if magicKeysEnabled && !mediaKeyTapActive {
            h += 54
        }
        if !isMultiOutputActive && endpoints.count >= 2 {
            h += 54
        }
        if !excludedEndpoints.isEmpty {
            h += 24
            if showHiddenDevices {
                h += CGFloat(excludedEndpoints.count) * 42 + 4
            }
        }
        h = min(h, max(440, frame.height - 80))

        let next = CGSize(width: w, height: round(h))
        if popoverSize != next {
            popoverSize = next
        }
    }

    public func toggleLaunchAtLogin(_ enable: Bool) {
        do {
            if enable {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        }
    }

    private func refreshLaunchAtLogin() {
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    private func loadPreferences() {
        if defaults.object(forKey: magicKeysKey) != nil {
            magicKeysEnabled = defaults.bool(forKey: magicKeysKey)
        }
        if defaults.object(forKey: magicKeysMultiOnlyKey) != nil {
            magicKeysOnlyForMultiOutput = defaults.bool(forKey: magicKeysMultiOnlyKey)
        }
        if defaults.object(forKey: showHUDKey) != nil {
            showHUD = defaults.bool(forKey: showHUDKey)
        }
        let cfg = VolumeStateStore.load()
        spatialMode = cfg.spatialMode
        spatialPlacements = cfg.spatialPlacements
        refreshInputStatus()
        refreshSpatialDriverStatus()
        if let data = defaults.data(forKey: bindingsKey),
           let decoded = try? JSONDecoder().decode([ShortcutActionID: KeyCombo].self, from: data) {
            bindings = decoded
        } else {
            bindings = Self.defaultBindings
        }
    }

    private func saveBindings() {
        if let data = try? JSONEncoder().encode(bindings) {
            defaults.set(data, forKey: bindingsKey)
        }
    }

    private func setupCoreAudioCallbacks() {
        engine.coreAudio.onChange = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.consumeVirtualDeviceExternalChangeIfAny()
                self.refreshAll(probeDDC: false)
            }
        }
        engine.spatialDSP.onRunningStateChanged = { [weak self] in
            Task { @MainActor in
                self?.refreshSpatialDriverStatus()
            }
        }
    }

    private func syncVirtualDeviceState(volume: Double, muted: Bool) {
        guard let virtualID = SpatialDriverInstaller.virtualDeviceID(coreAudio: engine.coreAudio) else { return }
        let clamped = min(max(volume, 0.0), 1.0)
        lastSyncedVirtualVolume = clamped
        lastSyncedVirtualMuted = muted
        if let curVol = engine.coreAudio.getVolume(deviceID: virtualID), abs(curVol - clamped) > 0.004 {
            engine.coreAudio.setVolume(deviceID: virtualID, volume: clamped)
        }
        if let curMute = engine.coreAudio.getMute(deviceID: virtualID), curMute != muted {
            engine.coreAudio.setMute(deviceID: virtualID, muted: muted)
        }
    }

    private func consumeVirtualDeviceExternalChangeIfAny() {
        guard let virtualID = SpatialDriverInstaller.virtualDeviceID(coreAudio: engine.coreAudio),
              engine.coreAudio.defaultOutputDeviceID() == virtualID else {
            return
        }
        if let vMute = engine.coreAudio.getMute(deviceID: virtualID),
           let prevMute = lastSyncedVirtualMuted,
           vMute != prevMute {
            lastSyncedVirtualMuted = vMute
            applyMuteTransition(muted: vMute, updatePowerState: !vMute ? true : isPowerOn)
        }
        if let vVol = engine.coreAudio.getVolume(deviceID: virtualID),
           let prevVol = lastSyncedVirtualVolume,
           abs(vVol - prevVol) > 0.004 {
            lastSyncedVirtualVolume = vVol
            setCombinedSlider(vVol, isEditing: false)
        }
    }

    private func setupDistributedNotifications() {
        distributedObserver = DistributedNotificationCenter.default().addObserver(
            forName: VolumeStateStore.stateChangedNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let target = note.userInfo?["target"] as? String ?? "combined"
            let percent = note.userInfo?["percent"] as? Int ?? 0
            let muted = note.userInfo?["muted"] as? Bool ?? false
            Task { @MainActor in
                guard let self else { return }
                self.refreshAll(probeDDC: true)
                if self.showHUD {
                    let title: String
                    let icon: String
                    switch target {
                    case "mac":
                        title = "Mac"
                        icon = muted ? "speaker.slash.fill" : "macmini.fill"
                    case "desktop":
                        title = "Display"
                        icon = muted ? "speaker.slash.fill" : "display"
                    default:
                        title = "Combined Volume"
                        icon = muted ? "speaker.slash.fill" : "speaker.wave.3.fill"
                    }
                    VolumeHUDPanel.shared.show(title: title, volume: Double(percent) / 100.0, muted: muted, icon: icon)
                }
            }
        }

        accessibilityObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.accessibility.api"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let self else { return }
                self.checkAccessibility()
                HotkeyManager.shared.updateMediaKeyTap(enabled: self.magicKeysEnabled)
            }
        }
    }

    public static let defaultBindings: [ShortcutActionID: KeyCombo] = [
        .combinedUp:   KeyCombo(keyCode: 24, modifiers: 0x1000), // ⌃=
        .combinedDown: KeyCombo(keyCode: 27, modifiers: 0x1000), // ⌃-
        .combinedMute: KeyCombo(keyCode: 29, modifiers: 0x1000), // ⌃0
        .macUp:        KeyCombo(keyCode: 47, modifiers: 0x1000), // ⌃.
        .macDown:      KeyCombo(keyCode: 43, modifiers: 0x1000), // ⌃,
        .macMute:      KeyCombo(keyCode: 39, modifiers: 0x1000), // ⌃'
        .desktopUp:    KeyCombo(keyCode: 25, modifiers: 0x1000), // ⌃9
        .desktopDown:  KeyCombo(keyCode: 28, modifiers: 0x1000), // ⌃8
        .desktopMute:  KeyCombo(keyCode: 26, modifiers: 0x1000)  // ⌃7
    ]
}
