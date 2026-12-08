#if canImport(UIKit)
import IWezInput
import SwiftUI
import UniformTypeIdentifiers

/// The pane menu's input entries: "Saved commands…" (§7.11) and a system paste control for an
/// image (§10.5). The paste control reads the pasteboard without the system asking for
/// permission, and is enabled only while the pasteboard holds an image.
struct TerminalPaneInputMenuItems: View {
    let commands: TerminalScreenCommands
    let isLive: Bool

    var body: some View {
        Button {
            commands.openSavedCommands()
        } label: {
            Label("Saved commands…", systemImage: "text.badge.plus")
        }
        .disabled(!isLive)
        .accessibilityIdentifier("terminal.savedCommands")
        PasteButton(supportedContentTypes: [.image]) { providers in
            commands.pasteImage(from: providers)
        }
        .disabled(!isLive)
        .accessibilityIdentifier("terminal.pasteImage")
    }
}

extension View {
    /// The saved-commands sheet (§7.11), shown while `input.savedCommandSheet` is set and the app
    /// lock does not cover the screen (`covered`); `saved` are the commands it lists. `afterDismiss`
    /// runs once it closes.
    func savedCommandsPresentation(
        input: TerminalInputController, saved: [SavedCommand], covered: Bool,
        afterDismiss: @escaping @MainActor () -> Void
    ) -> some View {
        sheet(
            isPresented: Binding(
                get: { input.savedCommandSheet != nil },
                set: { if !$0 { input.closeSavedCommands() } }
            ).hidden(whileCovered: covered),
            onDismiss: afterDismiss
        ) {
            if let model = input.savedCommandSheet {
                SavedCommandSheet(commands: saved, model: model)
            }
        }
    }
}
#endif
