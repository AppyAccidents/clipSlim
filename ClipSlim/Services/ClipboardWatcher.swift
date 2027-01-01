import Foundation
import AppKit
import CryptoKit
import UniformTypeIdentifiers

@Observable
final class ClipboardWatcher {

    private let pasteboard: NSPasteboard
    var changeCount: Int { pasteboard.changeCount }

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    private(set) var isWatching = false
    private(set) var currentPollInterval: TimeInterval = PollingProfile.active.rawValue

    private var timer: Timer?
    private var lastSeenChangeCount: Int = 0
    private var isWritingToPasteboard = false
    private var lastWrittenHash: String = ""
    private var lastChangeDate = Date()

    private let log = Logger.shared

    /// The app a newly detected copy is credited to: the last one activated before detection.
    private(set) var sourceAppBundleID = ""

    var onImageDetected: ((Data) -> Void)?
    var onVideoDetected: ((Data) -> Void)?
    var onGIFDetected: ((Data) -> Void)?
    var onSVGDetected: ((Data) -> Void)?

    enum PollingProfile: TimeInterval {
        case active = 0.5
        case warmIdle = 1.5
        case idle = 3.0
    }

#if DEBUG
    private(set) var debugTimerRecreationCount = 0
    private(set) var debugDirectExtractionCount = 0
    private(set) var debugNSImageFallbackCount = 0
    private(set) var debugURLFallbackCount = 0
#endif

    func start() {
        guard !isWatching else { return }
        isWatching = true
        lastSeenChangeCount = pasteboard.changeCount
        lastChangeDate = Date()
        scheduleTimer(interval: PollingProfile.active.rawValue)
        log.clipboard("Clipboard watcher started (changeCount: \(lastSeenChangeCount))")
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        isWatching = false
        currentPollInterval = PollingProfile.active.rawValue
        log.clipboard("Clipboard watcher stopped")
    }

    /// Call on app activation. Anything copied but not yet polled belongs to the app being left.
    func appDidActivate(_ bundleID: String) {
        if isWatching { checkClipboard() }
        sourceAppBundleID = bundleID
    }

    func shutdown() {
        stop()
        onImageDetected = nil
        onVideoDetected = nil
        onGIFDetected = nil
        onSVGDetected = nil
        lastWrittenHash = ""
        isWritingToPasteboard = false
        lastSeenChangeCount = 0
    }

    func writeToPasteboard(data: Data, format: ImageFormat) {
        let pasteboardType: NSPasteboard.PasteboardType = {
            switch format {
            case .png:
                return .png
            case .jpeg:
                return NSPasteboard.PasteboardType(UTType.jpeg.identifier)
            case .webp:
                return NSPasteboard.PasteboardType(UTType.webP.identifier)
            case .avif:
                return NSPasteboard.PasteboardType(ImageFormat.avif.utType)
            }
        }()
        writeToPasteboard(data: data, type: pasteboardType)
    }

    @discardableResult
    func writeToPasteboard(data: Data, type: NSPasteboard.PasteboardType) -> Int? {
        isWritingToPasteboard = true
        let pb = pasteboard
        pb.clearContents()
        guard pb.setData(data, forType: type) else {
            isWritingToPasteboard = false
            return nil
        }

        lastSeenChangeCount = pb.changeCount
        lastWrittenHash = sha256(data)
        lastChangeDate = Date()
        isWritingToPasteboard = false

        log.clipboard("Wrote \(type.rawValue) to pasteboard (changeCount: \(lastSeenChangeCount))")
        return lastSeenChangeCount
    }

    /// Writes a payload with everything originally copied alongside it.
    /// A restored original is not remembered as output, so copying it again is handled normally.
    func write(_ payload: DestinationPresetService.Payload, isOriginal: Bool) -> Int? {
        isWritingToPasteboard = true
        defer { isWritingToPasteboard = false }
        guard payload.write(to: pasteboard) else { return nil }
        lastSeenChangeCount = pasteboard.changeCount
        lastWrittenHash = isOriginal ? "" : sha256(payload.data)
        lastChangeDate = Date()
        log.clipboard("Wrote \(payload.type.rawValue) to pasteboard (changeCount: \(lastSeenChangeCount))")
        return lastSeenChangeCount
    }

    func snapshot() -> [[DestinationPresetService.Representation]] {
        DestinationPresetService.snapshot(of: pasteboard)
    }

    /// Public convenience to read current image data from the watched pasteboard.
    func readImageFromPasteboard() -> Data? {
        extractImageData(from: pasteboard)
    }

    func updateHashTracking(data: Data, isOriginal: Bool = false) {
        let pb = pasteboard
        lastSeenChangeCount = pb.changeCount
        lastWrittenHash = isOriginal ? "" : sha256(data)
        lastChangeDate = Date()
        log.clipboard("Updated hash tracking without pasteboard write (changeCount: \(lastSeenChangeCount))")
    }

    func removeImageContentSafely() -> Bool {
        let pb = pasteboard
        guard let items = pb.pasteboardItems, !items.isEmpty else { return false }

        var rebuilt: [NSPasteboardItem] = []
        var sawImageType = false

        for item in items {
            let newItem = NSPasteboardItem()
            for type in item.types {
                if isImagePasteboardType(type) {
                    sawImageType = true
                    continue
                }
                if let data = item.data(forType: type) {
                    newItem.setData(data, forType: type)
                } else if let text = item.string(forType: type) {
                    newItem.setString(text, forType: type)
                }
            }
            if !newItem.types.isEmpty {
                rebuilt.append(newItem)
            }
        }

        guard sawImageType else { return false }

        pb.clearContents()
        if !rebuilt.isEmpty {
            _ = pb.writeObjects(rebuilt)
        }

        lastSeenChangeCount = pb.changeCount
        log.clipboard("Removed image content from clipboard while preserving non-image types where possible")
        return true
    }

    static func interval(forIdleDuration seconds: TimeInterval) -> TimeInterval {
        if seconds >= 120 {
            return PollingProfile.idle.rawValue
        }
        if seconds >= 30 {
            return PollingProfile.warmIdle.rawValue
        }
        return PollingProfile.active.rawValue
    }

    static func hash(_ data: Data) -> String {
        let hash = SHA256.hash(data: data)
        return hash.compactMap { String(format: "%02x", $0) }.joined()
    }

    static func isSupportedImagePasteboardType(_ type: NSPasteboard.PasteboardType) -> Bool {
        if type == .png || type == .tiff { return true }
        if type.rawValue == "com.adobe.pdf" { return true }

        // Video types
        if type.rawValue == "public.movie" || type.rawValue == "public.mpeg-4" { return true }
        if let utType = UTType(type.rawValue), utType.conforms(to: .movie) { return true }

        // GIF type
        if type.rawValue == "com.compuserve.gif" { return true }
        if let utType = UTType(type.rawValue), utType.conforms(to: UTType(filenameExtension: "gif") ?? .data) { return true }

        // SVG type
        if type.rawValue == "public.svg-image" { return true }
        if let utType = UTType(type.rawValue), utType.conforms(to: .svg) { return true }

        if let utType = UTType(type.rawValue), utType.conforms(to: .pdf) { return true }
        return UTType(type.rawValue)?.conforms(to: .image) ?? false
    }

    // MARK: - Private

    private func scheduleTimer(interval: TimeInterval) {
        timer?.invalidate()
        currentPollInterval = interval
#if DEBUG
        debugTimerRecreationCount += 1
#endif
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.checkClipboard()
        }
    }

    private func maybeAdjustPollingInterval() {
        let idleDuration = Date().timeIntervalSince(lastChangeDate)
        let target = Self.interval(forIdleDuration: idleDuration)
        guard target != currentPollInterval else { return }
        scheduleTimer(interval: target)
        log.clipboard("Adaptive polling interval changed to \(String(format: "%.1f", target))s")
    }

    private func checkClipboard() {
        let pb = pasteboard
        let currentChangeCount = pb.changeCount

        if currentChangeCount == lastSeenChangeCount {
            maybeAdjustPollingInterval()
            return
        }

        lastSeenChangeCount = currentChangeCount
        lastChangeDate = Date()

        if currentPollInterval != PollingProfile.active.rawValue {
            scheduleTimer(interval: PollingProfile.active.rawValue)
        }

        guard !isWritingToPasteboard else {
            log.clipboard("Skipping: currently writing to pasteboard")
            return
        }

        guard let imageData = extractImageData(from: pb) else { return }

        let hash = sha256(imageData)
        guard hash != lastWrittenHash else {
            log.clipboard("Skipping: hash matches last written output")
            return
        }

        log.clipboard("New image detected on clipboard (\(ByteCountFormatter.string(fromByteCount: Int64(imageData.count), countStyle: .file)))")
        onImageDetected?(imageData)
    }

    private func extractImageData(from pb: NSPasteboard) -> Data? {
        let items = pb.pasteboardItems ?? []
        guard !items.isEmpty else { return nil }

        let hasImageItemType = items.contains { item in
            item.types.contains(where: isImagePasteboardType)
        }
        guard hasImageItemType else { return nil }

        // Check for specific media types in priority order: PDF > Video > GIF > SVG > Image

        // PDF check (handled by existing processImageData routing)
        for item in items {
            for type in item.types {
                if type.rawValue == "com.adobe.pdf" {
                    if let data = item.data(forType: type), !data.isEmpty {
#if DEBUG
                        debugDirectExtractionCount += 1
#endif
                        return data
                    }
                }
            }
        }

        // Video check
        for item in items {
            for type in item.types {
                if type.rawValue == "public.movie" || type.rawValue == "public.mpeg-4" {
                    if let data = item.data(forType: type), !data.isEmpty {
#if DEBUG
                        debugDirectExtractionCount += 1
#endif
                        onVideoDetected?(data)
                        return nil // Don't pass to onImageDetected
                    }
                }
                if let utType = UTType(type.rawValue), utType.conforms(to: .movie) {
                    if let data = item.data(forType: type), !data.isEmpty {
#if DEBUG
                        debugDirectExtractionCount += 1
#endif
                        onVideoDetected?(data)
                        return nil
                    }
                }
            }
        }

        // GIF check
        for item in items {
            for type in item.types {
                if type.rawValue == "com.compuserve.gif" {
                    if let data = item.data(forType: type), !data.isEmpty {
#if DEBUG
                        debugDirectExtractionCount += 1
#endif
                        onGIFDetected?(data)
                        return nil
                    }
                }
            }
        }

        // SVG check
        for item in items {
            for type in item.types {
                if type.rawValue == "public.svg-image" {
                    if let data = item.data(forType: type), !data.isEmpty {
#if DEBUG
                        debugDirectExtractionCount += 1
#endif
                        onSVGDetected?(data)
                        return nil
                    }
                }
            }
        }

        // Fall through to general image extraction
        for item in items {
            for type in item.types where isImagePasteboardType(type) {
                if let data = item.data(forType: type), !data.isEmpty {
#if DEBUG
                    debugDirectExtractionCount += 1
#endif
                    return data
                }
            }
        }

        // Fallbacks run only after explicit image type confirmation above.
        if let image = NSImage(pasteboard: pb),
           let tiff = image.tiffRepresentation {
#if DEBUG
            debugNSImageFallbackCount += 1
#endif
            return tiff
        }

        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingContentsConformToTypes: [UTType.image.identifier]
        ]) as? [URL], let firstURL = urls.first,
           let data = try? Data(contentsOf: firstURL) {
#if DEBUG
            debugURLFallbackCount += 1
#endif
            return data
        }

        return nil
    }

    private func isImagePasteboardType(_ type: NSPasteboard.PasteboardType) -> Bool {
        Self.isSupportedImagePasteboardType(type)
    }

    private func sha256(_ data: Data) -> String {
        Self.hash(data)
    }
}
