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
}
