#if canImport(UIKit)
import IWezModel
import SwiftUI

/// The composer (DESIGN §6.6, §7.2 item 4; `ux.md` §3): a native multi-line editor for prompts,
/// with autocorrect, smart punctuation and dictation left on, unlike the terminal's key-input view.
///
/// "Send" pastes the text and presses Enter; "Insert" only pastes it. The composer is an explicit
/// user action, so the presenter's `send` closure takes a one-shot grant
/// (`HostCommands.sendOnce`, §4.3) whether or not input is armed. The draft is saved per pane as
/// it is typed; Cancel keeps it, and a successful send clears it. Send and Insert are disabled
/// while the host is not live or the pane has closed, so the text stays in the sheet.
struct ComposerSheet: View {
    private let pane: PaneRef
    private let title: String
    private let stores: IWezStores
    private let drafts: ComposerDrafts
    private let send: @MainActor ([InputItem]) -> Bool

    @State private var text: String
    @State private var failure: String?
    @FocusState private var editorFocused: Bool
    @Environment(\.dismiss) private var dismiss

    /// - Parameters:
    ///   - pane: The pane the text goes to.
    ///   - title: The pane's `host · workspace › tab` (§7.2 header), shown as the target.
    ///   - stores: Whether the pane's host is live and still has the pane enables Send and Insert.
    ///   - drafts: The app's per-pane drafts.
    ///   - send: Sends the items in order under a one-shot grant; false when nothing was sent.
    init(
        pane: PaneRef, title: String, stores: IWezStores, drafts: ComposerDrafts,
        send: @escaping @MainActor ([InputItem]) -> Bool
    ) {
        self.pane = pane
        self.title = title
        self.stores = stores
        self.drafts = drafts
        self.send = send
        _text = State(initialValue: drafts.draft(for: pane))
    }

    var body: some View {
        let unavailable = ComposerSend.unavailableReason(isLive: isLive, paneExists: paneExists, text: text)
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: "to \(title)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .accessibilityLabel("To \(title)")
                TextEditor(text: $text)
                    .focused($editorFocused)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(.fill.tertiary, in: .rect(cornerRadius: 10))
                    .accessibilityLabel("Text to send")
                if let message = failure ?? unavailable {
                    Text(verbatim: message)
                        .font(.footnote)
                        .foregroundStyle(failure == nil ? Color.secondary : Color.red)
                }
                HStack(spacing: 12) {
                    Button { deliver(.insert) } label: {
                        Text("Insert").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityHint("Pastes the text without pressing Return")
                    Button { deliver(.send) } label: {
                        Text("Send").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .accessibilityHint("Pastes the text and presses Return")
                }
                .controlSize(.large)
                .disabled(unavailable != nil)
            }
            .padding()
            .navigationTitle("Composer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityHint("Keeps the text as a draft for this pane")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear { editorFocused = true }
        .onChange(of: text) { _, newText in
            failure = nil
            drafts.setDraft(newText, for: pane)
        }
    }

    private var isLive: Bool { stores.hosts.isLive(pane.host) }
    private var paneExists: Bool { stores.model.location(of: pane) != nil }

    private func deliver(_ mode: ComposerSend) {
        if let reason = mode.deliver(
            text, isLive: isLive, paneExists: paneExists, pane: pane, drafts: drafts, send: send
        ) {
            failure = reason
        } else {
            dismiss()
        }
    }
}
#endif
