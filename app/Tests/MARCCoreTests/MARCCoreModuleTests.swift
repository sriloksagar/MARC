import XCTest
import CoreAudio
@testable import MARCCore

// MARK: - Protocol Mocks (Zero Real Hardware)

private final class MockCoreAudio: CoreAudioQuerying, @unchecked Sendable {
    var devices: [AudioDeviceInfo] = []
    var defaultOutputID: AudioDeviceID?
    var volumes: [AudioDeviceID: Double] = [:]
    var mutes: [AudioDeviceID: Bool] = [:]
    var dataSources: [AudioDeviceID: UInt32] = [:]

    func allOutputDevices() -> [AudioDeviceInfo] { devices }
    func defaultOutputDeviceID() -> AudioDeviceID? { defaultOutputID }
    func getVolume(deviceID: AudioDeviceID) -> Double? { volumes[deviceID] }
    func getMute(deviceID: AudioDeviceID) -> Bool? { mutes[deviceID] }
    func getDataSourceCode(_ id: AudioDeviceID) -> UInt32? { dataSources[id] }
}

private final class MockDDCManager: DDCDisplayQuerying, @unchecked Sendable {
    var discovered: [DDCDisplayDevice] = []
    var cached: [DDCDisplayDevice] = []
    var probedAudioFlags: [Bool] = []

    func discoverAllDisplays(probeAudio: Bool) -> [DDCDisplayDevice] {
        probedAudioFlags.append(probeAudio)
        return discovered
    }

    func cachedDisplays() -> [DDCDisplayDevice] {
        cached
    }
}

private struct MockBluetoothInspector: BluetoothDeviceInspecting {
    var resultsByUID: [String: HeadphoneCheckResult] = [:]

    func inspectBluetoothHeadphone(deviceName: String, uid: String) -> HeadphoneCheckResult? {
        resultsByUID[uid]
    }
}

// MARK: - Unit Tests

final class MARCCoreModuleTests: XCTestCase {

    // MARK: 1. VolumeStateStore Save/Load Round-Trips

    func testVolumeStateStoreSaveAndLoadRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MARCTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("config.json")

        let expected = SharedVolumeConfig(
            balanceMode: .voice,
            anchorMaster: 0.72,
            anchorLevels: ["BuiltInSpeakerDevice": 0.80, "ddc-unit-0": 0.25],
            customLevels: ["BuiltInSpeakerDevice": 0.65, "bt-jbl": 0.30],
            modeCombinedLevels: ["flat": 0.55, "stereoMix": 0.62, "voice": 0.70],
            forceIncludedIDs: ["bt-headset-override"],
            forceExcludedIDs: ["hidden-monitor"],
            spatialMode: .automatic,
            spatialPlacements: [
                "BuiltInSpeakerDevice": SpatialPlacement(direction: .center, distance: .normal, measuredDB: -21.5, gridCol: 1, gridRow: 1),
                "bt-jbl": SpatialPlacement(direction: .right, distance: .far, measuredDB: -18.2, gridCol: 2, gridRow: 1)
            ],
            spatialDSPEnabled: false,
            customDelayMs: ["bt-jbl": 145.0]
        )

        VolumeStateStore.save(expected, to: fileURL)
        let loaded = VolumeStateStore.load(from: fileURL)
        XCTAssertEqual(loaded, expected)
    }

    func testVolumeStateStoreMissingAndCorruptFallbackToDefault() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MARCTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let missingURL = tempDir.appendingPathComponent("does-not-exist.json")
        XCTAssertEqual(VolumeStateStore.load(from: missingURL), .default)

        let corruptURL = tempDir.appendingPathComponent("corrupt.json")
        try Data("not-valid-json".utf8).write(to: corruptURL)
        XCTAssertEqual(VolumeStateStore.load(from: corruptURL), .default)
    }

    func testVolumeStateStoreDecodesLegacyAliasesAndV1Anchors() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MARCTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let legacyJSON = """
        {
          "balanceMode": "vocal",
          "anchorMaster": 0.50,
          "anchorMac": 0.80,
          "anchorDesktop": 0.20
        }
        """
        let url = tempDir.appendingPathComponent("legacy.json")
        try Data(legacyJSON.utf8).write(to: url)

        let decoded = VolumeStateStore.load(from: url)
        XCTAssertEqual(decoded.balanceMode, .voice)
        XCTAssertEqual(decoded.anchorMaster, 0.50, accuracy: 0.001)
        XCTAssertEqual(decoded.anchorLevels["BuiltInSpeakerDevice"]!, 0.80, accuracy: 0.001)
        XCTAssertEqual(decoded.anchorLevels["__legacy_desktop__"]!, 0.20, accuracy: 0.001)

        // Check all legacy mode string aliases
        let aliasPairs: [(String, BalanceMode)] = [
            ("matchpercent", .flat),
            ("keepbalance", .stereoMix),
            ("stereobass", .stereoMix),
            ("speech", .voice),
            ("custom", .custom)
        ]
        for (raw, mode) in aliasPairs {
            let data = Data("\"\(raw)\"".utf8)
            XCTAssertEqual(try JSONDecoder().decode(BalanceMode.self, from: data), mode)
        }
    }

    // MARK: 2. DeviceDiscoveryEngine Classification (Mocked Hardware)

    func testDeviceDiscoveryClassifiesPermittedHeadphonesDDCAndOverrides() {
        let ca = MockCoreAudio()
        let ddc = MockDDCManager()
        let bt = MockBluetoothInspector(resultsByUID: [
            "aa-bb-cc-airpods": HeadphoneCheckResult(isHeadphone: true, reason: "Bluetooth Headphones"),
            "11-22-33-jbl": HeadphoneCheckResult(isHeadphone: false, reason: nil)
        ])

        ca.devices = [
            AudioDeviceInfo(id: 10, name: "Mac mini Speakers", uid: "BuiltInSpeakerDevice", transportType: kAudioDeviceTransportTypeBuiltIn, isAggregate: false, outChannels: 2, hasVolume: true, hasMute: true),
            AudioDeviceInfo(id: 11, name: "External Headphones", uid: "BuiltInHeadphone", transportType: kAudioDeviceTransportTypeBuiltIn, isAggregate: false, outChannels: 2, hasVolume: true, hasMute: true),
            AudioDeviceInfo(id: 12, name: "BenQ MA270U", uid: "09D1-2142-HDMI", transportType: kAudioDeviceTransportTypeHDMI, isAggregate: false, outChannels: 2, hasVolume: false, hasMute: false),
            AudioDeviceInfo(id: 13, name: "Srilok’s AirPods Pro", uid: "aa-bb-cc-airpods", transportType: kAudioDeviceTransportTypeBluetooth, isAggregate: false, outChannels: 2, hasVolume: true, hasMute: true),
            AudioDeviceInfo(id: 14, name: "SouzaXJBLCharge", uid: "11-22-33-jbl", transportType: kAudioDeviceTransportTypeBluetooth, isAggregate: false, outChannels: 2, hasVolume: true, hasMute: true),
            AudioDeviceInfo(id: 15, name: "MARC Spatial Audio", uid: SpatialDriverInstaller.driverUID, transportType: kAudioDeviceTransportTypeVirtual, isAggregate: false, outChannels: 2, hasVolume: true, hasMute: true),
            AudioDeviceInfo(id: 16, name: "MARC Multi-Output", uid: CoreAudioController.marcMultiOutputUID, transportType: kAudioDeviceTransportTypeAggregate, isAggregate: true, outChannels: 2, hasVolume: false, hasMute: false, subdeviceIDs: [10, 12, 14])
        ]
        ca.defaultOutputID = 16
        ca.volumes = [10: 0.75, 11: 0.40, 13: 0.50, 14: 0.35]
        ca.mutes = [10: false, 14: false]
        ca.dataSources = [10: 0x6973706B /* 'ispk' */, 11: 0x6864706E /* 'hdpn' */]

        ddc.discovered = [
            DDCDisplayDevice(key: "ddc-unit-0", unit: 0, edidHexPrefix: "09D12142", supportsAudioVolume: true, rawVolume: 23, maxVolume: 50, normalizedVolume: 0.46, isMuted: false)
        ]

        let engine = DeviceDiscoveryEngine(coreAudio: ca, ddcManager: ddc, bluetoothInspector: bt)
        let snap = engine.detectOutputs(probeDDC: true, config: .default)

        XCTAssertTrue(snap.isMultiOutputActive)
        XCTAssertEqual(snap.activeOutputName, "MARC Multi-Output")
        XCTAssertEqual(ddc.probedAudioFlags, [true])

        // Permitted: Built-in, BenQ Display (matched via EDID prefix), JBL BT speaker (CoD Loudspeaker/non-HP)
        // Virtual driver & Aggregate Multi-Output never appear as endpoints
        XCTAssertEqual(snap.permittedEndpoints.map(\.name), ["Mac mini Speakers", "BenQ MA270U", "SouzaXJBLCharge"])
        XCTAssertEqual(snap.permittedEndpoints[0].role, .nearFieldCenter)
        XCTAssertEqual(snap.permittedEndpoints[0].controlKind, .coreAudio)
        XCTAssertEqual(snap.permittedEndpoints[1].role, .displayStereo)
        XCTAssertEqual(snap.permittedEndpoints[1].controlKind, .ddc(maxValue: 50))
        XCTAssertEqual(snap.permittedEndpoints[1].rawDDCVolume, 23)
        XCTAssertEqual(snap.permittedEndpoints[1].volume, 0.46, accuracy: 0.001)
        XCTAssertEqual(snap.permittedEndpoints[2].role, .bluetoothSpeaker)

        // Excluded: wired 3.5mm headphones + AirPods Pro
        XCTAssertEqual(Set(snap.excludedEndpoints.map(\.name)), Set(["External Headphones", "Srilok’s AirPods Pro"]))
        XCTAssertEqual(snap.excludedEndpoints.first(where: { $0.name == "External Headphones" })?.exclusionReason, "3.5mm Headphones")

        // Force include AirPods + force exclude BenQ override test
        var overrideCfg = SharedVolumeConfig.default
        overrideCfg.forceIncludedIDs = ["aa-bb-cc-airpods"]
        overrideCfg.forceExcludedIDs = ["09D1-2142-HDMI"]
        ddc.cached = ddc.discovered
        let overrideSnap = engine.detectOutputs(probeDDC: false, config: overrideCfg)

        XCTAssertTrue(overrideSnap.permittedEndpoints.contains(where: { $0.id == "aa-bb-cc-airpods" }))
        let hiddenBenq = overrideSnap.excludedEndpoints.first(where: { $0.id == "09D1-2142-HDMI" })
        XCTAssertEqual(hiddenBenq?.exclusionReason, "Manually Hidden")
    }

    func testDeviceDiscoveryLineOutAndVirtualSpatialDriverState() {
        let ca = MockCoreAudio()
        let ddc = MockDDCManager()
        let bt = MockBluetoothInspector()

        ca.devices = [
            AudioDeviceInfo(id: 1, name: "Built-in Line Output", uid: "BuiltInLineOut", transportType: kAudioDeviceTransportTypeBuiltIn, isAggregate: false, outChannels: 2, hasVolume: true, hasMute: false),
            AudioDeviceInfo(id: 99, name: "MARC Spatial Audio", uid: SpatialDriverInstaller.driverUID, transportType: kAudioDeviceTransportTypeVirtual, isAggregate: false, outChannels: 2, hasVolume: true, hasMute: true)
        ]
        ca.dataSources = [1: 0x6C696E65 /* 'line' */]
        ca.defaultOutputID = 99

        let engine = DeviceDiscoveryEngine(coreAudio: ca, ddcManager: ddc, bluetoothInspector: bt)
        let snap = engine.detectOutputs(probeDDC: false, config: .default)

        XCTAssertTrue(snap.isMultiOutputActive)
        XCTAssertEqual(snap.permittedEndpoints.count, 1)
        XCTAssertEqual(snap.permittedEndpoints[0].role, .externalFullRange)
        XCTAssertTrue(snap.permittedEndpoints[0].inActiveMultiOutput)
    }

    // MARK: 3. SpeakerAcousticProfile All 5 Tiers

    func testSpeakerAcousticProfileCoversAllFiveTiersAndKeywordRules() {
        func ep(_ name: String, role: EndpointRole) -> AudioEndpoint {
            AudioEndpoint(
                id: name, coreAudioID: 1, ddcKey: nil, name: name, role: role,
                controlKind: .coreAudio, transportLabel: "Audio", isHeadphone: false,
                exclusionReason: nil, isIncluded: true, volume: 0.5,
                rawDDCVolume: nil, maxDDCVolume: nil, isMuted: false, inActiveMultiOutput: true
            )
        }

        let near = SpeakerAcousticClassifier.classify(ep("Mac mini Speakers", role: .nearFieldCenter))
        XCTAssertEqual(near.powerTier, .compactNearField)
        XCTAssertFalse(near.powerTier.isHighWattage)
        XCTAssertGreaterThan(near.vocalClarityScore, 0.85)

        let disp = SpeakerAcousticClassifier.classify(ep("Dell U2723QE", role: .displayStereo))
        XCTAssertEqual(disp.powerTier, .desktopDisplay)
        XCTAssertFalse(disp.powerTier.isHighWattage)

        let desk = SpeakerAcousticClassifier.classify(ep("Edifier MR4", role: .externalFullRange))
        XCTAssertEqual(desk.powerTier, .desktopFullRange)
        XCTAssertFalse(desk.powerTier.isHighWattage)
        XCTAssertGreaterThan(desk.perceivedGainFactor, near.perceivedGainFactor)

        let portable = SpeakerAcousticClassifier.classify(ep("Bose SoundLink Flex", role: .bluetoothSpeaker))
        XCTAssertEqual(portable.powerTier, .portableHighWatt)
        XCTAssertTrue(portable.powerTier.isHighWattage)

        let room = SpeakerAcousticClassifier.classify(ep("Sonos Beam", role: .externalFullRange))
        XCTAssertEqual(room.powerTier, .roomHighWatt)
        XCTAssertTrue(room.powerTier.isHighWattage)
        XCTAssertGreaterThan(room.bassProjectionScore, portable.bassProjectionScore)
        XCTAssertGreaterThan(room.perceivedGainFactor, portable.perceivedGainFactor)
    }

    // MARK: 4. AcousticLocator Calibration Math (Synthetic Measurements)

    func testAcousticLocatorSingleAndFourSpeakerCalibrationMath() {
        func ep(_ id: String, role: EndpointRole) -> AudioEndpoint {
            AudioEndpoint(
                id: id, coreAudioID: 1, ddcKey: nil, name: id, role: role,
                controlKind: .coreAudio, transportLabel: "Audio", isHeadphone: false,
                exclusionReason: nil, isIncluded: true, volume: 0.5,
                rawDDCVolume: nil, maxDDCVolume: nil, isMuted: false, inActiveMultiOutput: true
            )
        }

        // Single speaker: centered vs strong left/right ILD
        let mac = ep("mac", role: .nearFieldCenter)
        let singleCenter = AcousticLocator.computeAutomaticPlacements(
            measurements: [AcousticRawMeasurement(endpoint: mac, rmsDB: -22, peakDB: -14, ildDB: 0.5, snrDB: 22)],
            inputChannels: 2
        )
        XCTAssertEqual(singleCenter["mac"]?.gridCell, SpatialGridCell(col: 1, row: 1))

        let singleLeft = AcousticLocator.computeAutomaticPlacements(
            measurements: [AcousticRawMeasurement(endpoint: mac, rmsDB: -22, peakDB: -14, ildDB: -2.6, snrDB: 22)],
            inputChannels: 2
        )
        XCTAssertEqual(singleLeft["mac"]?.direction, .left)

        // 4 speakers with stereo mic ILDs: Mac mini centered, BenQ centered above, JBL Left (-2.8), Acton Right (+3.1)
        let benq = ep("benq", role: .displayStereo)
        let jbl = ep("jbl", role: .bluetoothSpeaker)
        let acton = ep("acton", role: .bluetoothSpeaker)

        let fourMeas = [
            AcousticRawMeasurement(endpoint: mac, rmsDB: -20, peakDB: -10, ildDB: 0.2, snrDB: 26, leftChILD: -1.4, rightChILD: 1.6),
            AcousticRawMeasurement(endpoint: benq, rmsDB: -24, peakDB: -14, ildDB: -0.3, snrDB: 22, leftChILD: -1.8, rightChILD: 1.3),
            AcousticRawMeasurement(endpoint: acton, rmsDB: -19, peakDB: -9, ildDB: 3.1, snrDB: 27),
            AcousticRawMeasurement(endpoint: jbl, rmsDB: -21, peakDB: -11, ildDB: -2.8, snrDB: 25)
        ]

        let fourResolved = AcousticLocator.computeAutomaticPlacements(measurements: fourMeas, inputChannels: 2)
        XCTAssertEqual(fourResolved["mac"]?.gridCell, SpatialGridCell(col: 1, row: 1))
        XCTAssertEqual(fourResolved["benq"]?.gridCell, SpatialGridCell(col: 1, row: 0))
        XCTAssertEqual(fourResolved["jbl"]?.gridCell, SpatialGridCell(col: 0, row: 1))
        XCTAssertEqual(fourResolved["acton"]?.gridCell, SpatialGridCell(col: 2, row: 1))
        XCTAssertEqual(Set(fourResolved.values.map(\.gridCell)).count, 4)
    }

    // MARK: 5. DDCDisplayManager Volume Conversion & VCP Packets

    func testDDCVolumeConversionAndClamping() {
        // BenQ MA270U uses maxVolume = 50
        XCTAssertEqual(DDCDisplayManager.rawVolume(from: 0.0, maxVolume: 50), 0)
        XCTAssertEqual(DDCDisplayManager.rawVolume(from: 0.45, maxVolume: 50), 23) // round(22.5)
        XCTAssertEqual(DDCDisplayManager.rawVolume(from: 1.0, maxVolume: 50), 50)
        XCTAssertEqual(DDCDisplayManager.rawVolume(from: -0.4, maxVolume: 50), 0)
        XCTAssertEqual(DDCDisplayManager.rawVolume(from: 1.8, maxVolume: 50), 50)

        // Standard 0..100 and 16-bit >255 scales + zero maxVolume safety
        XCTAssertEqual(DDCDisplayManager.rawVolume(from: 0.75, maxVolume: 100), 75)
        XCTAssertEqual(DDCDisplayManager.rawVolume(from: 0.50, maxVolume: 0), 1)

        XCTAssertEqual(DDCDisplayManager.normalizedVolume(from: 25, maxVolume: 50), 0.50, accuracy: 0.0001)
        XCTAssertEqual(DDCDisplayManager.normalizedVolume(from: -5, maxVolume: 50), 0.0, accuracy: 0.0001)
        XCTAssertEqual(DDCDisplayManager.normalizedVolume(from: 120, maxVolume: 50), 1.0, accuracy: 0.0001)
    }

    func testDDCVCPWritePacketAndReplyParsing() {
        // Write volume = 300 (0x012C) to VCP 0x62
        let packet = DDCDisplayManager.vcpWritePacket(vcp: 0x62, value: 300)
        XCTAssertEqual(packet.count, 6)
        XCTAssertEqual(packet[0], 0x84)
        XCTAssertEqual(packet[1], 0x03)
        XCTAssertEqual(packet[2], 0x62)
        XCTAssertEqual(packet[3], 0x01)
        XCTAssertEqual(packet[4], 0x2C)
        let expectedChecksum: UInt8 = 0x6E ^ 0x51 ^ 0x84 ^ 0x03 ^ 0x62 ^ 0x01 ^ 0x2C
        XCTAssertEqual(packet[5], expectedChecksum)

        // Valid VCP 0x62 reply: max = 50 (0x0032), current = 23 (0x0017)
        let reply: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0x62, 0x00, 0x00, 0x32, 0x00, 0x17, 0x00]
        let parsed = DDCDisplayManager.parseVCPReply(reply, expectedVCP: 0x62)
        XCTAssertEqual(parsed?.current, 23)
        XCTAssertEqual(parsed?.max, 50)

        // Wrong VCP, wrong opcode, or truncated buffer must return nil
        XCTAssertNil(DDCDisplayManager.parseVCPReply(reply, expectedVCP: 0x8D))
        XCTAssertNil(DDCDisplayManager.parseVCPReply([0x6E, 0x88, 0x01, 0x00, 0x62, 0, 0, 50, 0, 23], expectedVCP: 0x62))
        XCTAssertNil(DDCDisplayManager.parseVCPReply([0x6E, 0x88, 0x02], expectedVCP: 0x62))
    }
}
