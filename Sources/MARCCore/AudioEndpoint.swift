import Foundation
import CoreAudio

public enum EndpointControlKind: Codable, Equatable, Sendable {
    case coreAudio
    case ddc(maxValue: Int)
    case unsupported

    public var isControllable: Bool {
        switch self {
        case .coreAudio, .ddc: return true
        case .unsupported: return false
        }
    }
}

public enum EndpointRole: String, Codable, Equatable, Sendable {
    case nearFieldCenter    // Built-in Mac speakers (Mac mini, Mac Studio, iMac, MacBook)
    case displayStereo      // External monitor speakers (HDMI / DP / USB-C)
    case externalFullRange  // USB speakers/DACs, Thunderbolt, Line-Out, AirPlay
    case bluetoothSpeaker   // Non-headphone Bluetooth speakers / soundbars

    public var label: String {
        switch self {
        case .nearFieldCenter: return "Mac Built-in"
        case .displayStereo: return "Display"
        case .externalFullRange: return "External"
        case .bluetoothSpeaker: return "Bluetooth"
        }
    }

    public var defaultSymbol: String {
        switch self {
        case .nearFieldCenter: return "macmini.fill"
        case .displayStereo: return "display"
        case .externalFullRange: return "hifispeaker.2.fill"
        case .bluetoothSpeaker: return "dot.radiowaves.left.and.right"
        }
    }
}

public struct AudioEndpoint: Identifiable, Codable, Equatable, Sendable {
    public let id: String // Stable UID (CoreAudio UID or ddc:<serviceKey>)
    public let coreAudioID: AudioDeviceID
    public let ddcKey: String?
    public let name: String
    public let role: EndpointRole
    public let controlKind: EndpointControlKind
    public let transportLabel: String
    public let isHeadphone: Bool
    public let exclusionReason: String?
    public var isIncluded: Bool
    public var volume: Double
    public var rawDDCVolume: Int?
    public var maxDDCVolume: Int?
    public var isMuted: Bool
    public let inActiveMultiOutput: Bool

    public init(
        id: String,
        coreAudioID: AudioDeviceID,
        ddcKey: String?,
        name: String,
        role: EndpointRole,
        controlKind: EndpointControlKind,
        transportLabel: String,
        isHeadphone: Bool,
        exclusionReason: String?,
        isIncluded: Bool,
        volume: Double,
        rawDDCVolume: Int?,
        maxDDCVolume: Int?,
        isMuted: Bool,
        inActiveMultiOutput: Bool
    ) {
        self.id = id
        self.coreAudioID = coreAudioID
        self.ddcKey = ddcKey
        self.name = name
        self.role = role
        self.controlKind = controlKind
        self.transportLabel = transportLabel
        self.isHeadphone = isHeadphone
        self.exclusionReason = exclusionReason
        self.isIncluded = isIncluded
        self.volume = volume
        self.rawDDCVolume = rawDDCVolume
        self.maxDDCVolume = maxDDCVolume
        self.isMuted = isMuted
        self.inActiveMultiOutput = inActiveMultiOutput
    }

    public var subtitle: String {
        switch controlKind {
        case .coreAudio:
            return "\(transportLabel) • CoreAudio"
        case .ddc(let maxVal):
            let raw = rawDDCVolume ?? Int(round(volume * Double(max(maxVal, 1))))
            return "DDC \(raw)/\(maxVal)"
        case .unsupported:
            return "\(transportLabel) • No Vol Control"
        }
    }

    public var isControllable: Bool {
        controlKind.isControllable
    }
}

public struct DiscoverySnapshot: Codable, Equatable, Sendable {
    public let permittedEndpoints: [AudioEndpoint]
    public let excludedEndpoints: [AudioEndpoint]
    public let activeOutputName: String
    public let isMultiOutputActive: Bool
    public let summary: String
    public let timestamp: Date
}
