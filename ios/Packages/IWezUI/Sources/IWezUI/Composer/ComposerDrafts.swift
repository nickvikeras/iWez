import Foundation
import IWezModel
import Observation

/// The composer's unsent text, one draft per pane (DESIGN §6.6: "Drafts are kept per pane").
///
/// Every draft is written to `UserDefaults` under ``keyPrefix`` + `<host uuid>.<pane id>` as it
/// changes, so it survives a dropped connection and a relaunch (`ux.md` §3). Sending or inserting
/// the text clears it; cancelling the composer keeps it.
@MainActor
@Observable
public final class ComposerDrafts {
    public static let keyPrefix = "iwez.composer."

    @ObservationIgnored private let defaults: UserDefaults
    private var drafts: [PaneRef: String]

    /// Loads every draft saved under ``keyPrefix`` in `defaults`.
    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var drafts: [PaneRef: String] = [:]
        for (key, value) in defaults.dictionaryRepresentation() {
            guard let pane = Self.pane(forKey: key), let text = value as? String, !text.isEmpty else { continue }
            drafts[pane] = text
        }
        self.drafts = drafts
    }

    /// The draft of `pane`, or the empty string.
    public func draft(for pane: PaneRef) -> String {
        drafts[pane] ?? ""
    }

    /// Saves `text` as the draft of `pane`; the empty string removes it.
    public func setDraft(_ text: String, for pane: PaneRef) {
        guard drafts[pane] ?? "" != text else { return }
        if text.isEmpty {
            drafts[pane] = nil
            defaults.removeObject(forKey: Self.key(for: pane))
        } else {
            drafts[pane] = text
            defaults.set(text, forKey: Self.key(for: pane))
        }
    }

    /// Removes the draft of `pane` (its text was sent).
    public func clear(_ pane: PaneRef) {
        setDraft("", for: pane)
    }

    static func key(for pane: PaneRef) -> String {
        "\(keyPrefix)\(pane.host.uuidString).\(pane.pane)"
    }

    static func pane(forKey key: String) -> PaneRef? {
        guard key.hasPrefix(keyPrefix) else { return nil }
        let parts = key.dropFirst(keyPrefix.count).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let host = UUID(uuidString: String(parts[0])), let pane = UInt64(parts[1])
        else { return nil }
        return PaneRef(host: host, pane: pane)
    }
}
