import IWezInput

/// Key row edits in Settings (§7.5).
enum KeyRowEditing {
    /// The catalogue keys not yet in `keys`, in catalogue order: what "Add key" offers.
    static func addableKeys(to keys: [KeyRowKey]) -> [KeyRowKey] {
        KeyRowKey.allCases.filter { !keys.contains($0) }
    }

    /// What the visibility picker shows for `visibility`.
    static func title(of visibility: KeyRowVisibility) -> String {
        switch visibility {
        case .everyPane: "On every pane"
        case .whileTyping: "Only while typing"
        }
    }
}

#if canImport(UIKit)
import SwiftUI

/// The key row's Settings section (§6.6, §7.5): when the row shows, its keys in order (drag to
/// reorder, swipe or Edit to remove), a menu of catalogue keys to add, and Restore defaults.
struct KeyRowSettingsSection: View {
    @Bindable var input: InputSettings

    var body: some View {
        Section {
            Picker("Show", selection: $input.keyRow.visibility) {
                ForEach(KeyRowVisibility.allCases, id: \.self) { visibility in
                    Text(verbatim: KeyRowEditing.title(of: visibility)).tag(visibility)
                }
            }
            ForEach(Array(input.keyRow.keys.enumerated()), id: \.element) { index, key in
                KeyRowSettingsRow(key: key)
                    .accessibilityAction(named: "Move left") { move(from: index, by: -1) }
                    .accessibilityAction(named: "Move right") { move(from: index, by: 1) }
                    .accessibilityAction(named: "Remove") { input.keyRow.keys.remove(at: index) }
            }
            .onMove { source, destination in
                input.keyRow.keys.move(fromOffsets: source, toOffset: destination)
            }
            .onDelete { offsets in
                input.keyRow.keys.remove(atOffsets: offsets)
            }
            let addable = KeyRowEditing.addableKeys(to: input.keyRow.keys)
            Menu {
                ForEach(addable) { key in
                    Button {
                        input.keyRow.keys.append(key)
                    } label: {
                        Text(verbatim: "\(key.label)  \(key.accessibilityLabel)")
                    }
                    .accessibilityLabel(key.accessibilityLabel)
                }
            } label: {
                Label("Add key", systemImage: "plus")
            }
            .disabled(addable.isEmpty)
            Button("Restore defaults") { input.resetKeyRow() }
                .disabled(input.keyRow == .default)
        } header: {
            Text("Key row")
        } footer: {
            Text("Keys above the bottom bar; a tap sends one key. Drag to reorder, swipe to remove. Restore defaults brings back 1 2 3 ⏎ esc ⇧tab ✎ on every pane.")
        }
    }

    private func move(from index: Int, by offset: Int) {
        let target = index + offset
        guard input.keyRow.keys.indices.contains(target) else { return }
        input.keyRow.keys.swapAt(index, target)
    }
}

/// One configured key: its key cap and its spoken name.
private struct KeyRowSettingsRow: View {
    let key: KeyRowKey

    var body: some View {
        HStack(spacing: 12) {
            Text(verbatim: key.label)
                .font(.callout.monospaced())
                .frame(minWidth: 44, minHeight: 28)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            Text(verbatim: key.accessibilityLabel)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(key.accessibilityLabel)
    }
}
#endif
