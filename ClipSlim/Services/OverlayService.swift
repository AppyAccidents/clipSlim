import Foundation
import AppKit
import SwiftUI

enum CropShape: String, CaseIterable {
    case square = "Square"
    case circle = "Circle"
}

struct OverlayItem {
    let id = UUID()
    let originalData: Data
    let optimizedData: Data
    let result: OptimizationResult
    let formatOverrideSelection: ImageFormat
    let sourceAppBundleID: String
    let pdfPageCount: Int?

    // F1: Context-aware suggestion
    var suggestedPresetName: String?
    var suggestedAppName: String?

    // F3: Quality guard
    var qualityScore: Double?
    var qualityBelowThreshold: Bool = false

    // F6: Duplicate detection
    var isDuplicate: Bool = false
    var duplicateOptimizedData: Data?

    // Media-specific overlay data
    var videoResult: VideoOptimizationResult?
    var gifResult: GIFOptimizationResult?
    var svgResult: SVGOptimizationResult?

    enum MediaType {
        case image
        case pdf
        case video
        case gif
        case svg
    }

    var mediaType: MediaType {
        if videoResult != nil { return .video }
        if gifResult != nil { return .gif }
        if svgResult != nil { return .svg }
        if pdfPageCount != nil { return .pdf }
        return .image
    }

    init(originalData: Data, optimizedData: Data, result: OptimizationResult, formatOverrideSelection: ImageFormat, sourceAppBundleID: String, pdfPageCount: Int? = nil) {
        self.originalData = originalData
        self.optimizedData = optimizedData
        self.result = result
        self.formatOverrideSelection = formatOverrideSelection
        self.sourceAppBundleID = sourceAppBundleID
        self.pdfPageCount = pdfPageCount
    }
}

@MainActor
@Observable
final class OverlayService {
    private(set) var currentItem: OverlayItem?

    var onCopyOptimized: (() -> Void)?
    var onUndo: (() -> Void)?
    var onSaveAs: (() -> Void)?
    var onRemoveClipboardImage: (() -> Void)?
    var onApplyFormatOverride: ((ImageFormat) -> Void)?
    var onApplyResizeOverride: ((Int, Int) -> Void)?
    var onApplyCrop: ((CropShape, Int) -> Void)?
    var onOpenSettings: (() -> Void)?
    var onIgnoreImage: (() -> Void)?
    var onIgnoreApp: (() -> Void)?
    var onAcceptSuggestion: (() -> Void)?
    var onDismissSuggestion: (() -> Void)?
    var onReuseDuplicate: (() -> Void)?

    private var panel: NSPanel?
    private var dismissTimer: Timer?

    private let autoDismissSeconds: TimeInterval = 5.0

    func updateContent(_ item: OverlayItem) {
        currentItem = item
    }

    // Chosen anchor: top-right of the screen where the cursor is, so the overlay follows the active monitor.
    func show(item: OverlayItem) {
        updateContent(item)
        ensurePanel()
        positionPanel()
        panel?.orderFrontRegardless()
        scheduleDismiss()
    }

    func dismiss() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        panel?.orderOut(nil)
        currentItem = nil
    }

    func pauseDismiss() {
        dismissTimer?.invalidate()
        dismissTimer = nil
    }

    func resumeDismiss() {
        scheduleDismiss()
    }

    func shutdown() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        currentItem = nil
        onCopyOptimized = nil
        onUndo = nil
        onSaveAs = nil
        onRemoveClipboardImage = nil
        onApplyFormatOverride = nil
        onApplyResizeOverride = nil
        onApplyCrop = nil
        onOpenSettings = nil
        onIgnoreImage = nil
        onIgnoreApp = nil
        onAcceptSuggestion = nil
        onDismissSuggestion = nil
        onReuseDuplicate = nil
    }

    private func scheduleDismiss() {
        dismissTimer?.invalidate()
        dismissTimer = Timer.scheduledTimer(withTimeInterval: autoDismissSeconds, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.dismiss()
            }
        }
    }

    private func ensurePanel() {
        if panel != nil { return }

        let rootView = OverlayView()
            .environment(self)

        let hosting = NSHostingView(rootView: rootView)
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 392, height: 540),
            styleMask: [.nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false
        panel.contentView = hosting
        self.panel = panel
    }

    private func positionPanel() {
        guard let panel else { return }
        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouseLocation) } ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }

        let visible = screen.visibleFrame
        let x = visible.maxX - panel.frame.width - 16
        let y = visible.maxY - panel.frame.height - 16
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }
}
