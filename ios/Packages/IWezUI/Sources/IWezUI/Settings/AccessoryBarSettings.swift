#if canImport(UIKit)
import IWezInput
import SwiftUI

/// The accessory bar's Settings sections (§7.5 milestone M2 customization; `ux.md` §3): the fixed
/// keys and the scrolling keys, each in order (drag to reorder, swipe or Edit to remove), with a
/// swipe-up alternate per sending key, moves between the two groups, a menu of catalogue keys to
/// add, and Restore defaults.
struct AccessoryBarSettingsSections: View {
    @Bindable var input: InputSettings

    var body: some View {
        section(.fixed)
        section(.scrollable)
    }

    private func section(_ group: AccessoryBarGroup) -> some View {
        Section {
            let items = input.accessoryBar[group]
            ForEach(Array(items.enumerated()), id: \.element.key) { index, item in
                AccessoryBarSettingsRow(item: item) { alternate in
                    input.accessoryBar.setAlternate(alternate, for: item.key)
                }
                .swipeActions(edge: .leading) {
                    Button(Self.moveTitle(to: group.other)) { input.accessoryBar.move(item.key, to: group.other) }
                        .tint(.indigo)
                }
                .swipeActions(edge: .trailing) {
                    Button("Remove", role: .destructive) { input.accessoryBar.remove(item.key) }
                }
                .accessibilityAction(named: "Move left") { move(in: group, from: index, by: -1) }
                .accessibilityAction(named: "Move right") { move(in: group, from: index, by: 1) }
                .accessibilityAction(named: Text(verbatim: Self.moveTitle(to: group.other))) {
                    input.accessoryBar.move(item.key, to: group.other)
                }
                .accessibilityAction(named: "Remove") { input.accessoryBar.remove(item.key) }
            }
            .onMove { source, destination in
                input.accessoryBar[group].move(fromOffsets: source, toOffset: destination)
            }
            .onDelete { offsets in
                input.accessoryBar[group].remove(atOffsets: offsets)
            }
            let addable = input.accessoryBar.addableKeys
            Menu {
                ForEach(addable) { key in
                    Button {
                        input.accessoryBar.add(key, to: group)
                    } label: {
                        Text(verbatim: "\(key.label)  \(key.accessibilityLabel)")
                    }
                    .accessibilityLabel(key.accessibilityLabel)
                }
            } label: {
                Label("Add key", systemImage: "plus")
            }
            .disabled(addable.isEmpty)
            if group == .scrollable {
                Button("Restore defaults") { input.resetAccessoryBar() }
                    .disabled(input.accessoryBar == .default)
            }
        } header: {
            Text(group == .fixed ? "Accessory bar: fixed keys" : "Accessory bar: scrolling keys")
        } footer: {
            if group == .fixed {
                Text("Keys that share the bar's width. Drag to reorder, swipe left to remove, swipe right to move to the scrolling keys.")
            } else {
                Text("Keys that scroll beside the fixed keys. A key's swipe-up alternate is sent by swiping up on it. ✥ sends arrows: drag for repeats (farther is faster), swipe for one. Restore defaults brings back the standard bar and alternates.")
            }
        }
    }

    private static func moveTitle(to group: AccessoryBarGroup) -> String {
        group == .fixed ? "Move to fixed" : "Move to scrolling"
    }

    private func move(in group: AccessoryBarGroup, from index: Int, by offset: Int) {
        let target = index + offset
        guard input.accessoryBar[group].indices.contains(target) else { return }
        input.accessoryBar[group].swapAt(index, target)
    }
}

extension AccessoryBarGroup {
    /// The group a key moves to from this one.
    var other: AccessoryBarGroup {
        switch self {
        case .fixed: .scrollable
        case .scrollable: .fixed
        }
    }
}

/// One configured key: its key cap, its spoken name, and for a key that sends input a menu for
/// its swipe-up alternate.
private struct AccessoryBarSettingsRow: View {
    let item: AccessoryBarItem
    let onAlternate: @MainActor (AccessoryBarKey?) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(verbatim: item.key.label)
                .font(.callout.monospaced())
                .frame(minWidth: 44, minHeight: 28)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                .accessibilityHidden(true)
            Text(verbatim: item.key.accessibilityLabel)
            Spacer()
            if item.key.sendsInput {
                Menu {
                    Button("None") { onAlternate(nil) }
                    ForEach(AccessoryBarKey.allCases.filter { $0.sendsInput && $0 != item.key }) { key in
                        Button {
                            onAlternate(key)
                        } label: {
                            Text(verbatim: "\(key.label)  \(key.accessibilityLabel)")
                        }
                        .accessibilityLabel(key.accessibilityLabel)
                    }
                } label: {
                    Text(verbatim: item.alternate.map { "↑ \($0.label)" } ?? "↑ none")
                        .font(.footnote.monospaced())
                        .foregroundStyle(item.alternate == nil ? .secondary : .primary)
                }
                .accessibilityLabel("Swipe-up alternate")
                .accessibilityValue(item.alternate?.accessibilityLabel ?? "None")
            }
        }
    }
}
#endif
