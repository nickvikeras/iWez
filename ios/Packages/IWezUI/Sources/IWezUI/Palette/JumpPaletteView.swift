#if canImport(UIKit)
import IWezInput
import IWezModel
import SwiftUI

/// The jump palette (§7.2 item 3, §7.12): one fuzzy search field over workspaces, tabs and panes
/// across every host, the places of hosts with a places program, and their create commands; most
/// recently viewed first. Selecting a pane, tab or workspace row opens its pane; a place with no
/// tab or a create command is an action (`ActionController.openPlace`, `.create`). Return opens
/// the first row. Opening the palette fetches stale places lists again.
struct JumpPaletteView: View {
    @Environment(HostDirectory.self) private var directory
    @Environment(AppRouter.self) private var router
    @Environment(ActionController.self) private var actions: ActionController?
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var creating: CreateRequest?
    @FocusState private var searchFocused: Bool

    var body: some View {
        let stores = directory.stores
        let entries = PaletteIndex.entries(
            hosts: hosts, displayed: router.displayedPane, stamp: { stores.visits.stamp($0) })
        let results = PaletteIndex.search(query, in: entries)
        NavigationStack {
            List {
                ForEach(PaletteEntry.Kind.allCases, id: \.self) { kind in
                    let rows = results.filter { $0.kind == kind }
                    if !rows.isEmpty {
                        Section(title(kind)) {
                            ForEach(rows) { entry in
                                Button {
                                    select(entry)
                                } label: {
                                    PaletteRow(entry: entry)
                                }
                                .foregroundStyle(.primary)
                                .disabled(!isEnabled(entry))
                            }
                        }
                    }
                }
                let failures = placesFailures
                if !failures.isEmpty {
                    Section("Places") {
                        ForEach(failures, id: \.host) { failure in
                            Text(verbatim: "\(failure.alias): \(failure.message)")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .overlay {
                if results.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Workspaces, tabs, panes")
            .searchFocused($searchFocused)
            .onSubmit(of: .search) {
                if let first = PaletteIndex.firstRow(of: results), isEnabled(first) { select(first) }
            }
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .navigationTitle("Jump")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(item: $creating) { request in
                PlaceCreateForm(request: request) { values in
                    actions?.create(request.creator, values: values, host: request.host)
                    router.isPaletteShown = false
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // iOS 27 shows this as a "Close" button on iPhone; UI tests find it by id.
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("palette.cancel")
                }
            }
            .onAppear {
                searchFocused = true
                stores.places.refreshStale(live: Set(stores.hosts.order.filter { stores.hosts.isLive($0) }))
            }
        }
    }

    private var hosts: [PaletteIndex.Host] {
        let stores = directory.stores
        return stores.hosts.order.map { id in
            PaletteIndex.Host(
                id: id,
                alias: stores.hosts.status(of: id)?.alias ?? "",
                workspaces: stores.model.workspaces(host: id),
                prefix: directory.records.record(id: id)?.workspacePrefix,
                places: stores.places.places(host: id)?.list
            )
        }
    }

    /// Hosts whose last places run failed, in Board order.
    private var placesFailures: [(host: UUID, alias: String, message: String)] {
        let stores = directory.stores
        return stores.hosts.order.compactMap { id in
            guard let message = stores.places.places(host: id)?.failure else { return nil }
            return (id, stores.hosts.status(of: id)?.alias ?? "", message)
        }
    }

    /// Pane rows always; place and create rows only while their host is live.
    private func isEnabled(_ entry: PaletteEntry) -> Bool {
        entry.isOpen || (actions?.isEnabled(host: entry.host) ?? false)
    }

    private func select(_ entry: PaletteEntry) {
        switch entry.target {
        case let .pane(pane):
            router.open(pane: pane)
            directory.stores.alerts.dismissAll(for: pane)
        case let .place(host, place):
            actions?.openPlace(place, host: host)
            router.isPaletteShown = false
        case let .create(host, creator):
            if SavedCommandTemplate(creator.command).placeholders.isEmpty {
                actions?.create(creator, values: [:], host: host)
                router.isPaletteShown = false
            } else {
                creating = CreateRequest(host: host, creator: creator)
            }
        }
    }

    private func title(_ kind: PaletteEntry.Kind) -> LocalizedStringKey {
        switch kind {
        case .pane: "Panes"
        case .tab: "Tabs"
        case .workspace: "Workspaces"
        case .create: "New"
        }
    }
}

/// A create command waiting for its placeholders' values.
struct CreateRequest: Hashable, Identifiable {
    let host: UUID
    let creator: PlaceCreator

    var id: Self { self }
}

/// `host   workspace › tab · pane   marks`; a place with no tab says so, and a create command
/// shows `+ label · workspace`.
struct PaletteRow: View {
    let entry: PaletteEntry
    @Environment(HostDirectory.self) private var directory

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: entry.hostAlias)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if entry.kind == .create {
                Image(systemName: "plus")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(verbatim: entry.path)
                .lineLimit(1)
            Spacer(minLength: 4)
            if let note {
                Text(verbatim: note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                MarksView(marks: marks, showsNotificationText: false)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// "no tab" or "not open" for a place's row, nil otherwise.
    private var note: String? {
        guard case .place = entry.target else { return nil }
        return entry.kind == .workspace ? "not open" : "no tab"
    }

    private var marks: ActivityMarks {
        guard case let .pane(pane) = entry.target else { return .none }
        let activity = directory.stores.activity
        switch entry.kind {
        case .pane:
            return activity.marks(for: pane)
        case .tab:
            return directory.stores.model.location(of: pane).map { activity.marks(for: $0.tab) } ?? .none
        case .workspace:
            return directory.stores.model.location(of: pane).map { activity.marks(for: $0.workspace) } ?? .none
        case .create:
            return .none
        }
    }
}

/// Asks for a create command's placeholders (§7.12, §7.11 template rules: one field per
/// placeholder, in order of first appearance; empty values allowed), shows the exact text, and
/// runs it. Run is off while the host is not live.
private struct PlaceCreateForm: View {
    let request: CreateRequest
    /// Runs the command with the values typed.
    let run: ([String: String]) -> Void
    @Environment(ActionController.self) private var actions: ActionController?
    @State private var values: [String: String] = [:]
    @FocusState private var focused: String?

    var body: some View {
        let template = SavedCommandTemplate(request.creator.command)
        let text = template.render(values: values)
        let isLive = actions?.isEnabled(host: request.host) ?? false
        Form {
            Section {
                ForEach(template.placeholders, id: \.self) { name in
                    TextField(name, text: Binding(get: { values[name] ?? "" }, set: { values[name] = $0 }))
                        .focused($focused, equals: name)
                        .onSubmit { if isLive { run(values) } }
                }
            } footer: {
                Text(verbatim: "In a new tab of \(request.creator.workspace) at \(request.creator.cwd).")
            }
            Section("Runs") {
                Text(verbatim: text)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
            }
            if !isLive {
                Section {
                    Text("The host is not connected.").foregroundStyle(.secondary)
                }
            }
        }
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .navigationTitle(request.creator.label)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Run") { run(values) }
                    .disabled(!isLive)
            }
        }
        .onAppear { focused = template.placeholders.first }
    }
}
#endif
