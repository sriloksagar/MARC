import Foundation

/// Context passed into each modular volume mix rule.
public struct VolumeMixContext: Sendable {
    public let endpoints: [AudioEndpoint]
    public let profiles: [String: SpeakerAcousticProfile]
    public let fallbackLevel: Double
    public let config: SharedVolumeConfig

    public var hasHighWattageSpeakers: Bool {
        profiles.values.contains { $0.powerTier.isHighWattage }
    }

    public var highWattageCount: Int {
        profiles.values.filter { $0.powerTier.isHighWattage }.count
    }

    public var hasCompactOrDisplay: Bool {
        profiles.values.contains { !$0.powerTier.isHighWattage }
    }

    public var hasBuiltInCenter: Bool {
        endpoints.contains { $0.role == .nearFieldCenter }
    }

    public var hasDesktopExternal: Bool {
        profiles.values.contains { $0.powerTier == .desktopFullRange }
    }

    public var centeredEndpointIDs: Set<String> {
        Set(endpoints.filter {
            (config.spatialPlacements[$0.id]?.direction ?? .center).isCenteredHorizontally
        }.map(\.id))
    }

    /// Multi-woofer room coupling attenuation when 2+ high-wattage bass speakers play simultaneously.
    public var multiBassCouplingTrim: Double {
        let n = highWattageCount
        guard n > 1 else { return 1.0 }
        // Prevents +3 to +6 dB low-end stacking when Marshall Acton II + JBL play together
        return max(0.68, 1.0 / pow(Double(n), 0.32))
    }

    public func profile(for ep: AudioEndpoint) -> SpeakerAcousticProfile {
        profiles[ep.id] ?? SpeakerAcousticClassifier.classify(ep)
    }

    public func isPlacedOnSide(_ ep: AudioEndpoint) -> Bool {
        let dir = config.spatialPlacements[ep.id]?.direction ?? .center
        return dir == .left || dir == .right
    }
}

/// Pluggable volume computation strategy for a preset/mode.
public protocol VolumeMixRule: Sendable {
    func computeLevels(in context: VolumeMixContext) -> [String: Double]
}

/// Modular registry orchestrating per-mode mixing strategies.
public enum VolumeMixEngine {
    private static let flatRule = FlatMixRule()
    private static let stereoMixRule = StereoMixRule()
    private static let voiceRule = VoiceMixRule()
    private static let customRule = CustomMixRule()

    public static func computePresetLevels(
        mode: BalanceMode,
        endpoints: [AudioEndpoint],
        fallbackLevel: Double,
        config: SharedVolumeConfig
    ) -> [String: Double] {
        let controllable = endpoints.filter { $0.isControllable }
        guard !controllable.isEmpty else { return [:] }

        let context = VolumeMixContext(
            endpoints: controllable,
            profiles: SpeakerAcousticClassifier.classifyAll(controllable),
            fallbackLevel: clamp01(fallbackLevel),
            config: config
        )

        let raw: [String: Double]
        switch mode {
        case .flat:      raw = flatRule.computeLevels(in: context)
        case .stereoMix: raw = stereoMixRule.computeLevels(in: context)
        case .voice:     raw = voiceRule.computeLevels(in: context)
        case .custom:    raw = customRule.computeLevels(in: context)
        }
        return raw.mapValues(clamp01)
    }

    fileprivate static func clamp01(_ v: Double) -> Double {
        min(max(v, 0.0), 1.0)
    }
}

// MARK: - Individual Mode Strategies

/// Equal perceived loudness across speakers:
/// - Small-speaker setups preserve exact equal %.
/// - Mixed small + high-wattage setups scale down 35W–60W+ powered speakers inversely to their SPL/bass boost.
private struct FlatMixRule: VolumeMixRule {
    func computeLevels(in context: VolumeMixContext) -> [String: Double] {
        let base = context.fallbackLevel
        var result: [String: Double] = [:]

        // Pure small/desktop setup: exact 1:1 equal %
        guard context.hasHighWattageSpeakers else {
            for ep in context.endpoints {
                result[ep.id] = base
            }
            return result
        }

        // Only high-wattage speakers (e.g. Marshall Acton II + JBL Charge): match to gentlest high-watt speaker
        if !context.hasCompactOrDisplay {
            let minGain = context.profiles.values.map(\.perceivedGainFactor).min() ?? 1.7
            for ep in context.endpoints {
                let factor = context.profile(for: ep).perceivedGainFactor
                let ratio = min(1.0, minGain / max(factor, 0.5))
                result[ep.id] = base * ratio
            }
            return result
        }

        // Mixed desk speakers + big powered speakers: normalize SPL & trim multi-bass stacking
        let trim = context.multiBassCouplingTrim
        for ep in context.endpoints {
            let prof = context.profile(for: ep)
            switch prof.powerTier {
            case .compactNearField, .desktopDisplay, .desktopFullRange:
                result[ep.id] = base
            case .portableHighWatt:
                // ~35W portable speaker (JBL Charge): ~0.58x solo, ~0.46x with 2+ big speakers
                result[ep.id] = base * 0.58 * trim
            case .roomHighWatt:
                // ~60W+ home bass speaker (Marshall Acton II): ~0.44x solo, ~0.35x with 2+ big speakers
                result[ep.id] = base * 0.44 * trim
            }
        }
        return result
    }
}

/// Stereo-Mix:
/// - Mac mini + BenQ legacy baseline remains exact 75% / 45%.
/// - With big bass speakers (Marshall Acton II, JBL Charge), near-field desk speakers hold mid/high clarity
///   while powered speakers share a controlled bass budget so low frequencies stay warm instead of muddy.
private struct StereoMixRule: VolumeMixRule {
    func computeLevels(in context: VolumeMixContext) -> [String: Double] {
        var result: [String: Double] = [:]
        let centered = context.centeredEndpointIDs
        let hasCentered = !centered.isEmpty

        if context.hasHighWattageSpeakers {
            let trim = context.multiBassCouplingTrim
            for ep in context.endpoints {
                let prof = context.profile(for: ep)
                var level: Double
                switch prof.powerTier {
                case .compactNearField:
                    level = context.hasDesktopExternal ? 0.38 : 0.75
                case .desktopDisplay:
                    // Slight lift (+3%) so screen-level highs stay crisp over room bass
                    level = 0.48
                case .desktopFullRange:
                    level = 0.68
                case .portableHighWatt:
                    // 35W JBL Charge: 38% solo big, ~30% alongside another big speaker
                    level = 0.38 * trim
                case .roomHighWatt:
                    // 60W Marshall Acton II: 30% solo big, ~24% alongside JBL Charge
                    level = 0.30 * trim
                }
                if context.isPlacedOnSide(ep) && hasCentered {
                    level -= 0.05
                }
                result[ep.id] = level
            }
            return result
        }

        // Pure desktop setup without high-wattage Bluetooth/room speakers
        for ep in context.endpoints {
            var level: Double
            if context.hasDesktopExternal {
                switch ep.role {
                case .externalFullRange: level = 0.75
                case .displayStereo:     level = 0.45
                case .bluetoothSpeaker:  level = 0.50
                case .nearFieldCenter:   level = 0.30
                }
            } else {
                switch ep.role {
                case .nearFieldCenter:   level = 0.75
                case .displayStereo:     level = 0.45
                case .bluetoothSpeaker:  level = 0.50
                case .externalFullRange: level = 0.75
                }
            }
            if context.isPlacedOnSide(ep) && hasCentered {
                level -= 0.05
            }
            result[ep.id] = level
        }
        return result
    }
}

/// Voice clarity preset:
/// - Locks 80% onto the clearest centered near-field speaker (minimal bass boom).
/// - Attenuates high-wattage bass speakers to ~10–15% so 50–150 Hz warmth never masks speech consonants.
private struct VoiceMixRule: VolumeMixRule {
    func computeLevels(in context: VolumeMixContext) -> [String: Double] {
        var result: [String: Double] = [:]
        let centered = context.centeredEndpointIDs

        // Pick primary vocal anchor: best vocalClarityScore among centered speakers (or overall if none centered)
        let candidatePool = centered.isEmpty
            ? context.endpoints
            : context.endpoints.filter { centered.contains($0.id) }
        let primaryVocalID = candidatePool.max { a, b in
            context.profile(for: a).vocalClarityScore < context.profile(for: b).vocalClarityScore
        }?.id

        let bassTrim = context.multiBassCouplingTrim

        for ep in context.endpoints {
            if ep.id == primaryVocalID {
                result[ep.id] = 0.80
                continue
            }

            let prof = context.profile(for: ep)
            switch prof.powerTier {
            case .compactNearField:
                result[ep.id] = 0.25
            case .desktopDisplay:
                result[ep.id] = 0.20
            case .desktopFullRange:
                result[ep.id] = 0.25
            case .portableHighWatt:
                // Gentle voice bed on JBL without bass mud
                result[ep.id] = 0.15 * bassTrim
            case .roomHighWatt:
                // Strong attenuation on 60W Marshall Acton II so speech stays crisp
                result[ep.id] = 0.11 * bassTrim
            }
        }
        return result
    }
}

/// Custom preset: preserves explicit per-endpoint slider levels untouched.
private struct CustomMixRule: VolumeMixRule {
    func computeLevels(in context: VolumeMixContext) -> [String: Double] {
        var result: [String: Double] = [:]
        for ep in context.endpoints {
            result[ep.id] = context.config.customLevels[ep.id] ?? ep.volume
        }
        return result
    }
}
