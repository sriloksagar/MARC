import Foundation

/// Physical wattage and low-frequency output tier for an audio endpoint.
public enum SpeakerPowerTier: Int, Codable, Comparable, CaseIterable, Sendable {
    /// ~2–5 W built-in laptop/Mac mini drivers: strong vocal clarity, minimal sub-bass.
    case compactNearField = 0
    /// ~3–10 W monitor speakers (HDMI/DisplayPort/USB-C): bright upper-mids/highs, light bass.
    case desktopDisplay = 1
    /// ~10–25 W wired desktop 2.0 / USB audio speakers: balanced desktop range.
    case desktopFullRange = 2
    /// ~25–45 W portable powered Bluetooth/wireless speakers (e.g. JBL Charge/Flip, Bose SoundLink).
    case portableHighWatt = 3
    /// ~50 W+ powered home speakers, woofers, or soundbars (e.g. Marshall Acton/Stanmore, HomePod, Sonos).
    case roomHighWatt = 4

    public static func < (lhs: SpeakerPowerTier, rhs: SpeakerPowerTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var isHighWattage: Bool {
        self >= .portableHighWatt
    }

    public var label: String {
        switch self {
        case .compactNearField: return "Near-Field (~5W)"
        case .desktopDisplay:   return "Display (~6W)"
        case .desktopFullRange: return "Desktop (~20W)"
        case .portableHighWatt: return "High-Watt Portable (~35W)"
        case .roomHighWatt:     return "High-Watt Bass (~60W+)"
        }
    }
}

/// Acoustic signature derived from device hardware name, role, and transport.
public struct SpeakerAcousticProfile: Equatable, Sendable {
    public let powerTier: SpeakerPowerTier
    /// Relative acoustic loudness & low-end gain per % volume compared to a 5W near-field driver (1.0 = baseline).
    public let perceivedGainFactor: Double
    /// Suitability for clear near-field speech/vocals (0.0–1.0).
    public let vocalClarityScore: Double
    /// Low-frequency / bass projection strength (0.0–1.0).
    public let bassProjectionScore: Double
    public let signatureLabel: String

    public init(
        powerTier: SpeakerPowerTier,
        perceivedGainFactor: Double,
        vocalClarityScore: Double,
        bassProjectionScore: Double,
        signatureLabel: String
    ) {
        self.powerTier = powerTier
        self.perceivedGainFactor = perceivedGainFactor
        self.vocalClarityScore = vocalClarityScore
        self.bassProjectionScore = bassProjectionScore
        self.signatureLabel = signatureLabel
    }
}

/// Data-driven modular classifier mapping CoreAudio/DDC endpoints to acoustic power profiles.
public enum SpeakerAcousticClassifier {
    private struct ClassificationRule {
        let keywords: [String]
        let tier: SpeakerPowerTier
        let perceivedGainFactor: Double
        let vocalClarity: Double
        let bassProjection: Double
        let label: String
    }

    /// Ordered from highest-wattage home systems down to compact portables.
    private static let nameRules: [ClassificationRule] = [
        ClassificationRule(
            keywords: ["marshall", "acton", "stanmore", "woburn", "tufton", "stockwell", "kilburn"],
            tier: .roomHighWatt,
            perceivedGainFactor: 2.35,
            vocalClarity: 0.44,
            bassProjection: 0.95,
            label: "Marshall High-Watt Bass"
        ),
        ClassificationRule(
            keywords: ["homepod", "sonos", "soundbar", "subwoofer", "klipsch", "harman", "kardon", "devialet", "bose 900", "bose 700", "arc ", "beam", "kef", "audioengine a5", "jbl partybox", "jbl boombox"],
            tier: .roomHighWatt,
            perceivedGainFactor: 2.25,
            vocalClarity: 0.46,
            bassProjection: 0.92,
            label: "Room High-Watt Bass"
        ),
        ClassificationRule(
            keywords: ["jbl", "charge", "flip", "xtreme", "pulse", "bose", "soundlink", "sony srs", "ult field", "megaboom", "ue boom", "wonderboom", "soundcore", "anker", "tribit", "beats pill"],
            tier: .portableHighWatt,
            perceivedGainFactor: 1.75,
            vocalClarity: 0.52,
            bassProjection: 0.78,
            label: "Portable High-Watt Bass"
        ),
        ClassificationRule(
            keywords: ["audioengine", "edifier", "kanto", "presonus", "yamaha", "krk", "genelec", "pebble", "companion", "klipsch promedia"],
            tier: .desktopFullRange,
            perceivedGainFactor: 1.25,
            vocalClarity: 0.74,
            bassProjection: 0.58,
            label: "Desktop Monitors"
        )
    ]

    public static func classify(_ endpoint: AudioEndpoint) -> SpeakerAcousticProfile {
        let lower = endpoint.name.lowercased()
        if let rule = nameRules.first(where: { rule in
            rule.keywords.contains { lower.contains($0) }
        }) {
            return SpeakerAcousticProfile(
                powerTier: rule.tier,
                perceivedGainFactor: rule.perceivedGainFactor,
                vocalClarityScore: rule.vocalClarity,
                bassProjectionScore: rule.bassProjection,
                signatureLabel: rule.label
            )
        }

        switch endpoint.role {
        case .nearFieldCenter:
            return SpeakerAcousticProfile(
                powerTier: .compactNearField,
                perceivedGainFactor: 1.0,
                vocalClarityScore: 0.92,
                bassProjectionScore: 0.22,
                signatureLabel: "Near-Field Vocal"
            )
        case .displayStereo:
            return SpeakerAcousticProfile(
                powerTier: .desktopDisplay,
                perceivedGainFactor: 0.90,
                vocalClarityScore: 0.78,
                bassProjectionScore: 0.28,
                signatureLabel: "Display Stereo"
            )
        case .externalFullRange:
            return SpeakerAcousticProfile(
                powerTier: .desktopFullRange,
                perceivedGainFactor: 1.20,
                vocalClarityScore: 0.76,
                bassProjectionScore: 0.55,
                signatureLabel: "External Full-Range"
            )
        case .bluetoothSpeaker:
            return SpeakerAcousticProfile(
                powerTier: .portableHighWatt,
                perceivedGainFactor: 1.70,
                vocalClarityScore: 0.50,
                bassProjectionScore: 0.75,
                signatureLabel: "Bluetooth Speaker"
            )
        }
    }

    public static func classifyAll(_ endpoints: [AudioEndpoint]) -> [String: SpeakerAcousticProfile] {
        Dictionary(uniqueKeysWithValues: endpoints.map { ($0.id, classify($0)) })
    }
}
