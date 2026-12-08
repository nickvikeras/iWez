#if canImport(UIKit)
import IWezInput
import SwiftUI

/// The saved commands' Settings section (§7.11): one row per command (tap to edit, drag to
/// reorder, swipe to delete) and "Add command". None are set by default. The editor is pushed on
/// the Settings navigation stack.
struct SavedCommandsSettingsSection: View {
    @Bindable var input: InputSettings

    var body: some View {
        Section {
            ForEach(input.savedCommands) { command in
                NavigationLink {
                    editor(for: command, isNew: false)
                } label: {
                    SavedCommandRow(command: command)
                }
            }
            .onMove { source, destination in
                input.savedCommands.move(fromOffsets: source, toOffset: destination)
            }
            .onDelete { offsets in
                input.savedCommands.remove(atOffsets: offsets)
            }
            NavigationLink {
                editor(for: SavedCommand(name: "", template: ""), isNew: true)
            } label: {
                Label("Add command", systemImage: "plus")
            }
        } header: {
            Text("Saved commands")
        } footer: {
            Text(verbatim: "Text sent to the pane you are viewing as a paste followed by Return. Each {placeholder} (letters, digits and _) is asked for when you send it; any other brace text, such as ${HOME}, is sent as written, and {{name}} types {name}. For example git switch -c {branch}.")
        }
    }

    private func editor(for command: SavedCommand, isNew: Bool) -> SavedCommandEditor {
        SavedCommandEditor(
            command: command,
            isNew: isNew,
            onSave: { saved in
                if let index = input.savedCommands.firstIndex(where: { $0.id == saved.id }) {
                    input.savedCommands[index] = saved
                } else {
                    input.savedCommands.append(saved)
                }
            },
            onDelete: { id in input.savedCommands.removeAll { $0.id == id } }
        )
    }
}

/// One command: its name (or template), then its template.
private struct SavedCommandRow: View {
    let command: SavedCommand

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: command.name.isEmpty ? command.template : command.name)
                .lineLimit(1)
            Text(verbatim: command.template)
                .font(.footnote.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(command.name.isEmpty ? command.template : command.name)
        .accessibilityValue(command.template)
        .accessibilityHint("Edits the command")
    }
}

/// Adds or edits one saved command (§7.11): its name and template, with the placeholders the app
/// will ask for, parsed as you type. Save stays off while the template is blank; Back discards the
/// changes.
struct SavedCommandEditor: View {
    @State var command: SavedCommand
    let isNew: Bool
    let onSave: @MainActor (SavedCommand) -> Void
    let onDelete: @MainActor (UUID) -> Void
    @Environment(\.dismiss) private var dismiss

    init(
        command: SavedCommand,
        isNew: Bool,
        onSave: @escaping @MainActor (SavedCommand) -> Void,
        onDelete: @escaping @MainActor (UUID) -> Void
    ) {
        _command = State(initialValue: command)
        self.isNew = isNew
        self.onSave = onSave
        self.onDelete = onDelete
    }

    var body: some View {
        let placeholders = SavedCommandTemplate(command.template).placeholders
        let isBlank = command.template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        Form {
            Section("Name") {
                TextField("Name", text: $command.name, prompt: Text("Switch branch"))
            }
            Section {
                TextField("Template", text: $command.template, prompt: Text(verbatim: "git switch -c {branch}"), axis: .vertical)
                    .font(.body.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("Template")
            } footer: {
                Text(verbatim: "Sent as typed, then Return. {name} asks for a value (letters, digits and _); other braces, such as ${HOME}, are sent as written; {{name}} types {name}.")
            }
            Section("Asks for") {
                if placeholders.isEmpty {
                    Text("Nothing: it sends at once.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(placeholders, id: \.self) { name in
                        Text(verbatim: name)
                            .font(.body.monospaced())
                    }
                }
            }
            if !isNew {
                Section {
                    Button("Delete command", role: .destructive) {
                        onDelete(command.id)
                        dismiss()
                    }
                }
            }
        }
        .navigationTitle(isNew ? "Add command" : "Edit command")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    onSave(command)
                    dismiss()
                }
                .disabled(isBlank)
            }
        }
    }
}
#endif
