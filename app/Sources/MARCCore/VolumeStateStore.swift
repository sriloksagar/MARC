import Foundation

public enum BalanceMode: String, Codable, CaseIterable, Sendable {
    case flat
    case stereoMix
    case voice
    case custom

    public var label: String {
        switch self {
        case .flat: return "Flat"
        case .stereoMix: return "Stereo-Mix"
        case .voice: return "Voice"
        case .custom: return "Custom"
        }
    }

    public var description: String {
        switch self {
        case .flat: return "Equal % across outputs"
        case .stereoMix: return "Stereo fullness (75% / 45%)"
        case .voice: return "Vocal clarity (80% / 20%)"
        case .custom: return "Individual sliders unlocked"
        }
    }

    public var allowsIndividualControl: Bool {
        self == .custom
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw.lowercased() {
        case "flat", "matchpercent", "match": self = .flat
        case "stereomix", "stereo-mix", "stereobass", "stereo-bass", "keepbalance", "keep": self = .stereoMix
        case "voice", "vocal", "speech": self = .voice
        case "custom": self = .custom
        default: self = .stereoMix
        }
    }
}

public struct SharedVolumeConfig: Codable, Equatable, Sendable {
    public var balanceMode: BalanceMode
    public var anchorMaster: Double
    public var anchorLevels: [String: Double]
    public var customLevels: [String: Double]
    public var modeCombinedLevels: [String: Double]
    public var forceIncludedIDs: Set<String>
    public var forceExcludedIDs: Set<String>
    public var spatialMode: SpatialArrangementMode
    public var spatialPlacements: [String: SpatialPlacement]
    public var spatialDSPEnabled: Bool
    public var customDelayMs: [String: Double]

    public static let `default` = SharedVolumeConfig(
        balanceMode: .stereoMix,
        anchorMaster: 0.60,
        anchorLevels: [:],
        customLevels: [:],
        modeCombinedLevels: [:],
        forceIncludedIDs: [],
        forceExcludedIDs: [],
        spatialMode: .manual,
        spatialPlacements: [:],
        spatialDSPEnabled: true,
        customDelayMs: [:]
    )

    public init(
        balanceMode: BalanceMode = .stereoMix,
        anchorMaster: Double = 0.60,
        anchorLevels: [String: Double] = [:],
        customLevels: [String: Double] = [:],
        modeCombinedLevels: [String: Double] = [:],
        forceIncludedIDs: Set<String> = [],
        forceExcludedIDs: Set<String> = [],
        spatialMode: SpatialArrangementMode = .manual,
        spatialPlacements: [String: SpatialPlacement] = [:],
        spatialDSPEnabled: Bool = true,
        customDelayMs: [String: Double] = [:]
    ) {
        self.balanceMode = balanceMode
        self.anchorMaster = anchorMaster
        self.anchorLevels = anchorLevels
        self.customLevels = customLevels
        self.modeCombinedLevels = modeCombinedLevels
        self.forceIncludedIDs = forceIncludedIDs
        self.forceExcludedIDs = forceExcludedIDs
        self.spatialMode = spatialMode
        self.spatialPlacements = spatialPlacements
        self.spatialDSPEnabled = spatialDSPEnabled
        self.customDelayMs = customDelayMs
    }

    // Backwards-compatible decoding for v1/v2 config.json
    private enum CodingKeys: String, CodingKey {
        case balanceMode, anchorMaster, anchorLevels, customLevels, modeCombinedLevels, forceIncludedIDs, forceExcludedIDs
        case spatialMode, spatialPlacements, spatialDSPEnabled, customDelayMs
        case anchorMac, anchorDesktop
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        balanceMode = (try? c.decode(BalanceMode.self, forKey: .balanceMode)) ?? .stereoMix
        anchorMaster = (try? c.decode(Double.self, forKey: .anchorMaster)) ?? 0.60
        anchorLevels = (try? c.decode([String: Double].self, forKey: .anchorLevels)) ?? [:]
        customLevels = (try? c.decode([String: Double].self, forKey: .customLevels)) ?? [:]
        modeCombinedLevels = (try? c.decode([String: Double].self, forKey: .modeCombinedLevels)) ?? [:]
        forceIncludedIDs = (try? c.decode(Set<String>.self, forKey: .forceIncludedIDs)) ?? []
        forceExcludedIDs = (try? c.decode(Set<String>.self, forKey: .forceExcludedIDs)) ?? []
        spatialMode = (try? c.decode(SpatialArrangementMode.self, forKey: .spatialMode)) ?? .manual
        spatialPlacements = (try? c.decode([String: SpatialPlacement].self, forKey: .spatialPlacements)) ?? [:]
        spatialDSPEnabled = (try? c.decode(Bool.self, forKey: .spatialDSPEnabled)) ?? true
        customDelayMs = (try? c.decode([String: Double].self, forKey: .customDelayMs)) ?? [:]

        // Migrate v1 anchors if present
        if anchorLevels.isEmpty {
            if let mac = try? c.decode(Double.self, forKey: .anchorMac) {
                anchorLevels["BuiltInSpeakerDevice"] = mac
            }
            if let desk = try? c.decode(Double.self, forKey: .anchorDesktop) {
                anchorLevels["__legacy_desktop__"] = desk
            }
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(balanceMode, forKey: .balanceMode)
        try c.encode(anchorMaster, forKey: .anchorMaster)
        try c.encode(anchorLevels, forKey: .anchorLevels)
        try c.encode(customLevels, forKey: .customLevels)
        try c.encode(modeCombinedLevels, forKey: .modeCombinedLevels)
        try c.encode(forceIncludedIDs, forKey: .forceIncludedIDs)
        try c.encode(forceExcludedIDs, forKey: .forceExcludedIDs)
        try c.encode(spatialMode, forKey: .spatialMode)
        try c.encode(spatialPlacements, forKey: .spatialPlacements)
        try c.encode(spatialDSPEnabled, forKey: .spatialDSPEnabled)
        try c.encode(customDelayMs, forKey: .customDelayMs)
    }
}

public enum VolumeStateStore {
    public static let stateChangedNotification = Notification.Name("com.srilok.marc.stateDidChange")

    private static var configURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("MARC/config.json")
    }

    public static func load() -> SharedVolumeConfig {
        load(from: configURL)
    }

    public static func load(from url: URL) -> SharedVolumeConfig {
        guard let data = try? Data(contentsOf: url),
              let cfg = try? JSONDecoder().decode(SharedVolumeConfig.self, from: data) else {
            return .default
        }
        return cfg
    }

    public static func save(_ config: SharedVolumeConfig) {
        save(config, to: configURL)
    }

    public static func save(_ config: SharedVolumeConfig, to url: URL) {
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
