import IWezModel

/// The composer's two ways of sending its text (DESIGN §6.6). Composer sends are never
/// paste-confirmed: writing the text in the composer already is the confirmation.
enum ComposerSend: Sendable, Hashable {
    /// "Send": `SendPaste(text)` then `SendKeyDown(Enter)`.
    case send
    /// "Insert": `SendPaste(text)` only, so the text waits at the pane's prompt.
    case insert

    /// The input messages for `text`, in order.
    func items(for text: String) -> [InputItem] {
        switch self {
        case .send: [.paste(text), .key(.enter, [])]
        case .insert: [.paste(text)]
        }
    }

    /// Sends `text` to `pane` with `send` and clears the pane's draft only once `send` reports the
    /// items sent; otherwise the draft stays, so composer text is never lost when the connection
    /// drops (`ux.md` §3) or the pane closes (§6.6 "Drafts are kept per pane"). `paneExists` is
    /// whether the host's model still has the pane: the core accepts input for any pane id, and
    /// the mux drops input for a pane it no longer has. Returns nil when sent, else the reason to
    /// show.
    @MainActor
    func deliver(
        _ text: String, isLive: Bool, paneExists: Bool, pane: PaneRef, drafts: ComposerDrafts,
        send: @MainActor ([InputItem]) -> Bool
    ) -> String? {
        if let reason = Self.unavailableReason(isLive: isLive, paneExists: paneExists, text: text) { return reason }
        guard send(items(for: text)) else {
            return "Not sent: the host is not connected. The text stays here as a draft."
        }
        drafts.clear(pane)
        return nil
    }

    /// Why Send and Insert are disabled, or nil when they are enabled.
    static func unavailableReason(isLive: Bool, paneExists: Bool, text: String) -> String? {
        if !isLive { return "The host is not connected. The text stays here as a draft." }
        if !paneExists { return "The pane has closed. The text stays here as a draft." }
        if text.isEmpty { return "Type or dictate the text to send." }
        return nil
    }
}
