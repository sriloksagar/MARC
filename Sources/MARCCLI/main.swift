import Foundation
import MARCCore

private let defaultStepPercent: Double = 6.25

func printUsage() {
    let usage = """
    marc (Multi Audio Routing Control) - Control Combined, Mac mini, and BenQ MA270U volumes

    USAGE:
      marc status [--json]
      marc <target> <action> [value]
      marc mode <flat|stereo-mix|voice>

    TARGETS:
      combined (all)   Control both Mac mini Speakers & BenQ MA270U together
      mac              Control Mac mini Speakers only
      desktop (benq)   Control BenQ MA270U monitor speakers only (via DDC/CI)

    ACTIONS:
      get              Print current percentage (0-100)
      set <0-100>      Set volume percentage
      up [step]        Increase volume by step% (default: 6.25%)
      down [step]      Decrease volume by step% (default: 6.25%)
      mute             Mute audio
      unmute           Unmute audio
      toggle-mute      Toggle mute state
    """
    print(usage)
}

func run() -> Int32 {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let first = args.first else {
        printUsage()
        return 0
    }

    let engine = CombinedVolumeEngine()

    if first == "-h" || first == "--help" || first == "help" {
        printUsage()
        return 0
    }

    if first == "status" {
        let snap = engine.readSnapshot(includeDDC: true)
        if args.contains("--json") {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? enc.encode(snap), let str = String(data: data, encoding: .utf8) {
                print(str)
            }
        } else {
            let cPct = Int(round(snap.combinedVolume * 100))
            let mPct = Int(round(snap.macVolume * 100))
            let dPct = Int(round(snap.desktopVolume * 100))
            print("Active Output : \(snap.activeOutputName)\(snap.isMultiOutputActive ? " (Multi-Output)" : "")")
            print("Balance Mode  : \(snap.balanceMode.label)")
            print("Combined      : \(cPct)%\(snap.combinedMuted ? " [MUTED]" : "")")
            print("Mac mini      : \(snap.macAvailable ? "\(mPct)%\(snap.macMuted ? " [MUTED]" : "")" : "Unavailable")")
            print("BenQ MA270U   : \(snap.desktopAvailable ? "\(dPct)% (\(snap.desktopRawVolume)/\(snap.desktopMaxVolume))\(snap.desktopMuted ? " [MUTED]" : "")" : "Unavailable")")
        }
        return 0
    }

    if first == "mode" || first == "balance" || first == "profile" {
        guard args.count >= 2 else {
            fputs("Error: specify 'flat', 'stereo-mix', or 'voice'\n", stderr)
            return 1
        }
        let snap = engine.readSnapshot(includeDDC: true)
        let modeArg = args[1].lowercased()
        let mode: BalanceMode
        switch modeArg {
        case "flat", "match", "sync": mode = .flat
        case "stereo-mix", "stereomix", "stereo-bass", "stereobass", "stereo", "mix", "keep": mode = .stereoMix
        case "voice", "vocal", "speech": mode = .voice
        default:
            fputs("Unknown mode '\(args[1])'. Use flat, stereo-mix, or voice.\n", stderr)
            return 1
        }
        let applied = engine.applyBalanceMode(mode, currentCombined: snap.combinedVolume, syncDDC: true)
        let newCombined = Int(round(((applied.mac + applied.desktop) * 0.5) * 100))
        VolumeStateStore.postExternalChangeNotification(target: "mode", percent: newCombined, muted: false)
        print("Mode: \(mode.label) (Mac \(Int(round(applied.mac * 100)))%, BenQ \(Int(round(applied.desktop * 100)))%)")
        return 0
    }

    let target: String
    switch first.lowercased() {
    case "combined", "all", "multi": target = "combined"
    case "mac", "mini", "macmini": target = "mac"
    case "desktop", "benq", "monitor", "display": target = "desktop"
    default:
        fputs("Unknown target '\(first)'. Use combined, mac, or desktop.\n", stderr)
        return 1
    }

    let action = args.count >= 2 ? args[1].lowercased() : "get"
    let valueArg = args.count >= 3 ? Double(args[2]) : nil

    // Allow shorthand `marc combined 60`
    let resolvedAction: String
    let resolvedValue: Double?
    if let num = Double(action) {
        resolvedAction = "set"
        resolvedValue = num
    } else {
        resolvedAction = action
        resolvedValue = valueArg
    }

    let snap = engine.readSnapshot(includeDDC: target != "mac")

    switch target {
    case "combined":
        switch resolvedAction {
        case "get":
            print(Int(round(snap.combinedVolume * 100)))
        case "set":
            guard let pct = resolvedValue else {
                fputs("Missing percentage (0-100)\n", stderr)
                return 1
            }
            let norm = min(max(pct / 100.0, 0.0), 1.0)
            engine.setCombinedVolume(norm, cachedSnapshot: snap, syncDDC: true)
            let outPct = Int(round(norm * 100))
            VolumeStateStore.postExternalChangeNotification(target: "combined", percent: outPct, muted: false)
            print("Combined: \(outPct)%")
        case "up":
            let step = (resolvedValue ?? defaultStepPercent) / 100.0
            let norm = min(max(snap.combinedVolume + step, 0.0), 1.0)
            engine.setCombinedVolume(norm, cachedSnapshot: snap, syncDDC: true)
            let outPct = Int(round(norm * 100))
            VolumeStateStore.postExternalChangeNotification(target: "combined", percent: outPct, muted: false)
            print("Combined: \(outPct)%")
        case "down":
            let step = (resolvedValue ?? defaultStepPercent) / 100.0
            let norm = min(max(snap.combinedVolume - step, 0.0), 1.0)
            engine.setCombinedVolume(norm, cachedSnapshot: snap, syncDDC: true)
            let outPct = Int(round(norm * 100))
            VolumeStateStore.postExternalChangeNotification(target: "combined", percent: outPct, muted: false)
            print("Combined: \(outPct)%")
        case "mute":
            engine.setCombinedMute(true, syncDDC: true)
            VolumeStateStore.postExternalChangeNotification(target: "combined", percent: Int(round(snap.combinedVolume * 100)), muted: true)
            print("Combined: Muted")
        case "unmute":
            engine.setCombinedMute(false, syncDDC: true)
            VolumeStateStore.postExternalChangeNotification(target: "combined", percent: Int(round(snap.combinedVolume * 100)), muted: false)
            print("Combined: Unmuted")
        case "toggle", "toggle-mute":
            let nextMute = !snap.combinedMuted
            engine.setCombinedMute(nextMute, syncDDC: true)
            VolumeStateStore.postExternalChangeNotification(target: "combined", percent: Int(round(snap.combinedVolume * 100)), muted: nextMute)
            print("Combined: \(nextMute ? "Muted" : "Unmuted")")
        default:
            fputs("Unknown action '\(resolvedAction)'\n", stderr)
            return 1
        }

    case "mac":
        switch resolvedAction {
        case "get":
            print(Int(round(snap.macVolume * 100)))
        case "set":
            guard let pct = resolvedValue else {
                fputs("Missing percentage (0-100)\n", stderr)
                return 1
            }
            let norm = min(max(pct / 100.0, 0.0), 1.0)
            engine.setMacVolume(norm, updateAnchor: true)
            let outPct = Int(round(norm * 100))
            VolumeStateStore.postExternalChangeNotification(target: "mac", percent: outPct, muted: false)
            print("Mac mini: \(outPct)%")
        case "up":
            let step = (resolvedValue ?? defaultStepPercent) / 100.0
            let norm = min(max(snap.macVolume + step, 0.0), 1.0)
            engine.setMacVolume(norm, updateAnchor: true)
            let outPct = Int(round(norm * 100))
            VolumeStateStore.postExternalChangeNotification(target: "mac", percent: outPct, muted: false)
            print("Mac mini: \(outPct)%")
        case "down":
            let step = (resolvedValue ?? defaultStepPercent) / 100.0
            let norm = min(max(snap.macVolume - step, 0.0), 1.0)
            engine.setMacVolume(norm, updateAnchor: true)
            let outPct = Int(round(norm * 100))
            VolumeStateStore.postExternalChangeNotification(target: "mac", percent: outPct, muted: false)
            print("Mac mini: \(outPct)%")
        case "mute":
            engine.setMacMute(true)
            VolumeStateStore.postExternalChangeNotification(target: "mac", percent: Int(round(snap.macVolume * 100)), muted: true)
            print("Mac mini: Muted")
        case "unmute":
            engine.setMacMute(false)
            VolumeStateStore.postExternalChangeNotification(target: "mac", percent: Int(round(snap.macVolume * 100)), muted: false)
            print("Mac mini: Unmuted")
        case "toggle", "toggle-mute":
            let nextMute = !snap.macMuted
            engine.setMacMute(nextMute)
            VolumeStateStore.postExternalChangeNotification(target: "mac", percent: Int(round(snap.macVolume * 100)), muted: nextMute)
            print("Mac mini: \(nextMute ? "Muted" : "Unmuted")")
        default:
            fputs("Unknown action '\(resolvedAction)'\n", stderr)
            return 1
        }

    case "desktop":
        switch resolvedAction {
        case "get":
            print(Int(round(snap.desktopVolume * 100)))
        case "set":
            guard let pct = resolvedValue else {
                fputs("Missing percentage (0-100)\n", stderr)
                return 1
            }
            let norm = min(max(pct / 100.0, 0.0), 1.0)
            engine.setDesktopVolume(norm, syncDDC: true, updateAnchor: true)
            let outPct = Int(round(norm * 100))
            VolumeStateStore.postExternalChangeNotification(target: "desktop", percent: outPct, muted: false)
            print("BenQ MA270U: \(outPct)%")
        case "up":
            let step = (resolvedValue ?? defaultStepPercent) / 100.0
            let norm = min(max(snap.desktopVolume + step, 0.0), 1.0)
            engine.setDesktopVolume(norm, syncDDC: true, updateAnchor: true)
            let outPct = Int(round(norm * 100))
            VolumeStateStore.postExternalChangeNotification(target: "desktop", percent: outPct, muted: false)
            print("BenQ MA270U: \(outPct)%")
        case "down":
            let step = (resolvedValue ?? defaultStepPercent) / 100.0
            let norm = min(max(snap.desktopVolume - step, 0.0), 1.0)
            engine.setDesktopVolume(norm, syncDDC: true, updateAnchor: true)
            let outPct = Int(round(norm * 100))
            VolumeStateStore.postExternalChangeNotification(target: "desktop", percent: outPct, muted: false)
            print("BenQ MA270U: \(outPct)%")
        case "mute":
            engine.setDesktopMute(true, syncDDC: true)
            VolumeStateStore.postExternalChangeNotification(target: "desktop", percent: Int(round(snap.desktopVolume * 100)), muted: true)
            print("BenQ MA270U: Muted")
        case "unmute":
            engine.setDesktopMute(false, syncDDC: true)
            VolumeStateStore.postExternalChangeNotification(target: "desktop", percent: Int(round(snap.desktopVolume * 100)), muted: false)
            print("BenQ MA270U: Unmuted")
        case "toggle", "toggle-mute":
            let nextMute = !snap.desktopMuted
            engine.setDesktopMute(nextMute, syncDDC: true)
            VolumeStateStore.postExternalChangeNotification(target: "desktop", percent: Int(round(snap.desktopVolume * 100)), muted: nextMute)
            print("BenQ MA270U: \(nextMute ? "Muted" : "Unmuted")")
        default:
            fputs("Unknown action '\(resolvedAction)'\n", stderr)
            return 1
        }

    default:
        return 1
    }

    return 0
}

exit(run())
