import Foundation

public enum SpatialArrangementMode: String, Codable, CaseIterable, Sendable {
    case automatic
    case manual

    public var label: String {
        switch self {
        case .automatic: return "Automatic"
        case .manual: return "Manual"
        }
    }
}

/// 5 directional keys assignable to each audio source.
public enum SpatialDirection: String, Codable, CaseIterable, Sendable {
    case center
    case up
    case down
    case left
    case right

    public var label: String {
        switch self {
        case .center: return "Center"
        case .up: return "Up"
        case .down: return "Down"
        case .left: return "Left"
        case .right: return "Right"
        }
    }

    public var symbol: String {
        switch self {
        case .center: return "circle.inset.filled"
        case .up: return "arrow.up"
        case .down: return "arrow.down"
        case .left: return "arrow.left"
        case .right: return "arrow.right"
        }
    }

    public var shortKey: String {
        switch self {
        case .center: return "•"
        case .up: return "↑"
        case .down: return "↓"
        case .left: return "←"
        case .right: return "→"
        }
    }

    /// Horizontal offset (-1 = Left, 0 = Center, +1 = Right)
    public var panX: Double {
        switch self {
        case .left: return -1.0
        case .right: return 1.0
        case .center, .up, .down: return 0.0
        }
    }

    public var isCenteredHorizontally: Bool {
        panX == 0.0
    }
}

public enum SpatialDistance: String, Codable, CaseIterable, Sendable {
    case close
    case normal
    case far

    public var label: String {
        switch self {
        case .close: return "Close"
        case .normal: return "Normal"
        case .far: return "Far"
        }
    }

    /// Mix offset applied to preset levels to compensate for physical distance
    public var gainAdjustment: Double {
        switch self {
        case .close: return -0.10
        case .normal: return 0.0
        case .far: return 0.12
        }
    }
}

public struct SpatialPlacement: Codable, Equatable, Sendable {
    public var direction: SpatialDirection
    public var distance: SpatialDistance
    public var measuredDB: Double?

    public static let `default` = SpatialPlacement(direction: .center, distance: .normal, measuredDB: nil)

    public init(direction: SpatialDirection = .center, distance: SpatialDistance = .normal, measuredDB: Double? = nil) {
        self.direction = direction
        self.distance = distance
        self.measuredDB = measuredDB
    }

    public var summary: String {
        var parts = [direction.label]
        if distance != .normal {
            parts.append(distance.label)
        }
        return parts.joined(separator: " • ")
    }
}

public struct AcousticProbeResult: Equatable, Sendable {
    public let endpointID: String
    public let endpointName: String
    public let placement: SpatialPlacement
    public let peakDB: Double
    public let rmsDB: Double
    public let ildDB: Double? // Positive = louder on Right mic, Negative = louder on Left mic
}

public struct AcousticScanReport: Equatable, Sendable {
    public let success: Bool
    public let inputDeviceName: String?
    public let inputChannels: Int
    public let results: [AcousticProbeResult]
    public let message: String
}
