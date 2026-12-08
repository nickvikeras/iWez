#if canImport(UIKit)
import IWezInput
import SwiftUI

/// Runs a saved command (§7.11): pick one from the list; a command with placeholders then asks
/// for each (one field per placeholder, in order of first appearance) and shows the exact text,
/// and Send sends it. A command with no placeholders sends at once from the list. Empty values
/// are allowed. The app never interprets the text: `model` sends it to the pane the sheet opened
/// for as a paste followed by Enter. Send is off while the host is not live, and a Send that
/// sends nothing keeps the sheet and its values and says why; the sheet closes once a command
/// went out.
struct SavedCommandSheet: View {
    private let commands: [SavedCommand]
    @Bindable private var model: SavedCommandSheetModel
    @Environment(\.dismiss) private var dismiss

    /// - Parameters:
    ///   - commands: The saved commands, in the order Settings keeps them.
    ///   - model: The sheet's state and its Send.
    init(commands: [SavedCommand], model: SavedCommandSheetModel) {
        self.commands = commands
        self.model = model
    }

    var body: some View {
        let unavailable = model.unavailableReason
        NavigationStack {
            List {
                Section {
                    if commands.isEmpty {
                        Text("No saved commands. Add them in Settings.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(commands) { command in
                        Button {
                            model.pick(command)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: command.name.isEmpty ? command.template : command.name)
                                    .lineLimit(1)
                                Text(verbatim: command.template)
                                    .font(.footnote.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .tint(.primary)
                        .disabled(unavailable != nil)
                        .accessibilityHint(
                            SavedCommandTemplate(command.template).placeholders.isEmpty
                                ? "Sends the command"
                                : "Asks for its values"
                        )
                    }
                } footer: {
                    if let unavailable {
                        Text(verbatim: unavailable)
                    }
                }
            }
            .navigationTitle("Saved commands")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(item: $model.picked) { command in
                SavedCommandValuesForm(command: command, model: model)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// One field per placeholder, a preview of the exact text, why the last Send sent nothing, and
/// Send.
private struct SavedCommandValuesForm: View {
    let command: SavedCommand
    @Bindable var model: SavedCommandSheetModel
    @FocusState private var focused: String?

    var body: some View {
        let placeholders = SavedCommandTemplate(command.template).placeholders
        let text = model.text
        let problem = model.failure ?? model.unavailableReason
        Form {
            if !placeholders.isEmpty {
                Section("Values") {
                    ForEach(Array(placeholders.enumerated()), id: \.element) { index, name in
                        TextField(
                            text: Binding(get: { model.values[name] ?? "" }, set: { model.values[name] = $0 }),
                            prompt: Text(verbatim: name)
                        ) {
                            Text(verbatim: name)
                        }
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focused, equals: name)
                        .submitLabel(index == placeholders.count - 1 ? .send : .next)
                        .onSubmit {
                            if index + 1 < placeholders.count {
                                focused = placeholders[index + 1]
                            } else {
                                model.send()
                            }
                        }
                    }
                }
            }
            Section {
                Text(verbatim: text ?? "")
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .accessibilityLabel("Text to send")
                    .accessibilityValue(text ?? "")
                Text("Then Return.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Sends")
            } footer: {
                if let problem {
                    Text(verbatim: problem)
                        .foregroundStyle(model.failure == nil ? Color.secondary : Color.red)
                        .accessibilityIdentifier("savedCommands.problem")
                }
            }
        }
        .navigationTitle(command.name.isEmpty ? "Saved command" : command.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Send") { model.send() }
                    .disabled(text == nil || model.unavailableReason != nil)
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .onAppear { focused = placeholders.first }
    }
}
#endif
