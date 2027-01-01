import AppKit
import XCTest
@testable import ClipSlim

@MainActor
final class DestinationPresetServiceTests: XCTestCase {

    private typealias Payload = DestinationPresetService.Payload

    private let original = Payload(data: Data("original".utf8), type: .tiff)
    private let baseline = Payload(data: Data("baseline".utf8), type: .png)
    private let slack = "com.tinyspeck.slackmacgap"
    private let figma = "com.figma.Desktop"

    private var pasteboard: NSPasteboard!
    private var service: DestinationPresetService!
    private var enabled = true
    private var writes: [Payload] = []

    override func setUp() async throws {
        pasteboard = NSPasteboard.withUniqueName()
        service = DestinationPresetService(pasteboard: pasteboard)
        enabled = true
        writes = []
        service.isEnabled = { [unowned self] in enabled }
        service.presetForApp = { [slack, figma] bundleID in
            bundleID == slack ? .compressed : (bundleID == figma ? .highQuality : nil)
        }
        service.transform = { original, preset in
            Payload(data: original.data + Data(preset.rawValue.utf8), type: .png)
        }
        service.didWrite = { [unowned self] source, written in
            XCTAssertEqual(source, original)
            writes.append(written)
        }
    }

    override func tearDown() async throws {
        pasteboard.releaseGlobally()
    }

    private func copy(_ payload: Payload) {
        pasteboard.clearContents()
        pasteboard.setData(payload.data, forType: payload.type)
    }

    private func startSession() {
        copy(baseline)
        service.begin(original: original, baseline: baseline, sourceBundleID: "com.apple.finder")
    }

    private func clipboard() -> Data? {
        pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) ?? pasteboard.data(forType: .string)
    }

    private func expected(_ preset: OptimizationPreset) -> Data {
        original.data + Data(preset.rawValue.utf8)
    }

    func testMappedAppGetsPresetBuiltFromOriginal() async {
        startSession()
        await service.destinationDidChange(to: slack)
        XCTAssertEqual(clipboard(), expected(.compressed))

        await service.destinationDidChange(to: figma)
        XCTAssertEqual(clipboard(), expected(.highQuality))
    }

    func testUnmappedAppRestoresBaseline() async {
        startSession()
        await service.destinationDidChange(to: slack)
        await service.destinationDidChange(to: "com.unknown.app")
        XCTAssertEqual(clipboard(), baseline.data)
        XCTAssertEqual(writes.last, baseline)
    }

    func testDisabledNeverWrites() async {
        enabled = false
        startSession()
        await service.destinationDidChange(to: slack)
        XCTAssertFalse(service.hasSession)
        XCTAssertTrue(writes.isEmpty)
    }

    func testNewerCopyIsNeverOverwritten() async {
        startSession()
        copy(Payload(data: Data("newer".utf8), type: .string))
        await service.destinationDidChange(to: slack)
        XCTAssertEqual(clipboard(), Data("newer".utf8))
        XCTAssertFalse(service.hasSession)
    }

    func testCopyDuringOptimizationIsNotOverwritten() async {
        startSession()
        service.transform = { [unowned self] original, _ in
            copy(Payload(data: Data("newer".utf8), type: .string))
            return original
        }
        await service.destinationDidChange(to: slack)
        XCTAssertEqual(clipboard(), Data("newer".utf8))
        XCTAssertTrue(writes.isEmpty)
    }

    func testSlowResultForPreviousAppIsDiscarded() async {
        startSession()
        service.transform = { [unowned self] original, preset in
            // The user moves on to an unmapped app while Slack's version is still encoding.
            await service.destinationDidChange(to: "com.unknown.app")
            return Payload(data: original.data + Data(preset.rawValue.utf8), type: .png)
        }
        await service.destinationDidChange(to: slack)
        XCTAssertEqual(clipboard(), baseline.data)
        XCTAssertTrue(writes.isEmpty)
    }

    func testOverrideHoldsUntilCleared() async {
        startSession()
        await service.setOverride(.lossless, frontmostBundleID: "com.apple.Safari")
        await service.destinationDidChange(to: slack)
        XCTAssertEqual(clipboard(), expected(.lossless))

        await service.setOverride(nil, frontmostBundleID: figma)
        XCTAssertEqual(clipboard(), expected(.highQuality))
    }

    func testOverrideDoesNotSurviveNextCopy() async {
        startSession()
        await service.setOverride(.lossless, frontmostBundleID: slack)
        startSession()
        XCTAssertNil(service.overridePreset)
    }

    func testEndedSessionStopsRewriting() async {
        startSession()
        service.end()
        await service.destinationDidChange(to: slack)
        XCTAssertEqual(clipboard(), baseline.data)
    }

    func testSwitchDuringCopyOptimizationAppliesDestinationOnly() async {
        startSession()
        await service.applyIfAlreadySwitched(to: "com.apple.finder")
        XCTAssertTrue(writes.isEmpty)

        await service.applyIfAlreadySwitched(to: slack)
        XCTAssertEqual(clipboard(), expected(.compressed))
    }

    func testUndoDuringFirstTransformUsesCurrentLosslessCopyAndStopsRewrites() async throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let current = Payload(data: try XCTUnwrap(bitmap.tiffRepresentation), type: .tiff)
        copy(current)
        service.begin(original: current, baseline: current, sourceBundleID: "com.apple.finder")
        service.transform = { [unowned self] _, _ in
            let restored = service.takeOriginalForUndo()
            XCTAssertEqual(restored, current)
            if let restored { copy(restored) }
            return baseline
        }
        await service.setOverride(.compressed, frontmostBundleID: slack)
        XCTAssertFalse(service.hasSession)
        XCTAssertNil(service.overridePreset)
        await service.destinationDidChange(to: figma)
        XCTAssertEqual(pasteboard.data(forType: .tiff), current.data)
        XCTAssertTrue(writes.isEmpty)
    }

    func testUndoDoesNotClaimAReplacedClipboard() {
        startSession()
        copy(Payload(data: Data("newer".utf8), type: .string))
        XCTAssertNil(service.takeOriginalForUndo())
        XCTAssertFalse(service.hasSession)
        XCTAssertEqual(clipboard(), Data("newer".utf8))
    }

    func testRepeatedUndoAfterSkippedWriteKeepsCurrentImageAndType() throws {
        let coordinator = ProcessingCoordinator()
        coordinator.destinationPresetService = service
        coordinator.commitDestinationWrite(original: original, written: baseline)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let current = Payload(data: try XCTUnwrap(bitmap.tiffRepresentation), type: .tiff)
        copy(current)
        service.begin(original: current, baseline: current, sourceBundleID: "com.apple.finder")
        XCTAssertEqual(coordinator.originalForUndo(), current)
        XCTAssertFalse(service.hasSession)
        XCTAssertEqual(coordinator.originalForUndo(), current)
        XCTAssertEqual(coordinator.lastOptimizedData, baseline.data)
    }

    func testInvalidatedUndoDoesNotFallBackToOlderResult() {
        let coordinator = ProcessingCoordinator()
        coordinator.destinationPresetService = service
        coordinator.commitDestinationWrite(original: baseline, written: baseline)
        startSession()
        copy(Payload(data: Data("newer".utf8), type: .string))
        XCTAssertNil(coordinator.originalForUndo())
        XCTAssertFalse(service.hasSession)
        XCTAssertNil(coordinator.originalForUndo())
        XCTAssertEqual(clipboard(), Data("newer".utf8))

        startSession()
        XCTAssertEqual(coordinator.originalForUndo(), original)
    }

    func testAppSwitchAfterReplacementBlocksUndoUntilNewResult() async {
        let coordinator = ProcessingCoordinator()
        coordinator.destinationPresetService = service
        coordinator.commitDestinationWrite(original: baseline, written: baseline)
        startSession()
        copy(Payload(data: Data("newer".utf8), type: .string))
        await service.destinationDidChange(to: slack)
        XCTAssertFalse(service.hasSession)
        XCTAssertNil(coordinator.originalForUndo())
        XCTAssertEqual(clipboard(), Data("newer".utf8))

        coordinator.commitDestinationWrite(original: original, written: baseline)
        XCTAssertEqual(coordinator.originalForUndo()?.data, original.data)
    }

    func testPayloadKeepsRealImageType() {
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        XCTAssertEqual(DestinationPresetService.payload(for: bitmap.tiffRepresentation!)?.type, .tiff)
        XCTAssertNil(DestinationPresetService.payload(for: Data("not an image".utf8)))
    }
}
