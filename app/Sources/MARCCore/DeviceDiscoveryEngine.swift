import Foundation
import CoreAudio

public final class DeviceDiscoveryEngine: @unchecked Sendable {
    public let coreAudio: any CoreAudioQuerying
    public let ddcManager: any DDCDisplayQuerying
    public let bluetoothInspector: any BluetoothDeviceInspecting

    public init(
        coreAudio: any CoreAudioQuerying,
        ddcManager: any DDCDisplayQuerying,
        bluetoothInspector: any BluetoothDeviceInspecting = IOBluetoothDeviceInspector()
    ) {
        self.coreAudio = coreAudio
        self.ddcManager = ddcManager
        self.bluetoothInspector = bluetoothInspector
    }

    public func detectOutputs(probeDDC: Bool = true, config: SharedVolumeConfig = VolumeStateStore.load()) -> DiscoverySnapshot {
        let allDevices = coreAudio.allOutputDevices()
        let defaultID = coreAudio.defaultOutputDeviceID() ?? 0
        let activeOut = allDevices.first(where: { $0.id == defaultID })
        let activeName = activeOut?.name ?? "Unknown Output"
        let isSpatialVirtualActive = (activeOut?.uid == SpatialDriverInstaller.driverUID)
        let isMulti = (activeOut?.isAggregate ?? false) || isSpatialVirtualActive
        let multiSubIDs: Set<AudioDeviceID> = Set(activeOut?.subdeviceIDs ?? [])

        let ddcDisplays = probeDDC ? ddcManager.discoverAllDisplays(probeAudio: true) : ddcManager.cachedDisplays()
        var usedDDCKeys = Set<String>()

        var permitted: [AudioEndpoint] = []
        var excluded: [AudioEndpoint] = []

        // Inspect all non-aggregate physical output devices (exclude our own virtual HAL loopback device)
        for dev in allDevices where !dev.isAggregate && dev.uid != SpatialDriverInstaller.driverUID {
            let hp = HeadphoneDetector.inspect(device: dev, coreAudio: coreAudio, bluetooth: bluetoothInspector)
            let forceInclude = config.forceIncludedIDs.contains(dev.uid)
            let forceExclude = config.forceExcludedIDs.contains(dev.uid)

            let isPermitted: Bool
            let exclusionReason: String?
            if forceExclude {
                isPermitted = false
                exclusionReason = "Manually Hidden"
            } else if hp.isHeadphone && !forceInclude {
                isPermitted = false
                exclusionReason = hp.reason ?? "Headphones"
            } else {
                isPermitted = true
                exclusionReason = hp.isHeadphone ? hp.reason : nil
            }

            let role = classifyRole(device: dev)
            let transportLabel = humanTransportLabel(dev.transportType)

            var controlKind: EndpointControlKind = .unsupported
            var ddcKey: String?
            var volume = 0.0
            var rawDDC: Int?
            var maxDDC: Int?
            var isMuted = false

            if dev.hasVolume {
                controlKind = .coreAudio
                volume = coreAudio.getVolume(deviceID: dev.id) ?? 0.0
                isMuted = coreAudio.getMute(deviceID: dev.id) ?? false
            } else if isDisplayTransport(dev.transportType) || role == .displayStereo {
                if let matched = matchDDCDisplay(for: dev, from: ddcDisplays, excluding: usedDDCKeys) {
                    usedDDCKeys.insert(matched.key)
                    ddcKey = matched.key
                    if matched.supportsAudioVolume {
                        controlKind = .ddc(maxValue: matched.maxVolume)
                        volume = matched.normalizedVolume
                        rawDDC = matched.rawVolume
                        maxDDC = matched.maxVolume
                        isMuted = matched.isMuted
                    }
                }
            }

            let endpoint = AudioEndpoint(
                id: dev.uid,
                coreAudioID: dev.id,
                ddcKey: ddcKey,
                name: dev.name,
                role: role,
                controlKind: controlKind,
                transportLabel: transportLabel,
                isHeadphone: hp.isHeadphone,
                exclusionReason: exclusionReason,
                isIncluded: isPermitted,
                volume: volume,
                rawDDCVolume: rawDDC,
                maxDDCVolume: maxDDC,
                isMuted: isMuted,
                inActiveMultiOutput: isSpatialVirtualActive ? isPermitted : (isMulti ? multiSubIDs.contains(dev.id) : (dev.id == defaultID))
            )

            if isPermitted {
                permitted.append(endpoint)
            } else {
                excluded.append(endpoint)
            }
        }

        // Sort permitted: inActiveMultiOutput first, then Built-in -> External -> Display -> Bluetooth
        permitted.sort { a, b in
            if a.inActiveMultiOutput != b.inActiveMultiOutput {
                return a.inActiveMultiOutput && !b.inActiveMultiOutput
            }
            return roleSortOrder(a.role) < roleSortOrder(b.role)
        }

        let ddcCount = permitted.filter {
            if case .ddc = $0.controlKind { return true }
            return false
        }.count
        let caCount = permitted.filter { $0.controlKind == .coreAudio }.count
        var parts = ["\(permitted.count) output\(permitted.count == 1 ? "" : "s")"]
        var capParts: [String] = []
        if caCount > 0 { capParts.append("\(caCount) CoreAudio") }
        if ddcCount > 0 { capParts.append("\(ddcCount) DDC") }
        if !capParts.isEmpty {
            parts.append(capParts.joined(separator: ", "))
        }
        if !excluded.isEmpty {
            parts.append("\(excluded.count) hidden")
        }

        return DiscoverySnapshot(
            permittedEndpoints: permitted,
            excludedEndpoints: excluded,
            activeOutputName: activeName,
            isMultiOutputActive: isMulti,
            summary: parts.joined(separator: " • "),
            timestamp: Date()
        )
    }

    private func matchDDCDisplay(
        for dev: AudioDeviceInfo,
        from ddcList: [DDCDisplayDevice],
        excluding usedKeys: Set<String>
    ) -> DDCDisplayDevice? {
        let available = ddcList.filter { !usedKeys.contains($0.key) }
        guard !available.isEmpty else { return nil }

        let cleanUID = dev.uid.replacingOccurrences(of: "-", with: "").uppercased()
        if let edidMatch = available.first(where: { ddc in
            guard let prefix = ddc.edidHexPrefix, !prefix.isEmpty else { return false }
            return cleanUID.hasPrefix(prefix.uppercased())
        }) {
            return edidMatch
        }

        // Prefer controllable DDC display when EDID prefix isn't exposed by IORegistry
        return available.first(where: { $0.supportsAudioVolume }) ?? available.first
    }

    private func classifyRole(device: AudioDeviceInfo) -> EndpointRole {
        if device.transportType == kAudioDeviceTransportTypeBuiltIn {
            // 3.5mm Line-Out / external speakers vs internal speaker
            if let src = coreAudio.getDataSourceCode(device.id), src == 0x6C696E65 /* 'line' */ {
                return .externalFullRange
            }
            return .nearFieldCenter
        }
        if isDisplayTransport(device.transportType) {
            return .displayStereo
        }
        if device.transportType == kAudioDeviceTransportTypeBluetooth
            || device.transportType == kAudioDeviceTransportTypeBluetoothLE {
            return .bluetoothSpeaker
        }
        return .externalFullRange
    }

    private func isDisplayTransport(_ transport: UInt32) -> Bool {
        transport == kAudioDeviceTransportTypeHDMI
            || transport == kAudioDeviceTransportTypeDisplayPort
    }

    private func humanTransportLabel(_ transport: UInt32) -> String {
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return "Built-in"
        case kAudioDeviceTransportTypeHDMI: return "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeThunderbolt: return "Thunderbolt"
        case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth"
        default: return "Audio"
        }
    }

    private func roleSortOrder(_ role: EndpointRole) -> Int {
        switch role {
        case .nearFieldCenter: return 0
        case .displayStereo: return 1
        case .externalFullRange: return 2
        case .bluetoothSpeaker: return 3
        }
    }
}
