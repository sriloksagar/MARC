import Foundation
import SwiftUI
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
        case .desktopUp: return "BenQ Up"
        case .desktopDown: return "BenQ Down"
        case .desktopMute: return "BenQ Mute"
        }
    }

    public var group: String {
        switch self {
        case .combinedUp, .combinedDown, .combinedMute: return "Combined"
        case .macUp, .macDown, .macMute: return "Mac mini"
        case .desktopUp, .desktopDown, .desktopMute: return "BenQ MA270U"
        }
    }
}

public struct KeyCombo: Codable, Equatable {
    public var keyCode: UInt32
    public var modifiers: UInt32 // Carbon modifier mask

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }
}

@MainActor
public final class AppState: ObservableObject {
    @Published public var combinedVolume: Double = 0.5
    @Published public var combinedMuted: Bool = false

    @Published public var macName: String = "Mac mini Speakers"
    @Published public var macAvailable: Bool = true
    @Published public var macVolume: Double = 0.75
    @Published public var macMuted: Bool = false

    @Published public var desktopName: String = "BenQ MA270U"
    @Published public var desktopAvailable: Bool = false
    @Published public var desktopVolume: Double = 0.24
    @Published public var desktopRawVolume: Int = 12
    @Published public var desktopMaxVolume: Int = 50
    @Published public var desktopMuted: Bool = false

    @Published public var activeOutputName: String = "Multi-Output Device"
    @Published public var isMultiOutputActive: Bool = true
    @Published public var outputDevices: [AudioDeviceInfo] = []
    @Published public var defaultOutputID: AudioDeviceID = 0

    @Published public var balanceMode: BalanceMode = .stereoMix
    @Published public var magicKeysEnabled: Bool = true
    @Published public var magicKeysOnlyForMultiOutput: Bool = true
    @Published public var accessibilityGranted: Bool = false
    @Published public var mediaKeyTapActive: Bool = false
    @Published public var launchAtLogin: Bool = false
    @Published public var showHUD: Bool = true
    @Published public var bindings: [ShortcutActionID: KeyCombo] = [:]

    public let engine = CombinedVolumeEngine()
    private var ddcRefreshTimer: Timer?
    private var distributedObserver: NSObjectProtocol?
    private var accessibilityObserver: NSObjectProtocol?
    private var isDraggingCombined = false
    private var isDraggingMac = false
    private var isDraggingDesktop = false

    private let defaults = UserDefaults.standard
    private let bindingsKey = "com.srilok.marc.bindings"
    private let magicKeysKey = "com.srilok.marc.magicKeysEnabled"
    private let magicKeysMultiOnlyKey = "com.srilok.marc.magicKeysOnlyForMultiOutput"
    private let showHUDKey = "com.srilok.marc.showHUD"

    public init() {
        loadPreferences()
        setupCoreAudioCallbacks()
        setupDistributedNotifications()
        refreshAll(includeDDC: true, initializeAnchorsIfNeeded: true)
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

    // MARK: - Refresh

    public func refreshAll(includeDDC: Bool = true, initializeAnchorsIfNeeded: Bool = false) {
        let macDev = engine.coreAudio.findMacSpeakerDevice()
        engine.coreAudio.startObserving(macDeviceID: macDev?.id)

        outputDevices = engine.coreAudio.allOutputDevices()
        defaultOutputID = engine.coreAudio.defaultOutputDeviceID() ?? 0

        let snapFast = engine.readSnapshot(includeDDC: false)
        applySnapshot(snapFast, updateDDCFields: false)

        if includeDDC {
            engine.benq.readStateAsync { [weak self] ddc in
                guard let self else { return }
                Task { @MainActor in
                    self.desktopAvailable = ddc.connected
                    self.desktopName = ddc.displayName
                    if ddc.connected && !self.isDraggingDesktop && !self.isDraggingCombined {
                        self.desktopVolume = ddc.normalizedVolume
                        self.desktopRawVolume = ddc.rawVolume
                        self.desktopMaxVolume = ddc.maxVolume
                        self.desktopMuted = ddc.isMuted
                    }
                    if initializeAnchorsIfNeeded && !self.defaults.bool(forKey: "com.srilok.marc.anchorsInitialized") {
                        self.engine.refreshAnchorsFromCurrentHardware()
                        self.defaults.set(true, forKey: "com.srilok.marc.anchorsInitialized")
                    }
                    self.recomputeCombinedDisplay()
                }
            }
        }
    }

    private func applySnapshot(_ snap: MultiVolumeSnapshot, updateDDCFields: Bool) {
        activeOutputName = snap.activeOutputName
        isMultiOutputActive = snap.isMultiOutputActive
        balanceMode = snap.balanceMode
        macName = snap.macName
        macAvailable = snap.macAvailable

        if !isDraggingMac && !isDraggingCombined {
            macVolume = snap.macVolume
            macMuted = snap.macMuted
        }
        if updateDDCFields && !isDraggingDesktop && !isDraggingCombined {
            desktopAvailable = snap.desktopAvailable
            desktopName = snap.desktopName
            desktopVolume = snap.desktopVolume
            desktopRawVolume = snap.desktopRawVolume
            desktopMaxVolume = snap.desktopMaxVolume
            desktopMuted = snap.desktopMuted
        }
        recomputeCombinedDisplay()
    }

    private func recomputeCombinedDisplay() {
        guard !isDraggingCombined else { return }
        let cfg = VolumeStateStore.load()
        if macAvailable && desktopAvailable {
            combinedVolume = engine.computeCombinedFromDevices(mac: macVolume, desktop: desktopVolume, config: cfg)
            combinedMuted = macMuted && desktopMuted
        } else if macAvailable {
            combinedVolume = macVolume
            combinedMuted = macMuted
        } else {
            combinedVolume = desktopVolume
            combinedMuted = desktopMuted
        }
    }

    public func setPopoverOpen(_ open: Bool) {
        ddcRefreshTimer?.invalidate()
        ddcRefreshTimer = nil
        if open {
            refreshAll(includeDDC: true)
            checkAccessibility()
            ddcRefreshTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshAll(includeDDC: true)
                }
            }
        }
    }

    // MARK: - Interactive Slider Controls

    public func setCombinedSlider(_ value: Double, isEditing: Bool) {
        isDraggingCombined = isEditing
        let clamped = min(max(value, 0.0), 1.0)
        combinedVolume = clamped
        if clamped > 0.001 {
            combinedMuted = false
            macMuted = false
            desktopMuted = false
        }
        let targets = engine.setCombinedVolume(clamped, syncDDC: false)
        macVolume = targets.mac
        desktopVolume = targets.desktop
        desktopRawVolume = Int(round(targets.desktop * Double(max(desktopMaxVolume, 1))))
    }

    public func toggleCombinedMute() {
        let next = !combinedMuted
        combinedMuted = next
        macMuted = next
        desktopMuted = next
        engine.setCombinedMute(next, syncDDC: false)
    }

    public func setMacSlider(_ value: Double, isEditing: Bool) {
        isDraggingMac = isEditing
        let clamped = min(max(value, 0.0), 1.0)
        macVolume = clamped
        if clamped > 0.001 { macMuted = false }
        engine.setMacVolume(clamped, updateAnchor: true)
        recomputeCombinedDisplay()
    }

    public func toggleMacMute() {
        let next = !macMuted
        macMuted = next
        engine.setMacMute(next)
        recomputeCombinedDisplay()
    }

    public func setDesktopSlider(_ value: Double, isEditing: Bool) {
        isDraggingDesktop = isEditing
        let clamped = min(max(value, 0.0), 1.0)
        desktopVolume = clamped
        desktopRawVolume = Int(round(clamped * Double(max(desktopMaxVolume, 1))))
        if clamped > 0.001 { desktopMuted = false }
        engine.setDesktopVolume(clamped, syncDDC: false, updateAnchor: true)
        recomputeCombinedDisplay()
    }

    public func toggleDesktopMute() {
        let next = !desktopMuted
        desktopMuted = next
        engine.setDesktopMute(next, syncDDC: false)
        recomputeCombinedDisplay()
    }

    public func setBalanceMode(_ mode: BalanceMode) {
        balanceMode = mode
        let applied = engine.applyBalanceMode(mode, currentCombined: combinedVolume, syncDDC: false)
        macVolume = applied.mac
        desktopVolume = applied.desktop
        desktopRawVolume = Int(round(applied.desktop * Double(max(desktopMaxVolume, 1))))
        if applied.mac > 0.001 { macMuted = false }
        if applied.desktop > 0.001 { desktopMuted = false }
        combinedMuted = macMuted && desktopMuted
        recomputeCombinedDisplay()
    }

    public func selectOutputDevice(_ id: AudioDeviceID) {
        engine.coreAudio.setDefaultOutputDevice(id)
        refreshAll(includeDDC: false)
    }

    // MARK: - Shortcut / Hotkey Triggers

    public func performShortcutAction(_ action: ShortcutActionID, showHUDFeedback: Bool = true) {
        let step = 0.0625 // 1/16th step matching macOS volume keys
        switch action {
        case .combinedUp:
            let next = min(combinedVolume + step, 1.0)
            setCombinedSlider(next, isEditing: false)
            if showHUDFeedback && showHUD {
                VolumeHUDPanel.shared.show(title: "Combined", volume: next, muted: false, icon: "speaker.wave.3.fill")
            }
        case .combinedDown:
            let next = max(combinedVolume - step, 0.0)
            setCombinedSlider(next, isEditing: false)
            if showHUDFeedback && showHUD {
                VolumeHUDPanel.shared.show(title: "Combined", volume: next, muted: next <= 0.001, icon: "speaker.wave.2.fill")
            }
        case .combinedMute:
            toggleCombinedMute()
            if showHUDFeedback && showHUD {
                VolumeHUDPanel.shared.show(title: "Combined", volume: combinedVolume, muted: combinedMuted, icon: combinedMuted ? "speaker.slash.fill" : "speaker.wave.3.fill")
            }
        case .macUp:
            let next = min(macVolume + step, 1.0)
            setMacSlider(next, isEditing: false)
            if showHUDFeedback && showHUD {
                VolumeHUDPanel.shared.show(title: "Mac mini", volume: next, muted: false, icon: "macmini.fill")
            }
        case .macDown:
            let next = max(macVolume - step, 0.0)
            setMacSlider(next, isEditing: false)
            if showHUDFeedback && showHUD {
                VolumeHUDPanel.shared.show(title: "Mac mini", volume: next, muted: next <= 0.001, icon: "macmini.fill")
            }
        case .macMute:
            toggleMacMute()
            if showHUDFeedback && showHUD {
                VolumeHUDPanel.shared.show(title: "Mac mini", volume: macVolume, muted: macMuted, icon: macMuted ? "speaker.slash.fill" : "macmini.fill")
            }
        case .desktopUp:
            let next = min(desktopVolume + step, 1.0)
            setDesktopSlider(next, isEditing: false)
            if showHUDFeedback && showHUD {
                VolumeHUDPanel.shared.show(title: "BenQ MA270U", volume: next, muted: false, icon: "display")
            }
        case .desktopDown:
            let next = max(desktopVolume - step, 0.0)
            setDesktopSlider(next, isEditing: false)
            if showHUDFeedback && showHUD {
                VolumeHUDPanel.shared.show(title: "BenQ MA270U", volume: next, muted: next <= 0.001, icon: "display")
            }
        case .desktopMute:
            toggleDesktopMute()
            if showHUDFeedback && showHUD {
                VolumeHUDPanel.shared.show(title: "BenQ MA270U", volume: desktopVolume, muted: desktopMuted, icon: desktopMuted ? "speaker.slash.fill" : "display")
            }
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
                self?.refreshAll(includeDDC: false)
            }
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
                self.refreshAll(includeDDC: true)
                if self.showHUD {
                    let title: String
                    let icon: String
                    switch target {
                    case "mac":
                        title = "Mac mini"
                        icon = muted ? "speaker.slash.fill" : "macmini.fill"
                    case "desktop":
                        title = "BenQ MA270U"
                        icon = muted ? "speaker.slash.fill" : "display"
                    default:
                        title = "Combined"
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

    // Default 2-key global shortcuts (Control + 1 key — avoids all Rectangle & macOS shortcuts)
    // controlKey = 4096 (0x1000)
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
