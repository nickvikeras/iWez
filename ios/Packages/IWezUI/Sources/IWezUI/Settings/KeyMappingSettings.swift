#if canImport(UIKit)
import IWezInput
import IWezModel
import SwiftUI

/// The custom key mappings' Settings section (§6.6): one row per mapping (tap to edit, swipe to
/// delete) and "Add mapping". None are set by default.
struct KeyMappingsSettingsSection: View {
    let input: InputSettings
    /// Opens the editor on a draft.
    let onEdit: @MainActor (KeyMappingDraft) -> Void

    var body: some View {
        Section {
            ForEach(input.keyMappings) { mapping in
                Button {
                    onEdit(KeyMappingDraft(editing: mapping))
                } label: {
                    KeyMappingRow(mapping: mapping)
                }
                .tint(.primary)
            }
            .onDelete { offsets in
                input.keyMappings.remove(atOffsets: offsets)
            }
            Button {
                onEdit(KeyMappingDraft())
            } label: {
                Label("Add mapping", systemImage: "plus")
            }
        } header: {
            Text("Key mappings")
        } footer: {
            Text(verbatim: #"A mapped key chord is sent as raw bytes (WriteToPane) instead of as a key, from the hardware keyboard, the soft keyboard, the accessory bar and the key row. For example Shift+Return → \x1b\r, or Option+← / Option+→ → \eb / \ef. None are set by default."#)
        }
    }
}

/// One mapping: its label (or chord), then the chord and the bytes in `ByteNotation`.
private struct KeyMappingRow: View {
    let mapping: KeyMapping

    var body: some View {
        let chord = KeyChordText.symbols(mapping.chord)
        let bytes = ByteNotation.format(mapping.bytes)
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: mapping.label.isEmpty ? chord : mapping.label)
            Text(verbatim: "\(chord) → \(bytes)")
                .font(.footnote.monospaced())
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(mapping.label.isEmpty ? KeyChordText.spoken(mapping.chord) : mapping.label)
        .accessibilityValue("\(KeyChordText.spoken(mapping.chord)) sends \(bytes)")
        .accessibilityHint("Edits the mapping")
    }
}

/// Adds or edits one custom key mapping (§6.6): the key and modifiers, the bytes in
/// `ByteNotation` with a hex preview, and a label. Save stays off while the draft has problems.
struct KeyMappingEditor: View {
    @State var draft: KeyMappingDraft
    /// The saved mappings, used to reject a chord that is already mapped.
    let mappings: [KeyMapping]
    let onSave: @MainActor (KeyMapping) -> Void
    let onDelete: @MainActor (UUID) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let problems = draft.problems(among: mappings)
        Form {
            Section {
                Picker("Key", selection: $draft.key) {
                    ForEach(KeyChoice.allCases) { choice in
                        Text(verbatim: choice.title).tag(choice)
                    }
                }
                switch draft.key {
                case .character:
                    TextField("Character", text: $draft.character)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                case .function:
                    Picker("Number", selection: $draft.functionNumber) {
                        ForEach(Array(KeyChoice.functionNumbers), id: \.self) { number in
                            Text(verbatim: "F\(number)").tag(number)
                        }
                    }
                default:
                    EmptyView()
                }
                Toggle("Control ⌃", isOn: $draft[modifier: .control])
                Toggle("Option (Alt) ⌥", isOn: $draft[modifier: .option])
                Toggle("Shift ⇧", isOn: $draft[modifier: .shift])
                Toggle("Command ⌘", isOn: $draft[modifier: .command])
            } header: {
                Text("Key chord")
            } footer: {
                if let chord = draft.chord {
                    Text(verbatim: "Matches \(KeyChordText.symbols(chord)), as the keyboard sends it.")
                        .accessibilityLabel("Matches \(KeyChordText.spoken(chord))")
                }
                if let hint = draft.hint {
                    Text(verbatim: hint)
                }
                problemText(problems.first { $0 == .characterNotOneScalar || isChordTaken($0) })
            }
            Section {
                TextField("Bytes", text: $draft.bytesText, prompt: Text(verbatim: #"\x1b\r"#))
                    .font(.body.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                if let bytes = draft.bytes {
                    LabeledContent("Hex") {
                        Text(verbatim: KeyChordText.hex(bytes))
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                    }
                }
            } header: {
                Text("Bytes")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: #"Sent with WriteToPane. Text is sent as UTF-8; \x1b (two hex digits), \e, \r, \n, \t and \\ are escapes. ESC b is \eb."#)
                    problemText(problems.first { $0 == .bytesEmpty || $0 == .bytesInvalid })
                }
            }
            Section("Label") {
                TextField("Label", text: $draft.label, prompt: Text(verbatim: draft.chord.map(KeyChordText.symbols) ?? ""))
            }
            if !draft.isNew {
                Section {
                    Button("Delete mapping", role: .destructive) {
                        onDelete(draft.id)
                        dismiss()
                    }
                }
            }
        }
        .navigationTitle(draft.isNew ? "Add mapping" : "Edit mapping")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    guard let mapping = draft.mapping(among: mappings) else { return }
                    onSave(mapping)
                    dismiss()
                }
                .disabled(!problems.isEmpty)
            }
        }
    }

    @ViewBuilder
    private func problemText(_ problem: KeyMappingDraft.Problem?) -> some View {
        // An untouched new draft has no bytes yet; that is not shown as an error.
        if let problem, !(problem == .bytesEmpty && draft.isNew) {
            Text(verbatim: problem.message)
                .foregroundStyle(.red)
        }
    }

    private func isChordTaken(_ problem: KeyMappingDraft.Problem) -> Bool {
        if case .chordTaken = problem { true } else { false }
    }
}
#endif
