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

    struct Representation: Equatable {
        let type: NSPasteboard.PasteboardType
        let data: Data
    }

    struct Payload: Equatable {
        let data: Data
        let type: NSPasteboard.PasteboardType
        /// Everything that was copied alongside `data`, so restoring it does not drop text or app data.
        /// Empty for a payload ClipSlim produced or a copy with a single representation.
        var items: [[Representation]] = []

        /// Replaces the clipboard with this payload.
        @discardableResult
        func write(to pasteboard: NSPasteboard) -> Bool {
            pasteboard.clearContents()
            guard !items.isEmpty else { return pasteboard.setData(data, forType: type) }
            return pasteboard.writeObjects(items.map { representations in
                let item = NSPasteboardItem()
                for representation in representations {
                    item.setData(representation.data, forType: representation.type)
                }
                return item
            })
        }
    }

    nonisolated static func snapshot(of pasteboard: NSPasteboard) -> [[Representation]] {
        let items = (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in
                item.data(forType: type).map { Representation(type: type, data: $0) }
            }
        }.filter { !$0.isEmpty }
        return items.joined().count > 1 ? items : []
    }

    private enum Outcome {
        /// The clipboard holds the requested version.
        case applied
        /// The preset could not be produced.
        case failed
        /// Disabled, superseded or the session ended, so the request never reached the clipboard.
        case skipped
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

    var clipboardChangeCount: Int { pasteboard.changeCount }

    var isEnabled: () -> Bool = { false }
    var presetForApp: (String) -> OptimizationPreset? = { _ in nil }
    /// Returns the original payload when the preset saves nothing, or nil to leave the clipboard alone.
    var transform: (Payload, OptimizationPreset) async -> Payload? = { _, _ in nil }
    /// Called only after a validated write, with the session's original and what is now on the clipboard.
    var didWrite: (_ original: Payload, _ written: Payload) -> Void = { _, _ in }

    private var session: Session?
    /// The last override that reached the clipboard, restored if a newer choice fails.
    private var appliedOverride: OptimizationPreset?
    private var latestDestination: String?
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
        session = Session(
            original: original,
            baseline: baseline,
            sourceBundleID: sourceBundleID,
            current: baseline,
            changeCount: pasteboard.changeCount
        )
    }

    func end() {
        generation += 1
        session = nil
        overridePreset = nil
        appliedOverride = nil
        latestDestination = nil
    }

    /// Whether the clipboard still holds a version of this original.
    func owns(original: Data) -> Bool {
        guard let session else { return false }
        return session.original.data == original && session.changeCount == pasteboard.changeCount
    }

    /// A lossless copy can start a session without updating the coordinator's last result.
    /// End the session even if another copy has already taken the clipboard.
    func takeOriginalForUndo() -> Payload? {
        defer { end() }
        guard let session, pasteboard.changeCount == session.changeCount else { return nil }
        return session.original
    }

    /// Do not let an older queued switch undo a newer activation or override.
    func scheduleInitialSwitch(frontmost: @escaping () -> String) {
        guard hasSession else { return }
        let request = generation
        Task { [weak self] in
            guard let self, generation == request else { return }
            let app = frontmost()
            guard app != Bundle.main.bundleIdentifier else { return }
            await applyIfAlreadySwitched(to: app)
        }
    }

    /// For right after `begin`: the user may have switched apps while the copy was being optimized.
    func applyIfAlreadySwitched(to bundleID: String) async {
        guard let session, bundleID != session.sourceBundleID else { return }
        await destinationDidChange(to: bundleID)
    }

    func destinationDidChange(to bundleID: String) async {
        latestDestination = bundleID
        if let session, pasteboard.changeCount != session.changeCount {
            end()
            return
        }
        guard overridePreset == nil else { return }
        await followAppRule(for: bundleID)
    }

    private func followAppRule(for bundleID: String) async {
        var request = generation + 1
        var outcome = await apply(presetForApp(bundleID))
        // A rule that cannot be applied must not leave the previous app's version behind.
        if outcome == .failed, request == generation {
            request += 1
            outcome = await apply(nil)
        }
        guard request == generation, session != nil else { return }
        if outcome == .applied {
            appliedOverride = nil
        } else if !isEnabled() {
            // This switch overtook a clear that never reached the clipboard, which still holds the override.
            overridePreset = appliedOverride
        }
    }

    /// `nil` returns to following app rules.
    func setOverride(_ preset: OptimizationPreset?, frontmostBundleID: String) async {
        guard isEnabled(), let active = session else { return }
        guard pasteboard.changeCount == active.changeCount else {
            end()
            return
        }
        // ClipSlim itself is not a paste destination.
        let app = frontmostBundleID == Bundle.main.bundleIdentifier
            ? latestDestination ?? active.sourceBundleID
            : frontmostBundleID
        overridePreset = preset
        let request = generation + 1
        let outcome = await apply(preset ?? presetForApp(app))
        guard request == generation, session != nil else { return }
        guard outcome != .applied else {
            appliedOverride = preset
            return
        }
        if preset == nil, outcome == .failed {
            // The rule cannot be produced, but clearing was explicit: go back to the copy-time result.
            appliedOverride = nil
            await apply(nil)
            return
        }
        // The choice never reached the clipboard, so it must not keep blocking app rules.
        overridePreset = appliedOverride
        if let appliedOverride {
            await apply(appliedOverride)
        } else {
            await followAppRule(for: latestDestination ?? app)
        }
    }

    @discardableResult
    private func apply(_ preset: OptimizationPreset?) async -> Outcome {
        // Any newer request makes older in-flight results stale, even one that writes nothing.
        generation += 1
        let request = generation

        guard isEnabled(), let active = session else { return .skipped }
        guard pasteboard.changeCount == active.changeCount else {
            end()
            return .skipped
        }

        var desired = active.baseline
        if let preset {
            guard let transformed = await transform(active.original, preset) else {
                if request == generation, pasteboard.changeCount != active.changeCount { end() }
                return isEnabled() ? .failed : .skipped
            }
            desired = transformed
        }

        guard request == generation, isEnabled(), var latest = session else { return .skipped }
        guard pasteboard.changeCount == latest.changeCount else {
            end()
            return .skipped
        }
        guard desired != latest.current else { return .applied }

        guard desired.write(to: pasteboard) else { end(); return .skipped }
        latest.current = desired
        latest.changeCount = pasteboard.changeCount
        session = latest
        didWrite(latest.original, desired)
        return .applied
    }
}
