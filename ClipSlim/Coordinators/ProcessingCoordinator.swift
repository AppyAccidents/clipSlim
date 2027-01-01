import Foundation
import AppKit
import ImageIO

@MainActor
@Observable
final class ProcessingCoordinator {

    private(set) var isProcessing = false {
        didSet {
            guard !isProcessing else { return }
            let waiters = idleWaiters
            idleWaiters = []
            waiters.forEach { $0.resume() }
        }
    }
    @ObservationIgnored private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    /// A copy ClipSlim left untouched. Undo has nothing to restore while it is still there.
    private var untouchedChangeCount: Int?
    private(set) var lastError: String?

    typealias Payload = DestinationPresetService.Payload
    // Folder and drop results are available for explicit copying, but never own Undo.
    private var lastResult: (original: Payload, optimized: Payload)?
    private var undoTarget: (original: Payload, changeCount: Int)?
    var lastOriginalData: Data? { lastResult?.original.data }
    var lastOptimizedData: Data? { lastResult?.optimized.data }
    private(set) var lastOptimizedFormat: ImageFormat = .jpeg
    private(set) var lastOriginalFormat: ImageFormat = .png
    private(set) var lastSourceAppBundleID: String = ""

    private let optimizer = ImageOptimizer.shared
    private let pdfOptimizer = PDFOptimizer.shared
    private let videoOptimizer = VideoOptimizer.shared
    private let gifOptimizer = GIFOptimizer.shared
    private let svgOptimizer = SVGOptimizer.shared
    private let log = Logger.shared

    private var optimizationCache: [String: (Data, OptimizationResult)] = [:]
    private var optimizationCacheOrder: [String] = []
    private let maxOptimizationCacheEntries = 10

    // MARK: - Dependencies (set by AppViewModel)

    var settings: AppSettings!
    var clipboardWatcher: ClipboardWatcher!
    var overlayService: OverlayService!
    var notificationService: NotificationService { NotificationService.shared }
    var folderWatcher: FolderWatcher!
    var dropZoneService: DropZoneService!
    var ignoreCache: IgnoreCache!

    var contextAwareService: ContextAwareService?
    var statsService: StatsService?
    var clipboardHistoryService: ClipboardHistoryService?
    var duplicateHashService: DuplicateHashService?
    var destinationPresetService: DestinationPresetService?

    var onEventRecorded: ((OptimizationEvent) -> Void)?
    var currentFrontmostBundleID: () -> String = { "" }
    var matchesFocusBundle: (String, [String]) -> Bool = { _, _ in false }

    // MARK: - Public

    func clearLastError() {
        lastError = nil
    }

    /// Capture the version before scheduling. The clipboard may change before the task starts.
    @discardableResult
    func queueClipboardOptimization(
        _ data: Data,
        format: ImageFormat? = nil,
        dimensions: (width: Int, height: Int)? = nil,
        sourceBundleID: String? = nil
    ) -> Task<Void, Never> {
        let count = clipboardWatcher.changeCount
        return Task { [weak self] in
            guard let self, clipboardWatcher.changeCount == count else { return }
            await processImageData(
                data, source: .clipboard, fileName: nil, outputFormatOverride: format,
                targetDimensions: dimensions, sourceBundleID: sourceBundleID
            )
        }
    }

    func processImageData(
        _ data: Data,
        source: OptimizationEvent.Source,
        fileName: String?,
        outputFormatOverride: ImageFormat?,
        targetDimensions: (width: Int, height: Int)?,
        sourceBundleID: String?
    ) async {
        if let fileType = OptimizableFileType.from(data: data), fileType.isPDF {
            await processClipboardPDF(data, sourceBundleID: sourceBundleID)
            return
        }

        if let fileType = OptimizableFileType.from(data: data) {
            if fileType.isGIF {
                await processGIFData(data, source: source, fileName: fileName)
                return
            }
            if fileType.isSVG {
                await processSVGData(data, source: source, fileName: fileName)
                return
            }
        }

        guard await waitForTurn(source: source), !settings.isPausedNow else { return }

        isProcessing = true
        lastError = nil
        defer { isProcessing = false }
        if source == .clipboard { dismissStaleOverlay() }

        // Taken before any await, so a copy made while we optimize is not overwritten.
        let startChangeCount = source == .clipboard ? clipboardWatcher.changeCount : nil
        let isForcedTransformation = outputFormatOverride != nil || targetDimensions != nil
        if source == .clipboard { destinationPresetService?.end() }

        do {
            let sourceBundleID = sourceBundleID ?? currentFrontmostBundleID()
            lastSourceAppBundleID = sourceBundleID
            let excludedBundleIDs = Set(settings.excludedBundleIDs)
            let focusedBundleIDs = settings.focusBundleIDs

            if excludedBundleIDs.contains(sourceBundleID) { return }

            let isFocusMode = source == .clipboard && settings.focusModeEnabled && matchesFocusBundle(sourceBundleID, focusedBundleIDs)

            let sourceHash = ClipboardWatcher.hash(data)
            if source == .clipboard && ignoreCache.contains(sourceHash) {
                log.clipboard("Skipped image due to ignore cache")
                return
            }

            let info = await Task.detached(priority: .utility) {
                ImageOptimizer.shared.inspect(data: data) ?? .init(dimensions: (0, 0), hasAlpha: false)
            }.value

            // F1: Context-aware preset override
            var effectivePreset = settings.selectedPreset
            var pendingSuggestionPresetName: String?
            var pendingSuggestionAppName: String?
            if let ctx = contextAwareService,
               let suggestion = ctx.suggestedPreset(for: sourceBundleID) {
                if suggestion.autoApply {
                    effectivePreset = suggestion.preset
                    log.app("Context-aware: auto-applying \(suggestion.preset.rawValue) for \(sourceBundleID)")
                } else {
                    // Show suggestion banner in overlay
                    let mapping = ctx.mappings.first { $0.bundleID == sourceBundleID }
                    pendingSuggestionPresetName = suggestion.preset.rawValue
                    pendingSuggestionAppName = mapping?.appName ?? sourceBundleID.components(separatedBy: ".").last
                }
            }

            // F2: Smart format selection
            var effectiveFormat = outputFormatOverride
            if effectiveFormat == nil && settings.smartFormatEnabled {
                let classification = await Task.detached(priority: .utility) {
                    ImageClassifier.shared.classify(data: data)
                }.value
                let config = FormatSelector.FormatSelectorConfig(from: settings)
                effectiveFormat = FormatSelector.shared.recommendFormat(
                    classification: classification,
                    hasAlpha: info.hasAlpha,
                    config: config
                )
                log.app("Smart format: \(classification.rawValue) -> \(effectiveFormat?.rawValue ?? "default")")
            }

            let quality: Double
            if settings.overridePresetQuality {
                quality = settings.globalQualityValue
            } else {
                quality = effectivePreset == .custom ? settings.customQuality : effectivePreset.quality
            }
            let maxDimension = effectivePreset == .custom ? settings.customMaxDimension : effectivePreset.maxDimension
            let stripMetadata = effectivePreset == .custom ? settings.customStripMetadata : effectivePreset.stripMetadata
            let allowTransparencyLoss = effectivePreset == .custom ? settings.customAllowTransparencyLoss : effectivePreset.allowTransparencyLoss

            // F4: Pipeline step overrides
            let enabledSteps = settings.enabledPipelineSteps
            let finalQuality = enabledSteps.contains(.compress) ? quality : 1.0
            let finalMaxDimension = enabledSteps.contains(.resize) ? maxDimension : Int.max
            let finalStripMetadata = enabledSteps.contains(.stripMetadata) ? stripMetadata : false
            // A format the user picked for this image applies even with automatic conversion off.
            let finalFormat = outputFormatOverride ?? (enabledSteps.contains(.convertFormat) ? effectiveFormat : nil)

            let effectiveMetadataPolicy: MetadataPolicy = finalStripMetadata ? settings.currentMetadataPolicy : .keepAll
            let config = ImageOptimizer.OptimizationConfig(
                quality: finalQuality,
                maxDimension: finalMaxDimension,
                stripMetadata: finalStripMetadata,
                allowTransparencyLoss: allowTransparencyLoss,
                preferredFormat: settings.preferredOutputFormat,
                preserveAlphaByForcingPNG: settings.preserveAlphaByForcingPNG,
                outputFormatOverride: finalFormat,
                targetDimensions: targetDimensions,
                metadataPolicy: effectiveMetadataPolicy
            )
            let cacheKey = cacheKeyFor(hash: sourceHash, config: config)

            let optimizedData: Data
            let result: OptimizationResult

            if let cached = optimizationCache[cacheKey] {
                optimizedData = cached.0
                result = cached.1
            } else {
                let optimizedTuple = try await OptimizationDispatch.run {
                    try await ImageOptimizer.shared.optimize(data: data, config: config)
                }
                optimizedData = optimizedTuple.data
                result = optimizedTuple.result
                cacheOptimization(cacheKey: cacheKey, data: optimizedData, result: result)
            }

            // Lossless skip guard: if optimized is larger or equal, use original
            if settings.selectedPreset == .lossless && !isForcedTransformation && result.optimizedSize >= result.originalSize {
                log.app("Lossless mode: optimized (\(result.optimizedSize)) >= original (\(result.originalSize)), skipping")
                if let startChangeCount {
                    trackForDestination(original: data, written: nil, sourceBundleID: sourceBundleID, changeCount: startChangeCount)
                }
                return
            }

            var bestData = optimizedData
            var bestResult = result

            if !isMeaningfulSavings(result), !isForcedTransformation {
                let preferredCandidate = config.outputFormatOverride ?? settings.preferredOutputFormat
                let alternateFormat: ImageFormat = preferredCandidate == .jpeg ? .png : .jpeg
                let canTryAlternate = alternateFormat == .png || !info.hasAlpha || allowTransparencyLoss
                if canTryAlternate {
                    let alternateConfig = ImageOptimizer.OptimizationConfig(
                        quality: quality,
                        maxDimension: maxDimension,
                        stripMetadata: stripMetadata,
                        allowTransparencyLoss: allowTransparencyLoss,
                        preferredFormat: settings.preferredOutputFormat,
                        preserveAlphaByForcingPNG: settings.preserveAlphaByForcingPNG,
                        outputFormatOverride: alternateFormat,
                        targetDimensions: targetDimensions,
                        metadataPolicy: effectiveMetadataPolicy
                    )
                    let alternateKey = cacheKeyFor(hash: sourceHash, config: alternateConfig)

                    let alternateData: Data
                    let alternateResult: OptimizationResult
                    if let cachedAlternate = optimizationCache[alternateKey] {
                        alternateData = cachedAlternate.0
                        alternateResult = cachedAlternate.1
                    } else {
                        let tuple = try await OptimizationDispatch.run {
                            try await ImageOptimizer.shared.optimize(data: data, config: alternateConfig)
                        }
                        alternateData = tuple.data
                        alternateResult = tuple.result
                        cacheOptimization(cacheKey: alternateKey, data: alternateData, result: alternateResult)
                    }

                    if alternateResult.optimizedSize < bestResult.optimizedSize {
                        bestData = alternateData
                        bestResult = alternateResult
                    }
                }
            }

            guard isForcedTransformation || isMeaningfulSavings(bestResult) else {
                log.app("Skipping: optimized output is not smaller (\(bestResult.formattedOriginalSize) -> \(bestResult.formattedOptimizedSize), \(String(format: "%.2f", bestResult.savingsPercentage))%)")
                if let startChangeCount {
                    trackForDestination(original: data, written: nil, sourceBundleID: sourceBundleID, changeCount: startChangeCount)
                }
                return
            }

            // F3: Quality Guard — compute SSIM
            var qualityScore: Double?
            var qualityBelowThreshold = false
            if settings.qualityGuardEnabled && !isForcedTransformation {
                let ssim = await Task.detached(priority: .utility) {
                    QualityScorer.shared.computeSSIM(original: data, optimized: bestData)
                }.value
                qualityScore = ssim
                qualityBelowThreshold = ssim < settings.qualityGuardThreshold
                if qualityBelowThreshold {
                    log.app("Quality Guard: SSIM \(String(format: "%.3f", ssim)) below threshold \(String(format: "%.2f", settings.qualityGuardThreshold))")
                }
            }

            // F6: Duplicate detection via ContentHashRecord (cross-session)
            var isDuplicate = false
            var duplicateOptimizedData: Data?
            if !isForcedTransformation, let hashService = duplicateHashService {
                let existing = hashService.findRecord(hash: sourceHash)
                if let existing {
                    isDuplicate = true
                    // Try to load previously optimized data
                    if let path = existing.optimizedFileURL {
                        duplicateOptimizedData = try? Data(contentsOf: URL(fileURLWithPath: path))
                    }
                    hashService.touchRecord(existing)
                    log.app("Duplicate detected: hash \(sourceHash.prefix(8))… seen at \(existing.firstSeenAt)")
                } else {
                    // Record this hash for future duplicate detection
                    hashService.recordHash(sourceHash, optimizedSize: bestResult.optimizedSize)
                }
            }

            // C1: Watermark — apply after optimization, before write
            let watermarkConfig = settings.currentWatermarkConfig
            if watermarkConfig.enabled && !isForcedTransformation {
                do {
                    bestData = try await Task.detached(priority: .utility) {
                        try WatermarkService.shared.apply(to: bestData, config: watermarkConfig)
                    }.value
                } catch {
                    log.app("Watermark failed: \(error.localizedDescription)")
                }
            }

            guard commitImageResult(original: data, optimized: bestData, format: bestResult.format,
                                    clipboardChangeCount: startChangeCount) else { return }
            if source == .clipboard {
                if !isFocusMode {
                    var item = OverlayItem(
                        originalData: data,
                        optimizedData: bestData,
                        result: bestResult,
                        formatOverrideSelection: bestResult.format,
                        sourceAppBundleID: sourceBundleID
                    )
                    item.suggestedPresetName = pendingSuggestionPresetName
                    item.suggestedAppName = pendingSuggestionAppName
                    item.qualityScore = qualityScore
                    item.qualityBelowThreshold = qualityBelowThreshold
                    item.isDuplicate = isDuplicate
                    item.duplicateOptimizedData = duplicateOptimizedData
                    overlayService.show(item: item)
                }

                // F10: Record to clipboard history
                clipboardHistoryService?.addEntry(
                    originalData: data,
                    optimizedData: bestData,
                    originalSize: bestResult.originalSize,
                    optimizedSize: bestResult.optimizedSize,
                    format: bestResult.format,
                    sourceBundleID: sourceBundleID
                )

                // A one-off format or size choice stays as the user made it.
                if !isForcedTransformation, let count = undoTarget?.changeCount {
                    trackForDestination(original: data, written: bestData, sourceBundleID: sourceBundleID, changeCount: count)
                }
            }

            let event = OptimizationEvent(
                timestamp: Date(),
                source: source,
                result: bestResult,
                fileName: fileName
            )
            onEventRecorded?(event)

            // F5: Persist to SwiftData
            statsService?.recordEvent(
                source: source.rawValue,
                originalSize: bestResult.originalSize,
                optimizedSize: bestResult.optimizedSize,
                format: bestResult.format.rawValue,
                duration: bestResult.duration,
                originalWidth: bestResult.originalDimensions.width,
                originalHeight: bestResult.originalDimensions.height,
                optimizedWidth: bestResult.optimizedDimensions.width,
                optimizedHeight: bestResult.optimizedDimensions.height,
                fileName: fileName,
                sourceBundleID: sourceBundleID,
                contentHash: sourceHash
            )

            if settings.notificationsEnabled {
                notificationService.sendOptimizationNotification(result: bestResult, source: source)
            }

            Task {
                await SaveCoordinator.shared.saveToDisk(
                    originalData: data,
                    optimizedData: bestData,
                    format: bestResult.format,
                    fileName: fileName,
                    sourceURL: nil,
                    settings: settings
                )
            }

            log.app("Optimization complete: \(bestResult.formattedOriginalSize) -> \(bestResult.formattedOptimizedSize) (\(String(format: "%.1f", bestResult.savingsPercentage))%)")
        } catch {
            lastError = error.localizedDescription
            log.error("Optimization failed: \(error.localizedDescription)", category: "optimizer")
        }
    }

    func processFileURL(_ url: URL) async {
        let fileType = OptimizableFileType.from(url: url)

        if case .pdf = fileType {
            await processPDFFileURL(url)
            return
        }

        if case .video = fileType {
            do {
                let data = try Data(contentsOf: url)
                await processVideoData(data, source: .folder, fileName: url.lastPathComponent)
            } catch {
                log.error("Failed to read video file \(url.lastPathComponent): \(error.localizedDescription)", category: "folder")
            }
            return
        }

        if case .gif = fileType {
            do {
                let data = try Data(contentsOf: url)
                await processGIFData(data, source: .folder, fileName: url.lastPathComponent)
            } catch {
                log.error("Failed to read GIF file \(url.lastPathComponent): \(error.localizedDescription)", category: "folder")
            }
            return
        }

        if case .svg = fileType {
            do {
                let data = try Data(contentsOf: url)
                await processSVGData(data, source: .folder, fileName: url.lastPathComponent)
            } catch {
                log.error("Failed to read SVG file \(url.lastPathComponent): \(error.localizedDescription)", category: "folder")
            }
            return
        }

        do {
            // F9: Evaluate folder rules
            let rulesData = settings.folderRulesData
            if let jsonData = rulesData.data(using: .utf8),
               let rules = try? JSONDecoder().decode([FolderRule].self, from: jsonData),
               !rules.isEmpty {
                let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                let ext = url.pathExtension.lowercased()
                let format: ImageFormat = ext == "png" ? .png : (ext == "webp" ? .webp : .jpeg)
                let context = RuleEvaluator.FileContext(
                    fileSize: fileSize, format: format, fileName: url.lastPathComponent,
                    hasAlpha: false, width: 0, height: 0
                )
                if let action = RuleEvaluator.shared.evaluate(rules: rules, context: context) {
                    if case .skip = action {
                        log.folder("Folder rule: skipping \(url.lastPathComponent)")
                        return
                    }
                    // Other actions can be applied to modify config below
                }
            }

            let config = ImageOptimizer.OptimizationConfig(from: settings)
            let (data, optimizedData, result) = try await OptimizationDispatch.run {
                let data = try Data(contentsOf: url)
                let (optimizedData, result) = try await ImageOptimizer.shared.optimize(data: data, config: config)
                return (data, optimizedData, result)
            }

            // Lossless skip guard: if optimized is larger or equal, use original
            if settings.selectedPreset == .lossless && result.optimizedSize >= result.originalSize {
                log.folder("Lossless mode: no savings for \(url.lastPathComponent), skipping")
                return
            }

            guard isMeaningfulSavings(result) else {
                log.folder("Skipping \(url.lastPathComponent): no meaningful savings (\(String(format: "%.2f", result.savingsPercentage))%)")
                return
            }

            _ = commitImageResult(original: data, optimized: optimizedData, format: result.format,
                                  clipboardChangeCount: nil)

            let outputURL: URL
            let renameTemplate = settings.renameTemplate
            if renameTemplate != "{name}_optimized" && !renameTemplate.isEmpty {
                let context = RenameContext(
                    originalName: url.deletingPathExtension().lastPathComponent,
                    outputExtension: result.format.fileExtension,
                    date: Date(),
                    sequenceNumber: 1,
                    width: result.optimizedDimensions.width,
                    height: result.optimizedDimensions.height,
                    formatName: result.format.rawValue.lowercased(),
                    presetName: settings.selectedPreset.rawValue,
                    savingsPercent: Int(result.savingsPercentage)
                )
                let renamedBase = BatchRenamer.rename(template: renameTemplate, context: context)
                let parent = url.deletingLastPathComponent()
                let optimizedDir = parent.appendingPathComponent("Optimized", isDirectory: true)
                outputURL = optimizedDir.appendingPathComponent("\(renamedBase).\(result.format.fileExtension)")
            } else {
                outputURL = folderWatcher.outputURL(for: url, format: result.format)
            }
            try await Task.detached(priority: .utility) {
                try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: nil)
                try optimizedData.write(to: outputURL, options: .atomic)
            }.value

            let event = OptimizationEvent(
                timestamp: Date(),
                source: .folder,
                result: result,
                fileName: url.lastPathComponent
            )
            onEventRecorded?(event)

            if settings.notificationsEnabled {
                notificationService.sendOptimizationNotification(result: result, source: .folder)
            }

            Task {
                await SaveCoordinator.shared.saveToDisk(
                    originalData: data,
                    optimizedData: optimizedData,
                    format: result.format,
                    fileName: url.lastPathComponent,
                    sourceURL: url,
                    settings: settings
                )
            }

            log.folder("Optimized \(url.lastPathComponent) -> \(outputURL.lastPathComponent)")
        } catch {
            log.error("Folder optimization failed for \(url.lastPathComponent): \(error.localizedDescription)", category: "folder")
        }
    }

    func processPDFFileURL(_ url: URL) async {
        guard settings.pdfCompressionEnabled else {
            log.folder("PDF compression disabled, skipping \(url.lastPathComponent)")
            return
        }

        do {
            let config = PDFOptimizer.PDFOptimizationConfig(from: settings)
            let (optimizedData, pdfResult) = try await OptimizationDispatch.run {
                let data = try Data(contentsOf: url)
                return try PDFOptimizer.shared.optimize(data: data, config: config)
            }

            guard pdfResult.optimizedSize < pdfResult.originalSize else {
                log.folder("Skipping PDF \(url.lastPathComponent): already optimized")
                return
            }

            let parent = url.deletingLastPathComponent()
            let optimizedDir = parent.appendingPathComponent("Optimized", isDirectory: true)
            let outputURL = optimizedDir.appendingPathComponent(
                url.deletingPathExtension().lastPathComponent + "-optimized.pdf"
            )
            try await Task.detached(priority: .utility) {
                try FileManager.default.createDirectory(at: optimizedDir, withIntermediateDirectories: true, attributes: nil)
                try optimizedData.write(to: outputURL, options: .atomic)
            }.value

            let result = OptimizationResult(
                originalSize: pdfResult.originalSize,
                optimizedSize: pdfResult.optimizedSize,
                format: .jpeg,
                duration: pdfResult.duration,
                originalDimensions: (0, 0),
                optimizedDimensions: (0, 0)
            )

            let event = OptimizationEvent(
                timestamp: Date(),
                source: .folder,
                result: result,
                fileName: url.lastPathComponent
            )
            onEventRecorded?(event)

            if settings.notificationsEnabled {
                notificationService.sendOptimizationNotification(result: result, source: .folder)
            }

            log.folder("Optimized PDF \(url.lastPathComponent) -> \(outputURL.lastPathComponent) (\(pdfResult.pageCount) pages)")
        } catch {
            log.error("PDF folder optimization failed for \(url.lastPathComponent): \(error.localizedDescription)", category: "folder")
        }
    }

    func processClipboardPDF(_ data: Data, sourceBundleID: String?) async {
        guard settings.pdfCompressionEnabled else {
            log.app("PDF compression disabled, skipping clipboard PDF")
            dismissStaleOverlay()
            return
        }

        guard await waitForTurn(source: .clipboard), !settings.isPausedNow else { return }

        isProcessing = true
        lastError = nil
        defer { isProcessing = false }
        dismissStaleOverlay()

        destinationPresetService?.end()
        let startChangeCount = clipboardWatcher.changeCount
        do {
            let config = PDFOptimizer.PDFOptimizationConfig(from: settings)
            let (optimizedData, pdfResult) = try await OptimizationDispatch.run {
                try PDFOptimizer.shared.optimize(data: data, config: config)
            }

            guard pdfResult.optimizedSize < pdfResult.originalSize else {
                log.app("Skipping clipboard PDF: already optimized")
                return
            }

            guard commitDocumentResult(
                original: data, optimized: optimizedData, type: NSPasteboard.PasteboardType("com.adobe.pdf"),
                clipboardChangeCount: startChangeCount
            ) else { return }
            lastOptimizedFormat = .jpeg
            lastOriginalFormat = .png

            let result = OptimizationResult(
                originalSize: pdfResult.originalSize,
                optimizedSize: pdfResult.optimizedSize,
                format: .jpeg,
                duration: pdfResult.duration,
                originalDimensions: (0, 0),
                optimizedDimensions: (0, 0)
            )

            let bundleID = sourceBundleID ?? currentFrontmostBundleID()
            let isFocusMode = settings.focusModeEnabled && matchesFocusBundle(bundleID, settings.focusBundleIDs)

            if !isFocusMode {
                overlayService.show(item: OverlayItem(
                    originalData: data,
                    optimizedData: optimizedData,
                    result: result,
                    formatOverrideSelection: .jpeg,
                    sourceAppBundleID: bundleID,
                    pdfPageCount: pdfResult.pageCount
                ))
            }

            let event = OptimizationEvent(
                timestamp: Date(),
                source: .clipboard,
                result: result,
                fileName: "clipboard.pdf"
            )
            onEventRecorded?(event)

            if settings.notificationsEnabled {
                notificationService.sendOptimizationNotification(result: result, source: .clipboard)
            }

            Task {
                await SaveCoordinator.shared.saveToDisk(
                    originalData: data,
                    optimizedData: optimizedData,
                    format: .jpeg,
                    fileName: "clipboard.pdf",
                    sourceURL: nil,
                    settings: settings
                )
            }

            log.app("PDF optimization complete: \(pdfResult.formattedOriginalSize) -> \(pdfResult.formattedOptimizedSize) (\(pdfResult.pageCount) pages)")
        } catch {
            lastError = error.localizedDescription
            log.error("Clipboard PDF optimization failed: \(error.localizedDescription)", category: "optimizer")
        }
    }

    func processDroppedFiles(_ urls: [URL]) async {
        guard !isProcessing else { return }
        isProcessing = true
        dropZoneService.isProcessing = true
        defer {
            dropZoneService.isProcessing = false
            isProcessing = false
        }

        for url in urls {
            let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            let itemID = dropZoneService.addPendingItem(fileName: url.lastPathComponent, originalSize: fileSize)
            dropZoneService.updateItem(id: itemID, state: .processing)

            let fileType = OptimizableFileType.from(url: url)

            do {
                switch fileType {
                case .pdf:
                    guard settings.pdfCompressionEnabled else {
                        dropZoneService.updateItem(id: itemID, state: .failed("PDF compression disabled"))
                        continue
                    }
                    let data = try Data(contentsOf: url)
                    let config = PDFOptimizer.PDFOptimizationConfig(from: settings)
                    let (optimizedData, pdfResult) = try await OptimizationDispatch.run {
                        try PDFOptimizer.shared.optimize(data: data, config: config)
                    }

                    guard pdfResult.optimizedSize < pdfResult.originalSize else {
                        dropZoneService.updateItem(id: itemID, state: .failed("PDF is already optimized"))
                        continue
                    }

                    let outputURL = url.deletingLastPathComponent()
                        .appendingPathComponent(url.deletingPathExtension().lastPathComponent + "-optimized.pdf")
                    try optimizedData.write(to: outputURL, options: .atomic)

                    let imageResult = OptimizationResult(
                        originalSize: pdfResult.originalSize,
                        optimizedSize: pdfResult.optimizedSize,
                        format: .jpeg,
                        duration: pdfResult.duration,
                        originalDimensions: (0, 0),
                        optimizedDimensions: (0, 0)
                    )

                    let event = OptimizationEvent(
                        timestamp: Date(),
                        source: .dropZone,
                        result: imageResult,
                        fileName: url.lastPathComponent
                    )
                    onEventRecorded?(event)

                    dropZoneService.updateItem(id: itemID, state: .completed(
                        savedBytes: pdfResult.savingsBytes,
                        savingsPercent: pdfResult.savingsPercentage
                    ))

                case .video:
                    dropZoneService.updateItem(id: itemID, state: .failed("Video optimization coming soon"))
                    continue

                case .gif:
                    dropZoneService.updateItem(id: itemID, state: .failed("GIF optimization coming soon"))
                    continue

                case .svg:
                    dropZoneService.updateItem(id: itemID, state: .failed("SVG optimization coming soon"))
                    continue

                case .image, nil:
                    let data = try Data(contentsOf: url)
                    let config = ImageOptimizer.OptimizationConfig(from: settings)
                    let (optimizedData, result) = try await OptimizationDispatch.run {
                        try await ImageOptimizer.shared.optimize(data: data, config: config)
                    }

                    guard result.optimizedSize < result.originalSize else {
                        dropZoneService.updateItem(id: itemID, state: .failed("No size reduction"))
                        continue
                    }

                    let outputURL: URL
                    let renameTemplate = settings.renameTemplate
                    if renameTemplate != "{name}_optimized" && !renameTemplate.isEmpty {
                        let context = RenameContext(
                            originalName: url.deletingPathExtension().lastPathComponent,
                            outputExtension: result.format.fileExtension,
                            date: Date(),
                            sequenceNumber: 1,
                            width: result.optimizedDimensions.width,
                            height: result.optimizedDimensions.height,
                            formatName: result.format.rawValue.lowercased(),
                            presetName: settings.selectedPreset.rawValue,
                            savingsPercent: Int(result.savingsPercentage)
                        )
                        let renamedBase = BatchRenamer.rename(template: renameTemplate, context: context)
                        outputURL = url.deletingLastPathComponent()
                            .appendingPathComponent("\(renamedBase).\(result.format.fileExtension)")
                    } else {
                        let nameWithoutExt = url.deletingPathExtension().lastPathComponent
                        outputURL = url.deletingLastPathComponent()
                            .appendingPathComponent("\(nameWithoutExt)-optimized.\(result.format.fileExtension)")
                    }
                    try optimizedData.write(to: outputURL, options: .atomic)

                    let event = OptimizationEvent(
                        timestamp: Date(),
                        source: .dropZone,
                        result: result,
                        fileName: url.lastPathComponent
                    )
                    onEventRecorded?(event)

                    dropZoneService.updateItem(id: itemID, state: .completed(
                        savedBytes: result.savingsBytes,
                        savingsPercent: result.savingsPercentage
                    ))
                }

                if settings.notificationsEnabled {
                    notificationService.sendOptimizationNotification(
                        result: OptimizationResult(
                            originalSize: 0, optimizedSize: 0, format: .jpeg,
                            duration: 0, originalDimensions: (0, 0), optimizedDimensions: (0, 0)
                        ),
                        source: .dropZone
                    )
                }
            } catch {
                dropZoneService.updateItem(id: itemID, state: .failed(error.localizedDescription))
                log.error("Drop zone optimization failed for \(url.lastPathComponent): \(error.localizedDescription)", category: "dropzone")
            }
        }
    }

    // MARK: - Video Processing

    func processVideoData(_ data: Data, source: OptimizationEvent.Source, fileName: String?) async {
        guard await waitForTurn(source: source), !settings.isPausedNow else { return }

        isProcessing = true
        defer { isProcessing = false }
        if source == .clipboard { dismissStaleOverlay() }

        do {
            if source == .clipboard { destinationPresetService?.end() }
            // Write video data to temp file (video must be processed from URL)
            let tempDir = FileManager.default.temporaryDirectory
            let tempURL = tempDir.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
            try data.write(to: tempURL, options: .atomic)
            defer { try? FileManager.default.removeItem(at: tempURL) }

            let config = VideoOptimizationConfig(from: settings)
            let (outputURL, videoResult) = try await OptimizationDispatch.run {
                try await VideoOptimizer.shared.optimize(inputURL: tempURL, config: config)
            }
            defer { try? FileManager.default.removeItem(at: outputURL) }

            let optimizedData = try Data(contentsOf: outputURL)

            // Create a compatible OptimizationResult for the overlay
            let result = OptimizationResult(
                originalSize: videoResult.originalSize,
                optimizedSize: videoResult.optimizedSize,
                format: .jpeg, // Placeholder format for video
                duration: videoResult.processingTime,
                originalDimensions: (videoResult.resolutionWidth, videoResult.resolutionHeight),
                optimizedDimensions: (videoResult.resolutionWidth, videoResult.resolutionHeight)
            )

            let event = OptimizationEvent(
                timestamp: Date(),
                source: source,
                result: result,
                fileName: fileName ?? "Video"
            )
            onEventRecorded?(event)

            if settings.notificationsEnabled {
                notificationService.sendOptimizationNotification(result: result, source: source)
            }

            log.app("Video optimized: \(videoResult.formattedOriginalSize) -> \(videoResult.formattedOptimizedSize) (\(String(format: "%.1f", videoResult.savingsPercentage))%)")
        } catch {
            lastError = error.localizedDescription
            log.error("Video processing failed: \(error.localizedDescription)", category: "video")
        }
    }

    // MARK: - GIF Processing

    func processGIFData(_ data: Data, source: OptimizationEvent.Source, fileName: String?) async {
        guard await waitForTurn(source: source), !settings.isPausedNow else { return }

        isProcessing = true
        defer { isProcessing = false }
        if source == .clipboard { dismissStaleOverlay() }

        if source == .clipboard { destinationPresetService?.end() }
        let startChangeCount = source == .clipboard ? clipboardWatcher.changeCount : nil
        do {
            let config = GIFOptimizationConfig(from: settings)
            let (optimizedData, gifResult) = try await OptimizationDispatch.run {
                try await GIFOptimizer.shared.optimizeGIF(data: data, config: config)
            }

            // Skip if no savings
            guard gifResult.optimizedSize < gifResult.originalSize else {
                log.app("GIF optimization: no savings, skipping")
                return
            }

            guard commitDocumentResult(
                original: data, optimized: optimizedData, type: NSPasteboard.PasteboardType("com.compuserve.gif"),
                clipboardChangeCount: startChangeCount
            ) else { return }

            let result = OptimizationResult(
                originalSize: gifResult.originalSize,
                optimizedSize: gifResult.optimizedSize,
                format: .png, // Placeholder format for GIF
                duration: gifResult.processingTime,
                originalDimensions: (0, 0),
                optimizedDimensions: (0, 0)
            )

            let event = OptimizationEvent(
                timestamp: Date(),
                source: source,
                result: result,
                fileName: fileName ?? "GIF"
            )
            onEventRecorded?(event)

            if settings.notificationsEnabled {
                notificationService.sendOptimizationNotification(result: result, source: source)
            }

            log.app("GIF optimized: \(gifResult.formattedOriginalSize) -> \(gifResult.formattedOptimizedSize) (\(String(format: "%.1f", gifResult.savingsPercentage))%) frames: \(gifResult.originalFrameCount) -> \(gifResult.frameCount)")
        } catch {
            lastError = error.localizedDescription
            log.error("GIF processing failed: \(error.localizedDescription)", category: "gif")
        }
    }

    // MARK: - SVG Processing

    func processSVGData(_ data: Data, source: OptimizationEvent.Source, fileName: String?) async {
        guard await waitForTurn(source: source), !settings.isPausedNow else { return }

        isProcessing = true
        defer { isProcessing = false }
        if source == .clipboard { dismissStaleOverlay() }

        if source == .clipboard { destinationPresetService?.end() }
        let startChangeCount = source == .clipboard ? clipboardWatcher.changeCount : nil
        do {
            let (optimizedData, svgResult) = try await OptimizationDispatch.run {
                try await SVGOptimizer.shared.optimize(data: data)
            }

            // Skip if no savings
            guard svgResult.optimizedSize < svgResult.originalSize else {
                log.app("SVG optimization: no savings, skipping")
                return
            }

            guard commitDocumentResult(
                original: data, optimized: optimizedData, type: NSPasteboard.PasteboardType("public.svg-image"),
                clipboardChangeCount: startChangeCount
            ) else { return }

            let result = OptimizationResult(
                originalSize: svgResult.originalSize,
                optimizedSize: svgResult.optimizedSize,
                format: .png, // Placeholder format for SVG
                duration: svgResult.processingTime,
                originalDimensions: (0, 0),
                optimizedDimensions: (0, 0)
            )

            let event = OptimizationEvent(
                timestamp: Date(),
                source: source,
                result: result,
                fileName: fileName ?? "SVG"
            )
            onEventRecorded?(event)

            if settings.notificationsEnabled {
                notificationService.sendOptimizationNotification(result: result, source: source)
            }

            log.app("SVG optimized: \(svgResult.formattedOriginalSize) -> \(svgResult.formattedOptimizedSize) (\(String(format: "%.1f", svgResult.savingsPercentage))%) elements removed: \(svgResult.elementsRemoved), comments: \(svgResult.commentsRemoved)")
        } catch {
            lastError = error.localizedDescription
            log.error("SVG processing failed: \(error.localizedDescription)", category: "svg")
        }
    }

    // MARK: - Destination Presets

    func commitDocumentResult(
        original: Data, optimized: Data, type: NSPasteboard.PasteboardType, clipboardChangeCount: Int?
    ) -> Bool {
        commitResult(original: Payload(data: original, type: type),
                     optimized: Payload(data: optimized, type: type), clipboardChangeCount: clipboardChangeCount)
    }

    func commitOverlayCrop(_ cropped: Data, for item: OverlayItem, duration: TimeInterval, clipboardChangeCount: Int) -> Bool {
        // A queued crop belongs to one overlay and one clipboard version.
        guard overlayService.currentItem?.id == item.id,
              let source = CGImageSourceCreateWithData(cropped as CFData, nil) else { return false }
        let dimensions = optimizer.getImageDimensions(source: source)
        guard dimensions.width > 0, dimensions.height > 0,
              commitImageResult(original: item.originalData, optimized: cropped, format: .png,
                                clipboardChangeCount: clipboardChangeCount) else { return false }

        // The crop can be smaller than requested. Drop metadata for the previous encode.
        let result = OptimizationResult(
            originalSize: item.originalData.count, optimizedSize: cropped.count, format: .png,
            duration: duration, originalDimensions: item.result.originalDimensions, optimizedDimensions: dimensions
        )
        overlayService.updateContent(OverlayItem(
            originalData: item.originalData, optimizedData: cropped, result: result,
            formatOverrideSelection: .png, sourceAppBundleID: item.sourceAppBundleID
        ))
        return true
    }

    func commitImageResult(
        original: Data, optimized: Data, format: ImageFormat, clipboardChangeCount: Int?
    ) -> Bool {
        let originalPayload = DestinationPresetService.payload(for: original)
            ?? Payload(data: original, type: .png)
        let optimizedPayload = DestinationPresetService.payload(for: optimized)
            ?? Payload(data: optimized, type: .init(format.utType))
        guard commitResult(original: originalPayload, optimized: optimizedPayload,
                           clipboardChangeCount: clipboardChangeCount) else { return false }
        lastOriginalFormat = detectFormat(from: original)
        lastOptimizedFormat = format
        return true
    }

    /// Only commit a clipboard result if its input is still current. Disk results have no count.
    private func commitResult(original: Payload, optimized: Payload, clipboardChangeCount: Int?) -> Bool {
        var original = original
        if let clipboardChangeCount {
            guard clipboardWatcher.changeCount == clipboardChangeCount else { return false }
            original = withRepresentations(original)
            guard writeClipboard(optimized, original: original) else { return false }
        }
        lastResult = (original, optimized)
        return true
    }

    /// An overlay can still be visible after another job has updated the last result.
    func copyOverlayResult(_ item: OverlayItem, optimized: Data) {
        let count = clipboardWatcher.changeCount
        switch item.mediaType {
        case .image:
            _ = commitImageResult(original: item.originalData, optimized: optimized,
                                  format: item.result.format, clipboardChangeCount: count)
        case .pdf, .gif, .svg:
            let type: NSPasteboard.PasteboardType = item.mediaType == .pdf ? .pdf
                : .init(item.mediaType == .gif ? "com.compuserve.gif" : "public.svg-image")
            _ = commitDocumentResult(original: item.originalData, optimized: optimized,
                                     type: type, clipboardChangeCount: count)
        case .video:
            break
        }
    }

    func copyLastOptimized() -> Bool {
        guard let lastResult else { return false }
        return writeClipboard(lastResult.optimized, original: lastResult.original)
    }

    /// Option+2 explicitly copies the latest result, even if another app owns the clipboard.
    func copyLastOriginal() -> Bool {
        guard let original = lastResult?.original else { return false }
        return writeClipboard(original, original: original)
    }

    func undoLastOptimization() -> Bool {
        guard let original = originalForUndo() else { return false }
        // Rewriting an untouched copy could only lose what was copied with it.
        if untouchedChangeCount == clipboardWatcher.changeCount { return true }
        return writeClipboard(original, original: original)
    }

    private func writeClipboard(_ payload: Payload, original: Payload) -> Bool {
        destinationPresetService?.end()
        guard let count = clipboardWatcher.write(payload, isOriginal: payload.data == original.data) else { return false }
        undoTarget = (original, count)
        return true
    }

    /// Called after a successful destination write. Keep the session alive for further app switches.
    func commitDestinationWrite(original: Payload, written: Payload) {
        lastResult = (original, written)
        lastOriginalFormat = detectFormat(from: original.data)
        lastOptimizedFormat = ImageFormat.allCases.first { $0.utType == written.type.rawValue } ?? detectFormat(from: written.data)
        if let count = destinationPresetService?.clipboardChangeCount ?? clipboardWatcher?.changeCount {
            undoTarget = (original, count)
        }
    }

    func originalForUndo() -> Payload? {
        if let service = destinationPresetService, service.hasSession {
            guard let original = service.takeOriginalForUndo() else { return nil }
            undoTarget = (original, service.clipboardChangeCount)
        }
        guard let undoTarget,
              undoTarget.changeCount == (destinationPresetService?.clipboardChangeCount ?? clipboardWatcher?.changeCount)
        else { return nil }
        return undoTarget.original
    }

    private func trackForDestination(original: Data, written: Data?, sourceBundleID: String, changeCount: Int) {
        guard var originalPayload = DestinationPresetService.payload(for: original),
              clipboardWatcher.changeCount == changeCount else { return }
        if written == nil {
            // A skipped copy still owns its original, even when destination rules are off. A re-run from
            // the overlay is not a copy: the clipboard then holds ClipSlim's output, so leave Undo as it is.
            guard clipboardWatcher.readImageFromPasteboard() == original else { return }
            originalPayload.items = clipboardWatcher.snapshot()
            untouchedChangeCount = changeCount
        } else {
            originalPayload = withRepresentations(originalPayload)
        }
        guard let baseline = written.map(DestinationPresetService.payload(for:)) ?? originalPayload else { return }
        undoTarget = (originalPayload, changeCount)
        guard let service = destinationPresetService else { return }
        service.begin(original: originalPayload, baseline: baseline, sourceBundleID: sourceBundleID)
        service.scheduleInitialSwitch(frontmost: currentFrontmostBundleID)
    }

    /// Attach what was copied with `original`: read it while the copy is still on the clipboard,
    /// or carry it over from the result ClipSlim is replacing.
    private func withRepresentations(_ original: Payload) -> Payload {
        var payload = original
        let items = clipboardWatcher.snapshot()
        if items.joined().contains(where: { $0.data == original.data }) {
            payload.items = items
        } else if let known = undoTarget?.original, known.data == original.data {
            payload.items = known.items
        }
        return payload
    }

    /// Clipboard jobs wait for the current one; the newest copy wins. Other jobs are dropped as before.
    private func waitForTurn(source: OptimizationEvent.Source) async -> Bool {
        guard isProcessing else { return true }
        guard source == .clipboard else {
            log.app("Already processing, skipping")
            return false
        }
        let changeCount = clipboardWatcher.changeCount
        while isProcessing {
            await withCheckedContinuation { idleWaiters.append($0) }
        }
        return clipboardWatcher.changeCount == changeCount
    }

    // MARK: - Overlay ownership

    /// An overlay may act on the clipboard only while it still holds a version of the overlay's image.
    func clipboardBelongs(to item: OverlayItem) -> Bool {
        if let service = destinationPresetService, service.hasSession {
            return service.owns(original: item.originalData)
        }
        return undoTarget?.changeCount == clipboardWatcher.changeCount && undoTarget?.original.data == item.originalData
    }

    func removeClipboardImage(for item: OverlayItem) -> Bool {
        guard clipboardBelongs(to: item), clipboardWatcher.removeImageContentSafely() else { return false }
        destinationPresetService?.end()
        return true
    }

    /// Stop later app switches from rewriting an image the user asked ClipSlim to ignore.
    func endDestinationSession(for item: OverlayItem) {
        guard let service = destinationPresetService, service.owns(original: item.originalData) else { return }
        service.end()
    }

    private func dismissStaleOverlay() {
        guard let overlayService, let item = overlayService.currentItem, !clipboardBelongs(to: item) else { return }
        overlayService.dismiss()
    }

    func destinationPayload(
        for original: DestinationPresetService.Payload,
        preset: OptimizationPreset
    ) async -> DestinationPresetService.Payload? {
        let data = original.data
        let steps = settings.enabledPipelineSteps
        let isCustom = preset == .custom

        var format: ImageFormat?
        if settings.smartFormatEnabled && steps.contains(.convertFormat) {
            let formatConfig = FormatSelector.FormatSelectorConfig(from: settings)
            format = await Task.detached(priority: .utility) {
                let hasAlpha = ImageOptimizer.shared.inspect(data: data)?.hasAlpha ?? false
                let classification = ImageClassifier.shared.classify(data: data)
                return FormatSelector.shared.recommendFormat(classification: classification, hasAlpha: hasAlpha, config: formatConfig)
            }.value
        }

        var quality = isCustom ? settings.customQuality : preset.quality
        if settings.overridePresetQuality { quality = settings.globalQualityValue }
        let stripMetadata = steps.contains(.stripMetadata) && (isCustom ? settings.customStripMetadata : preset.stripMetadata)
        // The destination preset decides stripping, not the preset selected in the menu.
        let metadataPolicy: MetadataPolicy = !stripMetadata ? .keepAll
            : settings.metadataPolicyData.isEmpty ? .fromLegacy(stripMetadata: true)
            : settings.currentMetadataPolicy

        let config = ImageOptimizer.OptimizationConfig(
            quality: steps.contains(.compress) ? quality : 1.0,
            maxDimension: steps.contains(.resize) ? (isCustom ? settings.customMaxDimension : preset.maxDimension) : Int.max,
            stripMetadata: stripMetadata,
            allowTransparencyLoss: isCustom ? settings.customAllowTransparencyLoss : preset.allowTransparencyLoss,
            preferredFormat: settings.preferredOutputFormat,
            preserveAlphaByForcingPNG: settings.preserveAlphaByForcingPNG,
            outputFormatOverride: format,
            metadataPolicy: metadataPolicy
        )

        do {
            let cacheKey = cacheKeyFor(hash: ClipboardWatcher.hash(data), config: config)
            var optimized: Data
            let result: OptimizationResult
            if let cached = optimizationCache[cacheKey] {
                (optimized, result) = cached
            } else {
                (optimized, result) = try await OptimizationDispatch.run {
                    try await ImageOptimizer.shared.optimize(data: data, config: config)
                }
                cacheOptimization(cacheKey: cacheKey, data: optimized, result: result)
            }
            var payload = original
            if isMeaningfulSavings(result) {
                let watermark = settings.currentWatermarkConfig
                if watermark.enabled {
                    let unmarked = optimized
                    // Same fallback as the copy-time pass: a broken watermark leaves the image unmarked.
                    do {
                        optimized = try await Task.detached(priority: .utility) {
                            try WatermarkService.shared.apply(to: unmarked, config: watermark)
                        }.value
                    } catch {
                        log.app("Watermark failed: \(error.localizedDescription)")
                    }
                }
                payload = DestinationPresetService.payload(for: optimized) ?? original
            }
            return payload
        } catch {
            log.error("Destination preset failed: \(error.localizedDescription)", category: "optimizer")
            return nil
        }
    }

    // MARK: - Helpers

    func isMeaningfulSavings(_ result: OptimizationResult) -> Bool {
        result.optimizedSize < result.originalSize
    }

    func detectFormat(from data: Data) -> ImageFormat {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String? else {
            return .png
        }

        let lower = type.lowercased()
        if lower.contains("png") { return .png }
        return .jpeg
    }

    private func cacheKeyFor(hash: String, config: ImageOptimizer.OptimizationConfig) -> String {
        [
            hash,
            String(format: "%.3f", config.quality),
            "\(config.maxDimension)",
            config.stripMetadata ? "meta0" : "meta1",
            config.allowTransparencyLoss ? "alpha0" : "alpha1",
            config.preferredFormat.rawValue,
            config.outputFormatOverride?.rawValue ?? "none",
            config.targetDimensions.map { "\($0.width)x\($0.height)" } ?? "source",
            config.preserveAlphaByForcingPNG ? "png1" : "png0",
            String(describing: config.metadataPolicy)
        ].joined(separator: "|")
    }

    private func cacheOptimization(cacheKey: String, data: Data, result: OptimizationResult) {
        optimizationCache[cacheKey] = (data, result)
        optimizationCacheOrder.removeAll { $0 == cacheKey }
        optimizationCacheOrder.append(cacheKey)

        while optimizationCacheOrder.count > maxOptimizationCacheEntries {
            let oldest = optimizationCacheOrder.removeFirst()
            optimizationCache.removeValue(forKey: oldest)
        }
    }
}
