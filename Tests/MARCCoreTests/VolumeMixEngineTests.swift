import XCTest
@testable import MARCCore

final class VolumeMixEngineTests: XCTestCase {
    private func makeEndpoint(
        id: String,
        name: String,
        role: EndpointRole,
        controlKind: EndpointControlKind = .coreAudio,
        volume: Double = 0.50
    ) -> AudioEndpoint {
        AudioEndpoint(
            id: id,
            coreAudioID: 1,
            ddcKey: nil,
            name: name,
            role: role,
            controlKind: controlKind,
            transportLabel: role == .bluetoothSpeaker ? "Bluetooth" : "Built-in",
            isHeadphone: false,
            exclusionReason: nil,
            isIncluded: true,
            volume: volume,
            rawDDCVolume: nil,
            maxDDCVolume: nil,
            isMuted: false,
            inActiveMultiOutput: true
        )
    }

    func testSpeakerAcousticClassifierRecognizesMarshallAndJBLTiers() {
        let mac = makeEndpoint(id: "mac", name: "Mac mini Speakers", role: .nearFieldCenter)
        let benq = makeEndpoint(id: "benq", name: "BenQ MA270U", role: .displayStereo, controlKind: .ddc(maxValue: 50))
        let jbl = makeEndpoint(id: "jbl", name: "SouzaXJBLCharge", role: .bluetoothSpeaker)
        let acton = makeEndpoint(id: "acton", name: "Srilok’s ACTON", role: .bluetoothSpeaker)

        XCTAssertEqual(SpeakerAcousticClassifier.classify(mac).powerTier, .compactNearField)
        XCTAssertEqual(SpeakerAcousticClassifier.classify(benq).powerTier, .desktopDisplay)
        XCTAssertEqual(SpeakerAcousticClassifier.classify(jbl).powerTier, .portableHighWatt)
        XCTAssertEqual(SpeakerAcousticClassifier.classify(acton).powerTier, .roomHighWatt)
    }

    func testLegacyTwoSpeakerMixRatiosPreserved() {
        let mac = makeEndpoint(id: "mac", name: "Mac mini Speakers", role: .nearFieldCenter)
        let benq = makeEndpoint(id: "benq", name: "BenQ MA270U", role: .displayStereo, controlKind: .ddc(maxValue: 50))
        let cfg = SharedVolumeConfig.default

        let flat = VolumeMixEngine.computePresetLevels(mode: .flat, endpoints: [mac, benq], fallbackLevel: 0.60, config: cfg)
        XCTAssertEqual(flat["mac"]!, 0.60, accuracy: 0.001)
        XCTAssertEqual(flat["benq"]!, 0.60, accuracy: 0.001)

        let stereo = VolumeMixEngine.computePresetLevels(mode: .stereoMix, endpoints: [mac, benq], fallbackLevel: 0.60, config: cfg)
        XCTAssertEqual(stereo["mac"]!, 0.75, accuracy: 0.001)
        XCTAssertEqual(stereo["benq"]!, 0.45, accuracy: 0.001)

        let voice = VolumeMixEngine.computePresetLevels(mode: .voice, endpoints: [mac, benq], fallbackLevel: 0.60, config: cfg)
        XCTAssertEqual(voice["mac"]!, 0.80, accuracy: 0.001)
        XCTAssertEqual(voice["benq"]!, 0.20, accuracy: 0.001)
    }

    func testFourSpeakerWithMarshallActonAndJBLAppliesMultiBassHeadroom() {
        let mac = makeEndpoint(id: "mac", name: "Mac mini Speakers", role: .nearFieldCenter)
        let benq = makeEndpoint(id: "benq", name: "BenQ MA270U", role: .displayStereo, controlKind: .ddc(maxValue: 50))
        let jbl = makeEndpoint(id: "jbl", name: "SouzaXJBLCharge", role: .bluetoothSpeaker)
        let acton = makeEndpoint(id: "acton", name: "Srilok’s ACTON", role: .bluetoothSpeaker)
        let all = [mac, benq, jbl, acton]
        let cfg = SharedVolumeConfig.default

        let stereo = VolumeMixEngine.computePresetLevels(mode: .stereoMix, endpoints: all, fallbackLevel: 0.60, config: cfg)
        XCTAssertEqual(stereo["mac"]!, 0.75, accuracy: 0.01)
        XCTAssertEqual(stereo["benq"]!, 0.48, accuracy: 0.01)
        XCTAssertLessThan(stereo["acton"]!, stereo["jbl"]!)
        XCTAssertLessThan(stereo["jbl"]!, stereo["benq"]!)
        XCTAssertLessThan(stereo["acton"]!, 0.26)

        let flat = VolumeMixEngine.computePresetLevels(mode: .flat, endpoints: all, fallbackLevel: 0.60, config: cfg)
        XCTAssertEqual(flat["mac"]!, 0.60, accuracy: 0.001)
        XCTAssertEqual(flat["benq"]!, 0.60, accuracy: 0.001)
        XCTAssertLessThan(flat["acton"]!, flat["jbl"]!)
        XCTAssertLessThan(flat["jbl"]!, flat["mac"]!)

        let voice = VolumeMixEngine.computePresetLevels(mode: .voice, endpoints: all, fallbackLevel: 0.60, config: cfg)
        XCTAssertEqual(voice["mac"]!, 0.80, accuracy: 0.001)
        XCTAssertLessThanOrEqual(voice["acton"]!, 0.10)
        XCTAssertLessThanOrEqual(voice["jbl"]!, 0.14)
    }

    func testHighWattageOnlyFlatBalancesActonVsJBL() {
        let jbl = makeEndpoint(id: "jbl", name: "SouzaXJBLCharge", role: .bluetoothSpeaker)
        let acton = makeEndpoint(id: "acton", name: "Srilok’s ACTON", role: .bluetoothSpeaker)
        let cfg = SharedVolumeConfig.default

        let flat = VolumeMixEngine.computePresetLevels(mode: .flat, endpoints: [jbl, acton], fallbackLevel: 0.60, config: cfg)
        XCTAssertEqual(flat["jbl"]!, 0.60, accuracy: 0.001)
        XCTAssertLessThan(flat["acton"]!, flat["jbl"]!)
    }

    func testDiagonalCornerGridPlacementProducesAngledSoundstageRoutes() {
        let mac = makeEndpoint(id: "mac", name: "Mac mini Speakers", role: .nearFieldCenter)
        let benq = makeEndpoint(id: "benq", name: "BenQ MA270U", role: .displayStereo, controlKind: .ddc(maxValue: 50))
        var cfg = SharedVolumeConfig.default
        cfg.spatialPlacements["mac"] = SpatialPlacement(direction: .center, gridCol: 1, gridRow: 1)
        cfg.spatialPlacements["benq"] = SpatialPlacement(direction: .right, gridCol: 2, gridRow: 0) // Top-Right diagonal corner

        let coreAudio = CoreAudioController()
        let routes = SpatialMatrixCalculator.computeRoutes(endpoints: [mac, benq], config: cfg, coreAudio: coreAudio)
        let benqRoute = routes.first(where: { $0.endpointID == "benq" })!
        XCTAssertEqual(benqRoute.rToR, 1.0, accuracy: 0.001)
        XCTAssertEqual(benqRoute.lToL, 0.30, accuracy: 0.001)

        // Compare against pure side Middle-Right (2,1)
        cfg.spatialPlacements["benq"] = SpatialPlacement(direction: .right, gridCol: 2, gridRow: 1)
        let sideRoutes = SpatialMatrixCalculator.computeRoutes(endpoints: [mac, benq], config: cfg, coreAudio: coreAudio)
        let sideBenq = sideRoutes.first(where: { $0.endpointID == "benq" })!
        XCTAssertEqual(sideBenq.lToL, 0.22, accuracy: 0.001)
    }

    func testDisplayMonitorWithZeroFallbackVolumeNeverGetsMutedInDSP() {
        let mac = makeEndpoint(id: "mac", name: "Mac mini Speakers", role: .nearFieldCenter)
        let benqUnsupported = makeEndpoint(id: "benq", name: "BenQ MA270U", role: .displayStereo, controlKind: .unsupported, volume: 0.0)
        var cfg = SharedVolumeConfig.default
        cfg.spatialPlacements["mac"] = SpatialPlacement(direction: .center, gridCol: 1, gridRow: 1)
        cfg.spatialPlacements["benq"] = SpatialPlacement(direction: .up, gridCol: 1, gridRow: 0)

        let coreAudio = CoreAudioController()
        XCTAssertFalse(SpatialMatrixCalculator.requiresDSP(endpoints: [mac, benqUnsupported], config: cfg, coreAudio: coreAudio))

        let routes = SpatialMatrixCalculator.computeRoutes(endpoints: [mac, benqUnsupported], config: cfg, coreAudio: coreAudio)
        let benqRoute = routes.first(where: { $0.endpointID == "benq" })!
        XCTAssertEqual(benqRoute.softwareGain, 1.0, accuracy: 0.001)
    }

    func testAutomaticPlacementResetsDeskStackOnMonoMic() {
        let mac = makeEndpoint(id: "mac", name: "Mac mini Speakers", role: .nearFieldCenter)
        let benq = makeEndpoint(id: "benq", name: "BenQ MA270U", role: .displayStereo, controlKind: .ddc(maxValue: 50))

        let measurements = [
            AcousticRawMeasurement(endpoint: mac, rmsDB: -24.0, peakDB: -15.0, ildDB: nil, snrDB: 22.0),
            AcousticRawMeasurement(endpoint: benq, rmsDB: -28.0, peakDB: -18.0, ildDB: nil, snrDB: 18.0)
        ]

        let resolved = AcousticLocator.computeAutomaticPlacements(measurements: measurements, inputChannels: 1)
        XCTAssertEqual(resolved["mac"]?.gridCell, SpatialGridCell(col: 1, row: 1))
        XCTAssertEqual(resolved["mac"]?.direction, .center)
        XCTAssertEqual(resolved["benq"]?.gridCell, SpatialGridCell(col: 1, row: 0))
        XCTAssertEqual(resolved["benq"]?.direction, .up)

        let fallback = AcousticLocator.fallbackAutomaticPlacements(endpoints: [mac, benq])
        XCTAssertEqual(fallback["mac"]?.gridCell, SpatialGridCell(col: 1, row: 1))
        XCTAssertEqual(fallback["benq"]?.gridCell, SpatialGridCell(col: 1, row: 0))
    }

    func testAutomaticPlacementSplitsTwoChannelSpeakersIntoLeftAndRightStereo() {
        let jbl = makeEndpoint(id: "jbl", name: "SouzaXJBLCharge", role: .bluetoothSpeaker)
        let acton = makeEndpoint(id: "acton", name: "Srilok’s ACTON", role: .bluetoothSpeaker)

        // Stereo mic resolves relative L/R separation even with slight room bias (+0.6 dB)
        let stereoMeas = [
            AcousticRawMeasurement(endpoint: jbl, rmsDB: -22.0, peakDB: -12.0, ildDB: -1.1, snrDB: 25.0),
            AcousticRawMeasurement(endpoint: acton, rmsDB: -20.0, peakDB: -10.0, ildDB: +2.0, snrDB: 27.0)
        ]
        let stereoResolved = AcousticLocator.computeAutomaticPlacements(measurements: stereoMeas, inputChannels: 2)
        XCTAssertEqual(stereoResolved["jbl"]?.gridCell, SpatialGridCell(col: 0, row: 1))
        XCTAssertEqual(stereoResolved["jbl"]?.direction, .left)
        XCTAssertEqual(stereoResolved["acton"]?.gridCell, SpatialGridCell(col: 2, row: 1))
        XCTAssertEqual(stereoResolved["acton"]?.direction, .right)

        // Mono mic on two discrete peer speakers ALSO arranges them Left and Right
        let monoMeas = [
            AcousticRawMeasurement(endpoint: jbl, rmsDB: -22.0, peakDB: -12.0, ildDB: nil, snrDB: 25.0),
            AcousticRawMeasurement(endpoint: acton, rmsDB: -20.0, peakDB: -10.0, ildDB: nil, snrDB: 27.0)
        ]
        let monoResolved = AcousticLocator.computeAutomaticPlacements(measurements: monoMeas, inputChannels: 1)
        let dirs = Set([monoResolved["jbl"]?.direction, monoResolved["acton"]?.direction])
        XCTAssertEqual(dirs, Set([.left, .right]))

        // Verify SpatialMatrixCalculator splits Left & Right channels cleanly between the 2 speakers
        var cfg = SharedVolumeConfig.default
        cfg.spatialPlacements = monoResolved
        let coreAudio = CoreAudioController()
        let routes = SpatialMatrixCalculator.computeRoutes(endpoints: [jbl, acton], config: cfg, coreAudio: coreAudio)
        let leftSpeaker = routes.first(where: { monoResolved[$0.endpointID]?.direction == .left })!
        let rightSpeaker = routes.first(where: { monoResolved[$0.endpointID]?.direction == .right })!
        XCTAssertEqual(leftSpeaker.lToL, 1.0, accuracy: 0.001)
        XCTAssertEqual(leftSpeaker.rToL, 0.0, accuracy: 0.001)
        XCTAssertEqual(rightSpeaker.rToR, 1.0, accuracy: 0.001)
        XCTAssertEqual(rightSpeaker.lToR, 0.0, accuracy: 0.001)
    }

    func testAutomaticPlacementDetectsHardWiredLRChannelsEvenWithMonoMic() {
        let spkA = makeEndpoint(id: "spkA", name: "Studio A", role: .externalFullRange)
        let spkB = makeEndpoint(id: "spkB", name: "Studio B", role: .externalFullRange)

        // Speaker A responds only to ch1 (Right), Speaker B responds only to ch0 (Left)
        let meas = [
            AcousticRawMeasurement(
                endpoint: spkA, rmsDB: -25.0, peakDB: -16.0, ildDB: nil, snrDB: 20.0,
                leftChRMSDB: -62.0, rightChRMSDB: -24.0
            ),
            AcousticRawMeasurement(
                endpoint: spkB, rmsDB: -25.0, peakDB: -16.0, ildDB: nil, snrDB: 20.0,
                leftChRMSDB: -23.0, rightChRMSDB: -61.0
            )
        ]

        let resolved = AcousticLocator.computeAutomaticPlacements(measurements: meas, inputChannels: 1)
        XCTAssertEqual(resolved["spkA"]?.direction, .right)
        XCTAssertEqual(resolved["spkB"]?.direction, .left)
    }

    func testThreeSpeakerPlacesSingleBTOnRightAndAvoidsMirroring() {
        let mac = makeEndpoint(id: "mac", name: "Mac mini Speakers", role: .nearFieldCenter)
        let benq = makeEndpoint(id: "benq", name: "BenQ MA270U", role: .displayStereo, controlKind: .ddc(maxValue: 50))
        let jbl = makeEndpoint(id: "jbl", name: "SouzaXJBLCharge", role: .bluetoothSpeaker)

        // Mono mic fallback defaults single side speaker to Right (2, 1)
        let monoMeas = [
            AcousticRawMeasurement(endpoint: mac, rmsDB: -25.0, peakDB: -15.0, ildDB: nil, snrDB: 20.0),
            AcousticRawMeasurement(endpoint: benq, rmsDB: -27.0, peakDB: -17.0, ildDB: nil, snrDB: 18.0),
            AcousticRawMeasurement(endpoint: jbl, rmsDB: -24.0, peakDB: -14.0, ildDB: nil, snrDB: 21.0)
        ]
        let monoResolved = AcousticLocator.computeAutomaticPlacements(measurements: monoMeas, inputChannels: 1)
        XCTAssertEqual(monoResolved["mac"]?.gridCell, SpatialGridCell(col: 1, row: 1))
        XCTAssertEqual(monoResolved["benq"]?.gridCell, SpatialGridCell(col: 1, row: 0))
        XCTAssertEqual(monoResolved["jbl"]?.gridCell, SpatialGridCell(col: 2, row: 1))
        XCTAssertEqual(monoResolved["jbl"]?.direction, .right)

        // Verify SpatialMatrixCalculator routes Right (rToR = 1.0) to JBL and Left (lToL = 1.0) to Mac mini / BenQ (no mirroring)
        var cfg = SharedVolumeConfig.default
        cfg.spatialPlacements = monoResolved
        let coreAudio = CoreAudioController()
        let routes = SpatialMatrixCalculator.computeRoutes(endpoints: [mac, benq, jbl], config: cfg, coreAudio: coreAudio)
        let jblRoute = routes.first(where: { $0.endpointID == "jbl" })!
        let macRoute = routes.first(where: { $0.endpointID == "mac" })!
        XCTAssertEqual(jblRoute.rToR, 1.0, accuracy: 0.001)
        XCTAssertLessThan(jblRoute.lToL, 0.30)
        XCTAssertEqual(macRoute.lToL, 1.0, accuracy: 0.001)
        XCTAssertLessThan(macRoute.rToR, 0.30)
    }
}
