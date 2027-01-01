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

    private func coordinatorWithTrackedImage() -> ProcessingCoordinator {
        let coordinator = ProcessingCoordinator()
        coordinator.destinationPresetService = service
        coordinator.clipboardWatcher = ClipboardWatcher(pasteboard: pasteboard)
        startSession()
        coordinator.commitDestinationWrite(original: original, written: baseline)
        return coordinator
    }

    func testCopyOptimizedThenUndoSurvivesAppSwitchButNotAnotherCopy() async {
        let coordinator = coordinatorWithTrackedImage()
        XCTAssertTrue(coordinator.copyLastOptimized())
        XCTAssertFalse(service.hasSession)
        await service.destinationDidChange(to: slack)
        XCTAssertTrue(coordinator.undoLastOptimization())
        XCTAssertEqual(clipboard(), original.data)
        XCTAssertTrue(coordinator.undoLastOptimization())
        copy(Payload(data: Data("newer".utf8), type: .string))
        XCTAssertFalse(coordinator.undoLastOptimization())
        XCTAssertEqual(clipboard(), Data("newer".utf8))
        XCTAssertTrue(coordinator.copyLastOptimized())
        XCTAssertTrue(coordinator.undoLastOptimization())
        XCTAssertEqual(clipboard(), original.data)
    }

    func testDocumentResultsSupersedeTrackedImageAndKeepTheirType() async {
        for type in ["com.adobe.pdf", "com.compuserve.gif", "public.svg-image"] {
            let coordinator = coordinatorWithTrackedImage()
            let document = Payload(data: Data("original document".utf8), type: .init(type))
            copy(document)
            let compressed = Data("smaller".utf8)
            XCTAssertTrue(coordinator.commitDocumentResult(
                original: document.data, optimized: compressed, type: document.type,
                clipboardChangeCount: pasteboard.changeCount
            ))
            XCTAssertFalse(service.hasSession)
            await service.destinationDidChange(to: slack)
            XCTAssertEqual(pasteboard.data(forType: document.type), compressed)
            XCTAssertTrue(coordinator.undoLastOptimization())
            XCTAssertEqual(pasteboard.data(forType: document.type), document.data)
            XCTAssertTrue(coordinator.copyLastOptimized())
            XCTAssertEqual(pasteboard.data(forType: document.type), compressed)
            XCTAssertTrue(coordinator.undoLastOptimization())
            XCTAssertEqual(pasteboard.data(forType: document.type), document.data)
        }
    }

    func testSVGOptimizationAfterTrackedImageRestoresRealSVG() async throws {
        let coordinator = coordinatorWithTrackedImage()
        let suite = "ClipSlimTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        coordinator.settings = AppSettings(defaults: defaults)
        coordinator.settings.notificationsEnabled = false
        let svg = Payload(
            data: Data("<svg><!-- remove this comment --><rect width='1' height='1'/></svg>".utf8),
            type: .init("public.svg-image")
        )
        copy(svg)
        await coordinator.processSVGData(svg.data, source: .clipboard, fileName: nil)
        let optimized = try XCTUnwrap(pasteboard.data(forType: svg.type))
        XCTAssertLessThan(optimized.count, svg.data.count)
        await service.destinationDidChange(to: slack)
        XCTAssertTrue(coordinator.undoLastOptimization())
        XCTAssertEqual(pasteboard.data(forType: svg.type), svg.data)
    }

    func testLateDocumentResultPreservesNewCopyAndExistingHistory() {
        let coordinator = coordinatorWithTrackedImage()
        let count = pasteboard.changeCount
        copy(Payload(data: Data("newer".utf8), type: .string))
        XCTAssertFalse(coordinator.commitDocumentResult(
            original: Data("doc".utf8), optimized: Data("x".utf8), type: .pdf, clipboardChangeCount: count
        ))
        XCTAssertEqual(coordinator.lastOriginalData, original.data)
        XCTAssertFalse(coordinator.undoLastOptimization())
        XCTAssertEqual(clipboard(), Data("newer".utf8))
    }

    func testFolderDocumentResultLeavesActiveClipboardSessionAlone() {
        let coordinator = coordinatorWithTrackedImage()
        XCTAssertTrue(coordinator.commitDocumentResult(
            original: Data("doc".utf8), optimized: Data("x".utf8), type: .pdf, clipboardChangeCount: nil
        ))
        XCTAssertTrue(service.hasSession)
        XCTAssertEqual(clipboard(), baseline.data)
        XCTAssertTrue(coordinator.undoLastOptimization())
        XCTAssertEqual(clipboard(), original.data)
    }

    func testFolderResultCannotAuthorizeUndoOverNewText() {
        let coordinator = coordinatorWithTrackedImage()
        XCTAssertTrue(coordinator.copyLastOptimized())
        copy(Payload(data: Data("newer".utf8), type: .string))
        XCTAssertTrue(coordinator.commitDocumentResult(
            original: Data("folder".utf8), optimized: Data("x".utf8), type: .pdf, clipboardChangeCount: nil
        ))
        XCTAssertFalse(coordinator.undoLastOptimization())
        XCTAssertEqual(clipboard(), Data("newer".utf8))
    }

    private func imageOverlay(format: ImageFormat = .jpeg) throws -> OverlayItem {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 12, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 3,
            hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let source = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let jpeg = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:]))
        let result = OptimizationResult(
            originalSize: source.count, optimizedSize: jpeg.count, format: format, duration: 0,
            originalDimensions: (12, 8), optimizedDimensions: (12, 8)
        )
        return OverlayItem(originalData: source, optimizedData: jpeg, result: result,
                           formatOverrideSelection: format, sourceAppBundleID: slack)
    }

    func testSaveAfterCropUsesVisiblePNGAndKeepsOriginalForUndo() async throws {
        let coordinator = coordinatorWithTrackedImage()
        coordinator.overlayService = OverlayService()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for shape in CropShape.allCases {
            let item = try imageOverlay()
            coordinator.overlayService.updateContent(item)
            let cropped = try shape == .square
                ? ImageOptimizer.shared.cropToSquare(data: item.originalData, side: 20)
                : ImageOptimizer.shared.cropToCircle(data: item.originalData, radius: 3)
            XCTAssertTrue(coordinator.commitOverlayCrop(
                cropped, for: item, duration: 0.1, clipboardChangeCount: pasteboard.changeCount
            ))
            let visible = try XCTUnwrap(coordinator.overlayService.currentItem)
            XCTAssertEqual(visible.optimizedData, cropped)
            XCTAssertEqual(visible.result.optimizedDimensions.width, shape == .square ? 8 : 6)
            XCTAssertEqual(visible.result.optimizedSize, cropped.count)
            XCTAssertEqual(visible.formatOverrideSelection, .png)
            XCTAssertEqual(visible.sourceAppBundleID, item.sourceAppBundleID)
            XCTAssertEqual(pasteboard.data(forType: .png), cropped)
            let url = try await SaveCoordinator.shared.writeOverlayItem(visible, to: directory)
            XCTAssertEqual(url.pathExtension, "png")
            XCTAssertEqual(try Data(contentsOf: url), cropped)
            XCTAssertTrue(coordinator.undoLastOptimization())
            XCTAssertEqual(pasteboard.data(forType: .png), item.originalData)
        }
    }

    func testStaleCropCannotReplaceNewOverlayOrClipboard() throws {
        let coordinator = coordinatorWithTrackedImage()
        coordinator.overlayService = OverlayService()
        let item = try imageOverlay()
        coordinator.overlayService.updateContent(item)
        let count = pasteboard.changeCount
        let crop = try ImageOptimizer.shared.cropToSquare(data: item.originalData, side: 4)
        copy(Payload(data: Data("new".utf8), type: .string))
        XCTAssertFalse(coordinator.commitOverlayCrop(crop, for: item, duration: 0, clipboardChangeCount: count))
        XCTAssertEqual(coordinator.overlayService.currentItem?.optimizedData, item.optimizedData)
        let next = try imageOverlay()
        coordinator.overlayService.updateContent(next)
        XCTAssertFalse(coordinator.commitOverlayCrop(
            crop, for: item, duration: 0, clipboardChangeCount: pasteboard.changeCount
        ))
        XCTAssertEqual(coordinator.overlayService.currentItem?.id, next.id)
        XCTAssertEqual(pasteboard.string(forType: .string), "new")
    }

    func testSaveUsesJPEGExtensionWhenWebPEncoderFallsBack() async throws {
        let item = try imageOverlay(format: .webp)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try await SaveCoordinator.shared.writeOverlayItem(item, to: directory)
        XCTAssertEqual(url.pathExtension, "jpg")
        XCTAssertEqual(try Data(contentsOf: url), item.optimizedData)
    }

    func testOverlaySaveUsesDisplayedBytesAndExtensionAfterFolderJob() async throws {
        let coordinator = coordinatorWithTrackedImage()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        for isPDF in [false, true] {
            let displayed = isPDF ? Data("%PDF-displayed".utf8) : baseline.data
            let result = OptimizationResult(
                originalSize: original.data.count, optimizedSize: displayed.count,
                format: isPDF ? .jpeg : .png, duration: 0,
                originalDimensions: (1, 1), optimizedDimensions: (1, 1)
            )
            let item = OverlayItem(
                originalData: original.data, optimizedData: displayed, result: result,
                formatOverrideSelection: .jpeg, sourceAppBundleID: slack, pdfPageCount: isPDF ? 1 : nil
            )
            let folderData = Data("unrelated".utf8)
            XCTAssertTrue(coordinator.commitImageResult(
                original: Data("folder".utf8), optimized: folderData, format: .jpeg, clipboardChangeCount: nil
            ))
            XCTAssertEqual(coordinator.lastOptimizedData, folderData)
            let url = try await SaveCoordinator.shared.writeOverlayItem(item, to: directory)
            XCTAssertEqual(url.pathExtension, isPDF ? "pdf" : "png")
            XCTAssertEqual(try Data(contentsOf: url), displayed)
        }
    }

    func testFolderProcessingCannotChangeWhatUndoRestores() {
        let coordinator = coordinatorWithTrackedImage()
        XCTAssertTrue(coordinator.copyLastOptimized())
        XCTAssertTrue(coordinator.commitDocumentResult(
            original: Data("folder".utf8), optimized: Data("x".utf8), type: .pdf, clipboardChangeCount: nil
        ))
        XCTAssertTrue(coordinator.undoLastOptimization())
        XCTAssertEqual(clipboard(), original.data)
        XCTAssertTrue(coordinator.copyLastOptimized())
        XCTAssertEqual(pasteboard.data(forType: .pdf), Data("x".utf8))
        XCTAssertTrue(coordinator.undoLastOptimization())
        XCTAssertEqual(pasteboard.data(forType: .pdf), Data("folder".utf8))
    }

    func testNoSessionUndoCannotOverwriteNewerCopy() {
        enabled = false
        let coordinator = coordinatorWithTrackedImage()
        XCTAssertFalse(service.hasSession)
        copy(Payload(data: Data("newer".utf8), type: .string))
        XCTAssertFalse(coordinator.undoLastOptimization())
        XCTAssertEqual(clipboard(), Data("newer".utf8))
    }

    func testExplicitCopyOriginalAfterNewTextIsSeparateFromUndo() {
        for rulesEnabled in [false, true] {
            enabled = rulesEnabled
            let coordinator = coordinatorWithTrackedImage()
            copy(Payload(data: Data("newer".utf8), type: .string))
            XCTAssertFalse(coordinator.undoLastOptimization())
            XCTAssertEqual(clipboard(), Data("newer".utf8))
            XCTAssertTrue(coordinator.copyLastOriginal())
            XCTAssertEqual(pasteboard.data(forType: .tiff), original.data)
            XCTAssertFalse(service.hasSession)
            copy(Payload(data: Data("later".utf8), type: .string))
            XCTAssertFalse(coordinator.undoLastOptimization())
            XCTAssertEqual(clipboard(), Data("later".utf8))
        }
    }

    func testExplicitCopyOriginalFromFolderResultWithoutClipboardSession() {
        let coordinator = ProcessingCoordinator()
        coordinator.destinationPresetService = service
        coordinator.clipboardWatcher = ClipboardWatcher(pasteboard: pasteboard)
        copy(Payload(data: Data("newer".utf8), type: .string))
        XCTAssertFalse(coordinator.copyLastOriginal())
        let pdf = Data("original PDF".utf8)
        XCTAssertTrue(coordinator.commitDocumentResult(
            original: pdf, optimized: Data("smaller PDF".utf8), type: .pdf, clipboardChangeCount: nil
        ))
        XCTAssertFalse(coordinator.undoLastOptimization())
        XCTAssertEqual(clipboard(), Data("newer".utf8))
        XCTAssertTrue(coordinator.copyLastOriginal())
        XCTAssertEqual(pasteboard.data(forType: .pdf), pdf)
    }

    func testQueuedClipboardActionStopsWhenAnotherCopyArrivesBeforeItStarts() async {
        let coordinator = coordinatorWithTrackedImage()
        let task = coordinator.queueClipboardOptimization(original.data, sourceBundleID: "com.example.source")
        copy(Payload(data: Data("newer".utf8), type: .string))
        await task.value
        XCTAssertTrue(service.hasSession)
        XCTAssertFalse(coordinator.isProcessing)
        XCTAssertEqual(coordinator.lastSourceAppBundleID, "")
        XCTAssertEqual(clipboard(), Data("newer".utf8))
    }

    func testNilTransformAfterExternalCopyEndsSession() async {
        startSession()
        service.transform = { [unowned self] _, _ in
            copy(Payload(data: Data("newer".utf8), type: .string))
            return nil
        }
        await service.destinationDidChange(to: slack)
        XCTAssertFalse(service.hasSession)
        XCTAssertEqual(clipboard(), Data("newer".utf8))
    }

    func testLateRasterResultDoesNotChangeHistoryOrEnableUndo() {
        let coordinator = coordinatorWithTrackedImage()
        let count = pasteboard.changeCount
        copy(Payload(data: Data("newer".utf8), type: .string))
        XCTAssertFalse(coordinator.commitImageResult(
            original: Data("other".utf8), optimized: Data("x".utf8),
            format: .png, clipboardChangeCount: count
        ))
        XCTAssertEqual(coordinator.lastOptimizedData, baseline.data)
        XCTAssertFalse(coordinator.undoLastOptimization())
        XCTAssertEqual(clipboard(), Data("newer".utf8))
    }

    func testSkippedCopyDoesNotChangeOriginalPairedWithCopyOptimized() {
        let coordinator = coordinatorWithTrackedImage()
        let another = Payload(data: Data("different".utf8), type: .tiff)
        copy(another)
        service.begin(original: another, baseline: another, sourceBundleID: "finder")
        XCTAssertTrue(coordinator.undoLastOptimization())
        XCTAssertEqual(clipboard(), another.data)
        XCTAssertTrue(coordinator.copyLastOptimized())
        XCTAssertEqual(clipboard(), baseline.data)
        XCTAssertTrue(coordinator.undoLastOptimization())
        XCTAssertEqual(clipboard(), original.data)
    }

    func testNewActivationSupersedesQueuedInitialSwitch() async {
        startSession()
        service.scheduleInitialSwitch { [slack] in slack }
        await service.destinationDidChange(to: figma)
        await Task.yield()
        XCTAssertEqual(clipboard(), expected(.highQuality))
        XCTAssertEqual(writes.count, 1)
    }

    func testImageResultWithoutDestinationRulesHasBoundUndo() {
        enabled = false
        let coordinator = coordinatorWithTrackedImage()
        XCTAssertTrue(coordinator.commitImageResult(
            original: original.data, optimized: baseline.data, format: .png,
            clipboardChangeCount: pasteboard.changeCount
        ))
        XCTAssertTrue(coordinator.undoLastOptimization())
        XCTAssertEqual(clipboard(), original.data)
        copy(Payload(data: Data("newer".utf8), type: .string))
        XCTAssertFalse(coordinator.undoLastOptimization())
        XCTAssertEqual(clipboard(), Data("newer".utf8))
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
