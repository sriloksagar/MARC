import Foundation
import MARCCore

private let defaultStepPercent: Double = 6.25

func printUsage() {
    let usage = """
    marc (Multi Audio Routing Control) v2

    USAGE:
      marc status [--json]
      marc list
      marc detect
      marc mode <flat|stereo-mix|voice|custom>
      marc <target> <action> [value]
      marc device <name|id> <action> [value]

    TARGETS:
      combined (all)   Control all active permitted outputs together
      mac              Control primary built-in Mac speaker
      desktop (benq)   Control primary display speaker (via DDC/CI or CoreAudio)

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

func runEndpointAction(
    engine: CombinedVolumeEngine,
    endpoint: AudioEndpoint,
    allEndpoints: [AudioEndpoint],
    action: String,
    valueArg: Double?
) -> Int32 {
    switch action {
    case "get":
        print(Int(round(endpoint.volume * 100)))
    case "set":
        guard let pct = valueArg else {
            fputs("Missing percentage (0-100)\n", stderr)
            return 1
        }
        let norm = min(max(pct / 100.0, 0.0), 1.0)
        engine.setEndpointVolume(endpoint, volume: norm, allEndpoints: allEndpoints, syncDDC: true)
        let outPct = Int(round(norm * 100))
        VolumeStateStore.postExternalChangeNotification(target: endpoint.id, percent: outPct, muted: false)
        print("\(endpoint.name): \(outPct)%")
    case "up":
        let step = (valueArg ?? defaultStepPercent) / 100.0
        let norm = min(max(endpoint.volume + step, 0.0), 1.0)
        engine.setEndpointVolume(endpoint, volume: norm, allEndpoints: allEndpoints, syncDDC: true)
        let outPct = Int(round(norm * 100))
        VolumeStateStore.postExternalChangeNotification(target: endpoint.id, percent: outPct, muted: false)
        print("\(endpoint.name): \(outPct)%")
    case "down":
        let step = (valueArg ?? defaultStepPercent) / 100.0
        let norm = min(max(endpoint.volume - step, 0.0), 1.0)
        engine.setEndpointVolume(endpoint, volume: norm, allEndpoints: allEndpoints, syncDDC: true)
        let outPct = Int(round(norm * 100))
        VolumeStateStore.postExternalChangeNotification(target: endpoint.id, percent: outPct, muted: false)
        print("\(endpoint.name): \(outPct)%")
    case "mute":
        engine.setEndpointMute(endpoint, muted: true, syncDDC: true)
        VolumeStateStore.postExternalChangeNotification(target: endpoint.id, percent: Int(round(endpoint.volume * 100)), muted: true)
        print("\(endpoint.name): Muted")
    case "unmute":
        engine.setEndpointMute(endpoint, muted: false, syncDDC: true)
        VolumeStateStore.postExternalChangeNotification(target: endpoint.id, percent: Int(round(endpoint.volume * 100)), muted: false)
        print("\(endpoint.name): Unmuted")
    case "toggle", "toggle-mute":
        let nextMute = !endpoint.isMuted
        engine.setEndpointMute(endpoint, muted: nextMute, syncDDC: true)
        VolumeStateStore.postExternalChangeNotification(target: endpoint.id, percent: Int(round(endpoint.volume * 100)), muted: nextMute)
        print("\(endpoint.name): \(nextMute ? "Muted" : "Unmuted")")
    default:
        fputs("Unknown action '\(action)'\n", stderr)
        return 1
    }
    return 0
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

    if first == "status" || first == "list" {
        let snap = engine.detectAndReadSnapshot(probeDDC: true)
        if args.contains("--json") {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? enc.encode(snap), let str = String(data: data, encoding: .utf8) {
                print(str)
            }
            return 0
        }

        let cPct = Int(round(snap.combinedVolume * 100))
        print("Active Output : \(snap.activeOutputName)\(snap.isMultiOutputActive ? " (Multi-Output)" : "")")
        print("Profile Mode  : \(snap.balanceMode.label)")
        print("Detected      : \(snap.discoverySummary)")
        print("Combined      : \(cPct)%\(snap.combinedMuted ? " [MUTED]" : "")")
        for ep in snap.endpoints {
            let pct = Int(round(ep.volume * 100))
            let muteTag = ep.isMuted ? " [MUTED]" : ""
            print("  • \(ep.name) [\(ep.role.label) | \(ep.subtitle)] : \(ep.isControllable ? "\(pct)%\(muteTag)" : "No volume control")")
        }
        if !snap.excludedEndpoints.isEmpty {
            print("Hidden (Headphones / Excluded):")
            for ex in snap.excludedEndpoints {
                print("  - \(ex.name) (\(ex.exclusionReason ?? "Excluded"))")
            }
        }
        return 0
    }

    if first == "detect" {
        let snap = engine.recalibrateFromDetection(syncDDC: true)
        VolumeStateStore.postExternalChangeNotification(
            target: "detect",
            percent: Int(round(snap.combinedVolume * 100)),
            muted: snap.combinedMuted
        )
        print("Detected: \(snap.discoverySummary)")
        for ep in snap.endpoints {
            let pct = Int(round(ep.volume * 100))
            print("  • \(ep.name) [\(ep.subtitle)] -> \(pct)%")
        }
        return 0
    }

    if first == "mode" || first == "balance" || first == "profile" {
        guard args.count >= 2 else {
            fputs("Error: specify 'flat', 'stereo-mix', 'voice', or 'custom'\n", stderr)
            return 1
        }
        let snap = engine.detectAndReadSnapshot(probeDDC: true)
        let modeArg = args[1].lowercased()
        let mode: BalanceMode
        switch modeArg {
        case "flat", "match", "sync": mode = .flat
        case "stereo-mix", "stereomix", "stereo-bass", "stereobass", "stereo", "mix", "keep": mode = .stereoMix
        case "voice", "vocal", "speech": mode = .voice
        case "custom": mode = .custom
        default:
            fputs("Unknown mode '\(args[1])'. Use flat, stereo-mix, voice, or custom.\n", stderr)
            return 1
        }
        let applied = engine.applyBalanceMode(mode, endpoints: snap.endpoints, currentCombined: snap.combinedVolume, syncDDC: true)
        let newCombined = applied.isEmpty
            ? Int(round(snap.combinedVolume * 100))
            : Int(round((applied.values.reduce(0, +) / Double(applied.count)) * 100))
        VolumeStateStore.postExternalChangeNotification(target: "mode", percent: newCombined, muted: false)
        print("Mode: \(mode.label)")
        for ep in snap.endpoints where ep.isControllable {
            let pct = Int(round((applied[ep.id] ?? ep.volume) * 100))
            print("  • \(ep.name): \(pct)%")
        }
        return 0
    }

    if first.lowercased() == "device" {
        guard args.count >= 3 else {
            fputs("Usage: marc device <name|id> <action> [value]\n", stderr)
            return 1
        }
        let query = args[1].lowercased()
        let snap = engine.detectAndReadSnapshot(probeDDC: true)
        guard let ep = snap.endpoints.first(where: {
            $0.id.lowercased() == query || $0.name.lowercased().contains(query)
        }) else {
            fputs("No permitted endpoint matching '\(args[1])'. Run 'marc list' to inspect devices.\n", stderr)
            return 1
        }
        let actionRaw = args[2].lowercased()
        let valueArg = args.count >= 4 ? Double(args[3]) : nil
        let resolvedAction = Double(actionRaw) != nil ? "set" : actionRaw
        let resolvedValue = Double(actionRaw) ?? valueArg
        return runEndpointAction(engine: engine, endpoint: ep, allEndpoints: snap.endpoints, action: resolvedAction, valueArg: resolvedValue)
    }

    let target: String
    switch first.lowercased() {
    case "combined", "all", "multi": target = "combined"
    case "mac", "mini", "macmini": target = "mac"
    case "desktop", "benq", "monitor", "display": target = "desktop"
    default:
        fputs("Unknown target '\(first)'. Use combined, mac, desktop, or device <name>.\n", stderr)
        return 1
    }

    let action = args.count >= 2 ? args[1].lowercased() : "get"
    let valueArg = args.count >= 3 ? Double(args[2]) : nil

    let resolvedAction: String
    let resolvedValue: Double?
    if let num = Double(action) {
        resolvedAction = "set"
        resolvedValue = num
    } else {
        resolvedAction = action
        resolvedValue = valueArg
    }

    let snap = engine.detectAndReadSnapshot(probeDDC: target != "mac")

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
            engine.setCombinedVolume(norm, endpoints: snap.endpoints, syncDDC: true)
            let outPct = Int(round(norm * 100))
            VolumeStateStore.postExternalChangeNotification(target: "combined", percent: outPct, muted: false)
            print("Combined: \(outPct)%")
        case "up":
            let step = (resolvedValue ?? defaultStepPercent) / 100.0
            let norm = min(max(snap.combinedVolume + step, 0.0), 1.0)
            engine.setCombinedVolume(norm, endpoints: snap.endpoints, syncDDC: true)
            let outPct = Int(round(norm * 100))
            VolumeStateStore.postExternalChangeNotification(target: "combined", percent: outPct, muted: false)
            print("Combined: \(outPct)%")
        case "down":
            let step = (resolvedValue ?? defaultStepPercent) / 100.0
            let norm = min(max(snap.combinedVolume - step, 0.0), 1.0)
            engine.setCombinedVolume(norm, endpoints: snap.endpoints, syncDDC: true)
            let outPct = Int(round(norm * 100))
            VolumeStateStore.postExternalChangeNotification(target: "combined", percent: outPct, muted: false)
            print("Combined: \(outPct)%")
        case "mute":
            engine.setCombinedMute(true, endpoints: snap.endpoints, syncDDC: true)
            VolumeStateStore.postExternalChangeNotification(target: "combined", percent: Int(round(snap.combinedVolume * 100)), muted: true)
            print("Combined: Muted")
        case "unmute":
            engine.setCombinedMute(false, endpoints: snap.endpoints, syncDDC: true)
            VolumeStateStore.postExternalChangeNotification(target: "combined", percent: Int(round(snap.combinedVolume * 100)), muted: false)
            print("Combined: Unmuted")
        case "toggle", "toggle-mute":
            let nextMute = !snap.combinedMuted
            engine.setCombinedMute(nextMute, endpoints: snap.endpoints, syncDDC: true)
            VolumeStateStore.postExternalChangeNotification(target: "combined", percent: Int(round(snap.combinedVolume * 100)), muted: nextMute)
            print("Combined: \(nextMute ? "Muted" : "Unmuted")")
        default:
            fputs("Unknown action '\(resolvedAction)'\n", stderr)
            return 1
        }

    case "mac":
        guard let ep = snap.macEndpoint else {
            fputs("Mac built-in speaker unavailable.\n", stderr)
            return 1
        }
        return runEndpointAction(engine: engine, endpoint: ep, allEndpoints: snap.endpoints, action: resolvedAction, valueArg: resolvedValue)

    case "desktop":
        guard let ep = snap.desktopEndpoint else {
            fputs("External display speaker unavailable.\n", stderr)
            return 1
        }
        return runEndpointAction(engine: engine, endpoint: ep, allEndpoints: snap.endpoints, action: resolvedAction, valueArg: resolvedValue)

    default:
        return 1
    }

    return 0
}

exit(run())
