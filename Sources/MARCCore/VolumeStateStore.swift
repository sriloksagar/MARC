import Foundation

public enum BalanceMode: String, Codable, CaseIterable, Sendable {
    case flat
    case stereoMix
    case voice

    public var label: String {
        switch self {
        case .flat: return "Flat"
        case .stereoMix: return "Stereo-Mix"
        case .voice: return "Voice"
        }
    }

    public var description: String {
        switch self {
        case .flat: return "Equal % on Mac & BenQ"
        case .stereoMix: return "Mac 75% • BenQ 40%"
        case .voice: return "Mac 80% • BenQ 20%"
        }
    }

    /// Default target levels (Mac, BenQ) for preset profiles.
    public var presetLevels: (mac: Double, desktop: Double)? {
        switch self {
        case .flat: return nil
        case .stereoMix: return (0.75, 0.40)
        case .voice: return (0.80, 0.20)
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw.lowercased() {
        case "flat", "matchpercent", "match": self = .flat
        case "stereomix", "stereo-mix", "stereobass", "stereo-bass", "keepbalance", "keep": self = .stereoMix
        case "voice": self = .voice
        default: self = .stereoMix
        }
    }
}

public struct SharedVolumeConfig: Codable, Equatable, Sendable {
    public var balanceMode: BalanceMode
    public var anchorMaster: Double
    public var anchorMac: Double
    public var anchorDesktop: Double

    public static let `default` = SharedVolumeConfig(
        balanceMode: .stereoMix,
        anchorMaster: 0.575,
        anchorMac: 0.75,
        anchorDesktop: 0.40
    )
}

public enum VolumeStateStore {
    public static let stateChangedNotification = Notification.Name("com.srilok.marc.stateDidChange")

    private static var configURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("MARC/config.json")
    }

    public static func load() -> SharedVolumeConfig {
        guard let data = try? Data(contentsOf: configURL),
              let cfg = try? JSONDecoder().decode(SharedVolumeConfig.self, from: data) else {
            return .default
        }
        return cfg
    }

    public static func save(_ config: SharedVolumeConfig) {
        let url = configURL
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(config) {
            try? data.write(to: url, options: .atomic)
        }
    }

    public static func postExternalChangeNotification(target: String, percent: Int, muted: Bool) {
        DistributedNotificationCenter.default().postNotificationName(
            stateChangedNotification,
            object: nil,
            userInfo: [
                "target": target,
                "percent": percent,
                "muted": muted
            ],
            deliverImmediately: true
        )
    }
}
