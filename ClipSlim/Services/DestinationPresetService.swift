import AppKit
import Foundation
import ImageIO

/// Re-optimizes the image ClipSlim is holding on the clipboard for the app the user switches to.
///
/// Every rewrite starts from the original bytes, and only happens while the clipboard is still
/// the one ClipSlim last saw. Anything else writing to it ends the session.
@MainActor
@Observable
final class DestinationPresetService {

    struct Payload: Equatable {
        let data: Data
        let type: NSPasteboard.PasteboardType
    }

    private struct Session {
        let original: Payload
        /// What the copy-time pass left on the clipboard, restored for apps without a rule.
        let baseline: Payload
        let sourceBundleID: String
        var current: Payload
        var changeCount: Int
    }

    /// Set by an explicit menu choice. Wins over app rules until the next copy.
    private(set) var overridePreset: OptimizationPreset?

    var hasSession: Bool { session != nil }

    // Losing the clipboard invalidates Undo even after switching apps ends the session.
    private var undoChangeCount: Int?
    var undoInvalidated: Bool {
        guard let undoChangeCount else { return false }
        return pasteboard.changeCount != undoChangeCount
    }

    func resetUndoInvalidation() {
        undoChangeCount = nil
    }

    /// A deliberate copy replaces the tracked image and becomes the new undo boundary.
    func recordClipboardWrite(changeCount: Int) {
        end()
        undoChangeCount = changeCount
    }

    var isEnabled: () -> Bool = { false }
    var presetForApp: (String) -> OptimizationPreset? = { _ in nil }
    /// Returns the original payload when the preset saves nothing, or nil to leave the clipboard alone.
    var transform: (Payload, OptimizationPreset) async -> Payload? = { _, _ in nil }
    /// Called only after a validated write, with the session's original and what is now on the clipboard.
    var didWrite: (_ original: Payload, _ written: Payload) -> Void = { _, _ in }

    private var session: Session?
    private var generation = 0
    private let pasteboard: NSPasteboard

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    static func payload(for data: Data) -> Payload? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String? else {
            return nil
        }
        return Payload(data: data, type: NSPasteboard.PasteboardType(type))
    }

    /// Starts tracking the image that is on the clipboard right now.
    func begin(original: Payload, baseline: Payload, sourceBundleID: String) {
        end()
        guard isEnabled() else { return }
        resetUndoInvalidation()
        session = Session(
            original: original,
            baseline: baseline,
            sourceBundleID: sourceBundleID,
            current: baseline,
            changeCount: pasteboard.changeCount
        )
    }

    func end() {
        if let session, pasteboard.changeCount != session.changeCount {
            undoChangeCount = session.changeCount
        }
        generation += 1
        session = nil
        overridePreset = nil
    }

    /// A lossless copy can start a session without updating the coordinator's last result.
    /// End the session even if another copy has already taken the clipboard.
    func takeOriginalForUndo() -> Payload? {
        defer { end() }
        guard let session, pasteboard.changeCount == session.changeCount else { return nil }
        return session.original
    }

    /// For right after `begin`: the user may have switched apps while the copy was being optimized.
    func applyIfAlreadySwitched(to bundleID: String) async {
        guard let session, bundleID != session.sourceBundleID else { return }
        await destinationDidChange(to: bundleID)
    }

    func destinationDidChange(to bundleID: String) async {
        guard overridePreset == nil else { return }
        await apply(presetForApp(bundleID))
    }

    /// `nil` returns to following app rules.
    func setOverride(_ preset: OptimizationPreset?, frontmostBundleID: String) async {
        guard session != nil else { return }
        overridePreset = preset
        await apply(preset ?? presetForApp(frontmostBundleID))
    }

    private func apply(_ preset: OptimizationPreset?) async {
        // Any newer request makes older in-flight results stale, even one that writes nothing.
        generation += 1
        let request = generation

        guard isEnabled(), let active = session else { return }
        guard pasteboard.changeCount == active.changeCount else {
            end()
            return
        }

        var desired = active.baseline
        if let preset {
            guard let transformed = await transform(active.original, preset) else { return }
            desired = transformed
        }

        guard request == generation, isEnabled(), var latest = session else { return }
        guard pasteboard.changeCount == latest.changeCount else {
            end()
            return
        }
        guard desired != latest.current else { return }

        pasteboard.clearContents()
        pasteboard.setData(desired.data, forType: desired.type)
        latest.current = desired
        latest.changeCount = pasteboard.changeCount
        session = latest
        didWrite(latest.original, desired)
    }
}
