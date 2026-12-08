#if canImport(UIKit)
import IWezModel
import SwiftUI

/// The home screen (§7.2 item 1, §7.9): `iWez  ⌕  ⚙︎`, then one section per host with its chip,
/// its workspaces, their tabs, each pane's title verbatim, and activity marks. `+` on a host opens
/// the new-workspace sheet and `+` on a workspace sends a new tab; hosts, workspaces, tabs and
/// panes have their §7.10 action menus as context menus.
struct BoardView: View {
    @Environment(HostDirectory.self) private var directory
    @Environment(AppRouter.self) private var router

    var body: some View {
        let order = directory.stores.hosts.order
        List {
            ForEach(order, id: \.self) { host in
                HostSectionView(host: host)
            }
        }
        .overlay {
            if order.isEmpty {
                ContentUnavailableView {
                    Label("No hosts", systemImage: "server.rack")
                } description: {
                    Text("Add a host to see its workspaces, tabs and panes.")
                } actions: {
                    Button("Add host") { router.push(.hostSetup(nil)) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .navigationTitle("iWez")
        // The debug skip marker sits under the Board's title, where it covers nothing.
        .navigationSubtitle(directory.launchOptions.skipAppLock ? "app lock skipped (debug)" : "")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    router.isPaletteShown = true
                } label: {
                    Label("Jump", systemImage: "magnifyingglass")
                }
                Button {
                    router.push(.settings)
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
            }
        }
        .actionSheets()
    }
}

/// One host: header with alias, chip, marks and stale label; host-key prompts; a reconnect row for
/// a failed connection; workspaces and tabs.
struct HostSectionView: View {
    let host: UUID
    @Environment(HostDirectory.self) private var directory
    @Environment(AppRouter.self) private var router

    var body: some View {
        let stores = directory.stores
        let status = stores.hosts.status(of: host)
        Section {
            // These rows do not depend on the time, so no minute timeline here.
            let chip = stores.hosts.chip(for: host)
            if HostPromptRows.isNeeded(for: chip) {
                HostPromptRows(chip: chip)
            }
            if BoardText.offersReconnect(chip), directory.actor(for: host) != nil {
                Button("Reconnect now") {
                    Task { await directory.reconnect(host: host) }
                }
            }
            if status?.isSetUp == false {
                Button("Set up \(status?.alias ?? "this host")") { router.push(.hostSetup(host)) }
            }
            ForEach(stores.model.workspaces(host: host)) { workspace in
                WorkspaceRow(workspace: workspace)
                ForEach(workspace.tabs) { tab in
                    TabRowView(tab: tab)
                }
            }
        } header: {
            HostHeader(host: host, alias: status?.alias ?? "")
        }
    }
}

/// `alias  ● live  marks`, then `stale · 3 m (was ● live)` while a snapshot is shown; refreshed
/// each minute; with a new-workspace `+` (§7.10) and a host setup button.
struct HostHeader: View {
    let host: UUID
    let alias: String
    @Environment(HostDirectory.self) private var directory
    @Environment(AppRouter.self) private var router
    @Environment(ActionController.self) private var actions

    var body: some View {
        let stores = directory.stores
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            TimelineView(.everyMinute) { context in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: alias)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        HostChipView(chip: stores.hosts.chip(for: host, now: context.date))
                    }
                    if let stale = stores.model.staleLabel(host: host, now: context.date) {
                        Text(verbatim: BoardText.staleText(stale, restoredSummary: stores.hosts.status(of: host)?.restoredSummary))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
            // The host-level roll-up (§7.8), folded over the workspaces in Board order so the
            // notification it carries is the first one shown in the rows below.
            MarksView(
                marks: stores.model.workspaces(host: host).reduce(ActivityMarks.none) {
                    $0.merged(with: stores.activity.marks(for: $1))
                },
                showsNotificationText: false
            )
            Button {
                actions.requestNewWorkspace(host: host)
            } label: {
                Image(systemName: "plus")
            }
            .disabled(!actions.isEnabled(host: host))
            .accessibilityLabel(alias.isEmpty ? "New workspace" : "New workspace on \(alias)")
            Button {
                router.push(.hostSetup(host))
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .accessibilityLabel("Host setup for \(alias)")
        }
        .textCase(nil)
        .contextMenu {
            HostActionsMenu(host: host)
        }
    }
}

/// The chip text from `HostChip.label`, colored by state, read without its symbol.
struct HostChipView: View {
    let chip: HostChip

    var body: some View {
        Text(verbatim: chip.label)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .lineLimit(2)
            .accessibilityLabel(BoardText.chipAccessibilityLabel(chip))
    }

    private var color: Color {
        switch chip {
        case .live: .green
        case .connecting: .orange
        case .notSetUp, .disconnected: .secondary
        case .offline, .authFailed: .orange
        case .codecMismatch, .hostKeyUnknown, .hostKeyMismatch: .red
        }
    }
}

/// A workspace's shown name with the roll-up of its marks, and `+` for a new tab from the
/// workspace's most recently viewed pane (§7.10). Its context menu has the workspace actions and,
/// where the device has windows, "Open in New Window" (§7.7).
struct WorkspaceRow: View {
    let workspace: ShownWorkspace
    @Environment(HostDirectory.self) private var directory
    @Environment(ActionController.self) private var actions

    var body: some View {
        HStack {
            HStack {
                Text(verbatim: workspace.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 8)
                MarksView(marks: directory.stores.activity.marks(for: workspace), showsNotificationText: false)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            Button {
                actions.newTab(in: workspace, from: actions.recentPane(in: workspace))
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.borderless)
            .disabled(!actions.isEnabled(host: workspace.host) || workspace.tabs.isEmpty)
            .accessibilityLabel("New tab in \(workspace.name)")
        }
        .contextMenu {
            WorkspaceActionsMenu(workspace: workspace)
            OpenInNewWindowButton(request: WorkspaceWindowRequest(workspace))
        }
    }
}
#endif
