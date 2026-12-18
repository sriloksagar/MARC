import Foundation
import CoreAudio
import IOBluetooth

public struct HeadphoneCheckResult: Equatable, Sendable {
    public let isHeadphone: Bool
    public let reason: String?

    public init(isHeadphone: Bool, reason: String?) {
        self.isHeadphone = isHeadphone
        self.reason = reason
    }
}

public protocol BluetoothDeviceInspecting: Sendable {
    func inspectBluetoothHeadphone(deviceName: String, uid: String) -> HeadphoneCheckResult?
}

public struct IOBluetoothDeviceInspector: BluetoothDeviceInspecting {
    public init() {}

    public func inspectBluetoothHeadphone(deviceName: String, uid: String) -> HeadphoneCheckResult? {
        HeadphoneDetector.checkBluetoothCoD(deviceName: deviceName, uid: uid)
    }
}

public enum HeadphoneDetector {
    private static let headphoneKeywords = [
        "headphone", "headphones", "headset", "airpods", "earpods",
        "buds", "earbuds", "in-ear", "qc ultra", "quietcomfort",
        "wh-1000", "wf-1000", "beats", "bose qc", "2 hp", " hp"
    ]

    public static func inspect(
        device: AudioDeviceInfo,
        coreAudio: any CoreAudioQuerying,
        bluetooth: any BluetoothDeviceInspecting = IOBluetoothDeviceInspector()
    ) -> HeadphoneCheckResult {
        let lowerName = device.name.lowercased()

        // 1. Wired 3.5mm jack on built-in audio: 'hdpn' = Headphones vs 'ispk' = Internal Speakers
        if device.transportType == kAudioDeviceTransportTypeBuiltIn {
            if let src = coreAudio.getDataSourceCode(device.id), src == 0x6864706E /* 'hdpn' */ {
                return HeadphoneCheckResult(isHeadphone: true, reason: "3.5mm Headphones")
            }
            if lowerName.contains("headphone") || lowerName.contains("external headphones") {
                return HeadphoneCheckResult(isHeadphone: true, reason: "Wired Headphones")
            }
            return HeadphoneCheckResult(isHeadphone: false, reason: nil)
        }

        // 2. Bluetooth devices: query IOBluetooth Class of Device (CoD) first
        if device.transportType == kAudioDeviceTransportTypeBluetooth
            || device.transportType == kAudioDeviceTransportTypeBluetoothLE {
            if let btResult = bluetooth.inspectBluetoothHeadphone(deviceName: device.name, uid: device.uid) {
                return btResult
            }
            if matchesHeadphoneKeyword(lowerName) {
                return HeadphoneCheckResult(isHeadphone: true, reason: "Bluetooth Headphones")
            }
            return HeadphoneCheckResult(isHeadphone: false, reason: nil)
        }

        // 3. USB / Thunderbolt / Virtual headsets
        if matchesHeadphoneKeyword(lowerName) {
            return HeadphoneCheckResult(isHeadphone: true, reason: "Headphones / Headset")
        }

        return HeadphoneCheckResult(isHeadphone: false, reason: nil)
    }

    private static func matchesHeadphoneKeyword(_ lowerName: String) -> Bool {
        headphoneKeywords.contains { lowerName.contains($0) }
    }

    fileprivate static func checkBluetoothCoD(deviceName: String, uid: String) -> HeadphoneCheckResult? {
        guard let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else {
            return nil
        }

        let cleanUID = uid.lowercased()
        let lowerTarget = deviceName.lowercased()

        for bt in paired {
            let addr = (bt.addressString ?? "").lowercased()
            let btName = (bt.name ?? "").lowercased()
            let matchesAddr = !addr.isEmpty && cleanUID.contains(addr)
            let matchesName = !btName.isEmpty && (btName == lowerTarget || lowerTarget.contains(btName))
            guard matchesAddr || matchesName else { continue }

            // Major Service / Device Class: 0x04 = Audio/Video
            if bt.deviceClassMajor == 0x04 {
                switch bt.deviceClassMinor {
                case 0x01: // Wearable Headset Device
                    return HeadphoneCheckResult(isHeadphone: true, reason: "Bluetooth Headset")
                case 0x02: // Hands-free Device
                    return HeadphoneCheckResult(isHeadphone: true, reason: "Bluetooth Hands-Free")
                case 0x06: // Headphones
                    return HeadphoneCheckResult(isHeadphone: true, reason: "Bluetooth Headphones")
                case 0x04, 0x05, 0x07: // Loudspeaker, Portable Audio, HiFi Audio
                    return HeadphoneCheckResult(isHeadphone: false, reason: nil)
                default:
                    break
                }
            }
        }
        return nil
    }
}
