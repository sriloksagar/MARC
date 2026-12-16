import Foundation
import AppKit
import Carbon
import MARCCore

public enum MARCLog {
    private static let logURL: URL = {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library")
        return dir.appendingPathComponent("Logs/marc.log")
    }()

    public static func write(_ message: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "[\(ts)] \(message)\n"
        let dir = logURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: logURL.path),
           let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile()
            if let data = line.data(using: .utf8) {
                handle.write(data)
            }
            try? handle.close()
        } else {
            try? line.data(using: .utf8)?.write(to: logURL)
        }
    }
}

@MainActor
public final class HotkeyManager {
    public static let shared = HotkeyManager()

    private weak var appState: AppState?
    private var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private var actionByID: [UInt32: ShortcutActionID] = [:]
    private var eventHandlerRef: EventHandlerRef?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var mediaKeysEnabled = false
    private var retryTimer: Timer?

    public var isMediaKeyTapActive: Bool {
        eventTap != nil
    }

    private init() {}

    public func configure(appState: AppState) {
        self.appState = appState
        MARCLog.write("HotkeyManager configure: AXTrusted=\(AXIsProcessTrusted()), ListenEvent=\(CGPreflightListenEventAccess())")
        installCarbonHandlerIfNeeded()
        register(bindings: appState.bindings)
        updateMediaKeyTap(enabled: appState.magicKeysEnabled)
    }

    // MARK: - Carbon Global Hotkeys

    private func installCarbonHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        let status = InstallEventHandler(
            GetEventDispatcherTarget(),
            { _, eventRef, userData -> OSStatus in
                guard let userData, let eventRef else { return OSStatus(eventNotHandledErr) }
                let mgr = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr else { return status }
                Task { @MainActor in
                    mgr.handleHotKey(id: hotKeyID.id)
                }
                return noErr
            },
            1,
            &eventSpec,
            selfPtr,
            &eventHandlerRef
        )
        MARCLog.write("InstallEventHandler(GetEventDispatcherTarget) status=\(status)")
    }

    public func register(bindings: [ShortcutActionID: KeyCombo]) {
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        actionByID.removeAll()

        let signature = OSType(0x4D415243) // 'MARC'
        for (index, action) in ShortcutActionID.allCases.enumerated() {
            guard let combo = bindings[action] else { continue }
            let id = UInt32(index + 1)
            let hotKeyID = EventHotKeyID(signature: signature, id: id)
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                combo.keyCode,
                combo.modifiers,
                hotKeyID,
                GetEventDispatcherTarget(),
                0,
                &ref
            )
            if status == noErr, let ref {
                hotKeyRefs[id] = ref
                actionByID[id] = action
            } else {
                MARCLog.write("RegisterEventHotKey failed for \(action.rawValue): status=\(status)")
            }
        }
        MARCLog.write("Registered \(hotKeyRefs.count) Carbon hotkeys")
    }

    private func handleHotKey(id: UInt32) {
        guard let action = actionByID[id] else { return }
        MARCLog.write("Carbon hotkey triggered: \(action.rawValue)")
        appState?.performShortcutAction(action, showHUDFeedback: true)
    }

    // MARK: - Magic Keyboard Media Keys (CGEventTap)

    public func updateMediaKeyTap(enabled: Bool) {
        mediaKeysEnabled = enabled
        tearDownMediaKeyTap()
        retryTimer?.invalidate()
        retryTimer = nil

        guard enabled else {
            appState?.mediaKeyTapActive = false
            return
        }

        let axTrusted = AXIsProcessTrusted()
        let listenTrusted = CGPreflightListenEventAccess()
        appState?.accessibilityGranted = axTrusted

        guard axTrusted else {
            MARCLog.write("MediaKeyTap waiting for Accessibility trust (AXTrusted=false, ListenEvent=\(listenTrusted))")
            appState?.mediaKeyTapActive = false
            startRetryTimer()
            return
        }

        let mask = CGEventMask(1 << 14) // NX_SYSDEFINED
        let selfPtr = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { proxy, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let mgr = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()
                return mgr.processCGEvent(proxy: proxy, type: type, event: event)
            },
            userInfo: selfPtr
        ) else {
            MARCLog.write("CGEvent.tapCreate returned nil! AXTrusted=\(axTrusted), ListenEvent=\(listenTrusted)")
            appState?.mediaKeyTapActive = false
            if !listenTrusted {
                CGRequestListenEventAccess()
            }
            startRetryTimer()
            return
        }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        if let source {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
        CGEvent.tapEnable(tap: tap, enable: true)
        appState?.mediaKeyTapActive = true
        MARCLog.write("MediaKeyTap active!")
    }

    private func startRetryTimer() {
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.mediaKeysEnabled, self.eventTap == nil else {
                    self?.retryTimer?.invalidate()
                    self?.retryTimer = nil
                    return
                }
                if AXIsProcessTrusted() {
                    self.updateMediaKeyTap(enabled: true)
                }
            }
        }
    }

    private func tearDownMediaKeyTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
    }

    private nonisolated func processCGEvent(
        proxy: CGEventTapProxy,
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = MainActor.assumeIsolated({ self.eventTap }) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type.rawValue == 14 else {
            return Unmanaged.passUnretained(event)
        }

        guard let nsEvent = NSEvent(cgEvent: event),
              nsEvent.type == .systemDefined,
              nsEvent.subtype.rawValue == 8 else {
            return Unmanaged.passUnretained(event)
        }

        let data1 = nsEvent.data1
        let keyCode = (data1 & 0xFFFF0000) >> 16
        let keyFlags = data1 & 0x0000FFFF
        let keyState = (keyFlags & 0xFF00) >> 8
        // 0 = NX_KEYTYPE_SOUND_UP, 1 = NX_KEYTYPE_SOUND_DOWN, 7 = NX_KEYTYPE_MUTE
        guard keyCode == 0 || keyCode == 1 || keyCode == 7 else {
            return Unmanaged.passUnretained(event)
        }

        let shouldIntercept = MainActor.assumeIsolated { () -> Bool in
            guard let state = self.appState, state.magicKeysEnabled else { return false }
            if state.magicKeysOnlyForMultiOutput {
                if let defID = state.engine.coreAudio.defaultOutputDeviceID(),
                   let dev = state.outputDevices.first(where: { $0.id == defID }) {
                    return !dev.hasVolume || dev.uid == SpatialDriverInstaller.driverUID
                }
            }
            return true
        }

        guard shouldIntercept else {
            return Unmanaged.passUnretained(event)
        }

        // keyState: 0x0A = keyDown, 0x0B = keyUp
        if keyState == 0x0A {
            MainActor.assumeIsolated {
                switch keyCode {
                case 0: self.appState?.performShortcutAction(.combinedUp, showHUDFeedback: true)
                case 1: self.appState?.performShortcutAction(.combinedDown, showHUDFeedback: true)
                case 7: self.appState?.performShortcutAction(.combinedMute, showHUDFeedback: true)
                default: break
                }
            }
        }

        // Swallow both keyDown and keyUp so macOS doesn't display the prohibited icon
        return nil
    }

    // MARK: - Formatting Helpers

    public static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.command) { mask |= UInt32(cmdKey) }
        if flags.contains(.option)  { mask |= UInt32(optionKey) }
        if flags.contains(.control) { mask |= UInt32(controlKey) }
        if flags.contains(.shift)   { mask |= UInt32(shiftKey) }
        return mask
    }

    public static func displayString(for combo: KeyCombo?) -> String {
        guard let combo else { return "None" }
        var s = ""
        if (combo.modifiers & UInt32(controlKey)) != 0 { s += "⌃" }
        if (combo.modifiers & UInt32(optionKey)) != 0  { s += "⌥" }
        if (combo.modifiers & UInt32(shiftKey)) != 0   { s += "⇧" }
        if (combo.modifiers & UInt32(cmdKey)) != 0     { s += "⌘" }
        s += keyName(for: combo.keyCode)
        return s
    }

    public static func keyName(for keyCode: UInt32) -> String {
        switch keyCode {
        case 126: return "↑"
        case 125: return "↓"
        case 123: return "←"
        case 124: return "→"
        case 49:  return "Space"
        case 36:  return "↩"
        case 53:  return "⎋"
        case 51:  return "⌫"
        case 0:  return "A"
        case 1:  return "S"
        case 2:  return "D"
        case 3:  return "F"
        case 4:  return "H"
        case 5:  return "G"
        case 6:  return "Z"
        case 7:  return "X"
        case 8:  return "C"
        case 9:  return "V"
        case 11: return "B"
        case 12: return "Q"
        case 13: return "W"
        case 14: return "E"
        case 15: return "R"
        case 16: return "Y"
        case 17: return "T"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 22: return "6"
        case 23: return "5"
        case 24: return "="
        case 25: return "9"
        case 26: return "7"
        case 27: return "-"
        case 28: return "8"
        case 29: return "0"
        case 30: return "]"
        case 31: return "O"
        case 32: return "U"
        case 33: return "["
        case 34: return "I"
        case 35: return "P"
        case 37: return "L"
        case 38: return "J"
        case 39: return "'"
        case 40: return "K"
        case 41: return ";"
        case 42: return "\\"
        case 43: return ","
        case 44: return "/"
        case 45: return "N"
        case 46: return "M"
        case 47: return "."
        case 50: return "`"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 99: return "F3"
        case 100: return "F8"
        case 101: return "F9"
        case 103: return "F11"
        case 109: return "F10"
        case 111: return "F12"
        case 118: return "F4"
        case 120: return "F2"
        case 122: return "F1"
        default: return "#\(keyCode)"
        }
    }
}
