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

public struct SpatialGridCell: Hashable, Codable, Sendable {
    public var col: Int // 0 = Left, 1 = Center, 2 = Right
    public var row: Int // 0 = Top,  1 = Middle, 2 = Bottom

    public init(col: Int, row: Int) {
        self.col = min(max(col, 0), 2)
        self.row = min(max(row, 0), 2)
    }

    public var direction: SpatialDirection {
        if col == 0 { return .left }
        if col == 2 { return .right }
        if row == 0 { return .up }
        if row == 2 { return .down }
        return .center
    }

    public static func from(direction: SpatialDirection) -> SpatialGridCell {
        switch direction {
        case .up:     return SpatialGridCell(col: 1, row: 0)
        case .left:   return SpatialGridCell(col: 0, row: 1)
        case .center: return SpatialGridCell(col: 1, row: 1)
        case .right:  return SpatialGridCell(col: 2, row: 1)
        case .down:   return SpatialGridCell(col: 1, row: 2)
        }
    }

    public static func preferredCells(for direction: SpatialDirection) -> [SpatialGridCell] {
        switch direction {
        case .up:
            return [
                SpatialGridCell(col: 1, row: 0), SpatialGridCell(col: 1, row: 1),
                SpatialGridCell(col: 0, row: 0), SpatialGridCell(col: 2, row: 0),
                SpatialGridCell(col: 1, row: 2), SpatialGridCell(col: 0, row: 1),
                SpatialGridCell(col: 2, row: 1), SpatialGridCell(col: 0, row: 2), SpatialGridCell(col: 2, row: 2)
            ]
        case .down:
            return [
                SpatialGridCell(col: 1, row: 2), SpatialGridCell(col: 1, row: 1),
                SpatialGridCell(col: 0, row: 2), SpatialGridCell(col: 2, row: 2),
                SpatialGridCell(col: 1, row: 0), SpatialGridCell(col: 0, row: 1),
                SpatialGridCell(col: 2, row: 1), SpatialGridCell(col: 0, row: 0), SpatialGridCell(col: 2, row: 0)
            ]
        case .left:
            return [
                SpatialGridCell(col: 0, row: 1), SpatialGridCell(col: 0, row: 0),
                SpatialGridCell(col: 0, row: 2), SpatialGridCell(col: 1, row: 1),
                SpatialGridCell(col: 1, row: 0), SpatialGridCell(col: 1, row: 2),
                SpatialGridCell(col: 2, row: 1), SpatialGridCell(col: 2, row: 0), SpatialGridCell(col: 2, row: 2)
            ]
        case .right:
            return [
                SpatialGridCell(col: 2, row: 1), SpatialGridCell(col: 2, row: 0),
                SpatialGridCell(col: 2, row: 2), SpatialGridCell(col: 1, row: 1),
                SpatialGridCell(col: 1, row: 0), SpatialGridCell(col: 1, row: 2),
                SpatialGridCell(col: 0, row: 1), SpatialGridCell(col: 0, row: 0), SpatialGridCell(col: 0, row: 2)
            ]
        case .center:
            return [
                SpatialGridCell(col: 1, row: 1), SpatialGridCell(col: 1, row: 0),
                SpatialGridCell(col: 1, row: 2), SpatialGridCell(col: 0, row: 1),
                SpatialGridCell(col: 2, row: 1), SpatialGridCell(col: 0, row: 0),
                SpatialGridCell(col: 2, row: 0), SpatialGridCell(col: 0, row: 2), SpatialGridCell(col: 2, row: 2)
            ]
        }
    }
}

public struct SpatialPlacement: Codable, Equatable, Sendable {
    public var direction: SpatialDirection
    public var distance: SpatialDistance
    public var measuredDB: Double?
    public var gridCol: Int?
    public var gridRow: Int?

    public static let `default` = SpatialPlacement(direction: .center, distance: .normal, measuredDB: nil, gridCol: 1, gridRow: 1)

    public init(
        direction: SpatialDirection = .center,
        distance: SpatialDistance = .normal,
        measuredDB: Double? = nil,
        gridCol: Int? = nil,
        gridRow: Int? = nil
    ) {
        self.direction = direction
        self.distance = distance
        self.measuredDB = measuredDB
        self.gridCol = gridCol
        self.gridRow = gridRow
    }

    public var gridCell: SpatialGridCell {
        if let c = gridCol, let r = gridRow {
            return SpatialGridCell(col: c, row: r)
        }
        return SpatialGridCell.from(direction: direction)
    }

    public var summary: String {
        direction.label
    }

    /// Assigns unique 3x3 cells for all live endpoints without overlapping tiles.
    public static func resolveGridLayout(
        endpoints: [AudioEndpoint],
        placements: [String: SpatialPlacement]
    ) -> [String: SpatialGridCell] {
        var resolved: [String: SpatialGridCell] = [:]
        var occupied = Set<SpatialGridCell>()

        // 1. Respect explicit non-colliding saved placements first
        for ep in endpoints {
            if let saved = placements[ep.id], saved.gridCol != nil, saved.gridRow != nil {
                let cell = saved.gridCell
                if !occupied.contains(cell) {
                    resolved[ep.id] = cell
                    occupied.insert(cell)
                }
            }
        }

        // 2. Place remaining endpoints cleanly into unoccupied 3x3 slots
        for ep in endpoints where resolved[ep.id] == nil {
            let candidates: [SpatialGridCell]
            if let saved = placements[ep.id] {
                candidates = SpatialGridCell.preferredCells(for: saved.direction)
            } else {
                switch ep.role {
                case .nearFieldCenter:
                    candidates = SpatialGridCell.preferredCells(for: .center)
                case .displayStereo:
                    candidates = SpatialGridCell.preferredCells(for: .up)
                case .externalFullRange, .bluetoothSpeaker:
                    candidates = [
                        SpatialGridCell(col: 0, row: 1), SpatialGridCell(col: 2, row: 1),
                        SpatialGridCell(col: 1, row: 1), SpatialGridCell(col: 1, row: 0),
                        SpatialGridCell(col: 1, row: 2), SpatialGridCell(col: 0, row: 0),
                        SpatialGridCell(col: 2, row: 0), SpatialGridCell(col: 0, row: 2),
                        SpatialGridCell(col: 2, row: 2)
                    ]
                }
            }
            if let free = candidates.first(where: { !occupied.contains($0) }) {
                resolved[ep.id] = free
                occupied.insert(free)
            }
        }
        return resolved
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
