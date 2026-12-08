#if canImport(UIKit)
import IWezModel
import IWezRender
import SwiftUI
import UIKit

/// The workspace overview (DESIGN §10.5): a grid of
/// the workspace's tabs in the desktop's order (§7.1), one card per tab. Each card shows the tab's
/// name and marks roll-up (§7.8) and draws the tab's split layout from its panes' geometry, each
/// pane as a live block-mode mini-render (§6.5)
/// with its title and marks; the screen's pane is highlighted. A tap on a pane opens it on the
/// screen, locally only (never `SetFocusedPane`), and closes the overview. The header picks
/// another workspace of the host, and a horizontal swipe over the grid pages through them.
///
/// Accessibility identifiers: `overview` (the grid), `overview.workspacePicker`, `overview.done`,
/// `overview.tab.<tab id>` (a card) and `overview.pane.<pane id>` (a pane of a card).
struct WorkspaceOverview: View {
    let model: WorkspaceOverviewModel

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            grid
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .principal) { workspacePicker }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                            .keyboardShortcut(.cancelAction)
                            .accessibilityIdentifier("overview.done")
                    }
                }
        }
        .onAppear { model.appear() }
        .onDisappear { model.disappear() }
        .onChange(of: model.shownWorkspace?.panes.map(\.ref) ?? []) { model.modelChanged() }
        .onChange(of: model.hostActorID) { model.hostActorChanged() }
    }

    @ViewBuilder
    private var grid: some View {
        if let workspace = model.shownWorkspace, !workspace.tabs.isEmpty {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 280, maximum: 480), spacing: 16)], spacing: 16) {
                    ForEach(workspace.tabs) { tab in
                        OverviewTabCard(tab: tab, model: model, onOpen: open)
                    }
                }
                .padding(16)
            }
            // The overview covers the terminal screen and its key row, so its swipe gates nothing.
            .gesture(PagingSwipeGesture(onPage: { model.switchWorkspace($0) }, onActiveChange: { _ in }))
            .accessibilityIdentifier("overview")
        } else {
            ContentUnavailableView("No tabs", systemImage: "rectangle.split.2x1")
                .accessibilityIdentifier("overview")
        }
    }

    /// `host · workspace` with a menu of the host's workspaces (§7.1 order).
    private var workspacePicker: some View {
        let name = model.shownWorkspace?.name ?? ""
        return Menu {
            Picker("Workspace", selection: Binding(get: { model.workspace }, set: { model.select($0) })) {
                ForEach(model.workspaces) { workspace in
                    Text(verbatim: workspace.name)
                        .tag(WorkspaceRef(host: workspace.host, rawName: workspace.rawName))
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: model.hostAlias.isEmpty ? name : "\(model.hostAlias) · \(name)")
                    .font(.headline)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption)
            }
            .foregroundStyle(.primary)
        }
        .accessibilityLabel("Workspace \(name)")
        .accessibilityIdentifier("overview.workspacePicker")
        .accessibilityAction(named: "Next workspace") { _ = model.switchWorkspace(.next) }
        .accessibilityAction(named: "Previous workspace") { _ = model.switchWorkspace(.previous) }
    }

    private func open(_ pane: PaneRef) {
        model.open(pane)
        dismiss()
    }
}

/// One tab of the overview: its name and marks, then its split layout of live mini-renders.
private struct OverviewTabCard: View {
    let tab: ShownTab
    let model: WorkspaceOverviewModel
    let onOpen: @MainActor (PaneRef) -> Void

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let holdsCurrent = tab.panes.contains { $0.ref == model.current }
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(verbatim: tab.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                MarksView(marks: model.marks(for: tab), showsNotificationText: false)
            }
            .accessibilityElement(children: .combine)
            GeometryReader { geometry in
                let cells = WorkspaceOverviewLayout.cells(for: tab, in: geometry.size, scale: displayScale)
                ZStack(alignment: .topLeading) {
                    ForEach(cells, id: \.pane) { cell in
                        if let pane = tab.panes.first(where: { $0.ref == cell.pane }) {
                            OverviewPaneCell(
                                pane: pane, tabName: tab.name, cell: cell, feed: model.feed(for: pane.ref),
                                marks: model.marks(for: pane.ref), isCurrent: pane.ref == model.current,
                                onOpen: onOpen)
                                .frame(width: cell.frame.width, height: cell.frame.height)
                                .position(x: cell.frame.midX, y: cell.frame.midY)
                        }
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            }
            .aspectRatio(WorkspaceOverviewLayout.aspectRatio(of: tab), contentMode: .fit)
        }
        .padding(10)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            if holdsCurrent {
                RoundedRectangle(cornerRadius: 12).strokeBorder(.tint, lineWidth: 2)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("overview.tab.\(tab.tabID)")
    }
}

/// One pane of a card: its mini-render with the title and marks over it; a tap opens it.
private struct OverviewPaneCell: View {
    let pane: ShownPane
    let tabName: String
    let cell: WorkspaceOverviewLayout.PaneCell
    let feed: TerminalPaneFeed
    let marks: ActivityMarks
    let isCurrent: Bool
    let onOpen: @MainActor (PaneRef) -> Void

    var body: some View {
        Button {
            onOpen(pane.ref)
        } label: {
            ZStack(alignment: .bottomLeading) {
                OverviewThumbnail(feed: feed, fontSize: cell.fontSize)
                HStack(spacing: 4) {
                    Text(verbatim: pane.title)
                        .font(.caption2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    MarksView(marks: marks, showsNotificationText: false)
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
                .padding(3)
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay {
                if isCurrent {
                    RoundedRectangle(cornerRadius: 4).strokeBorder(.tint, lineWidth: 2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(WorkspaceOverviewLayout.paneLabel(tab: tabName, pane: pane.title, marks: marks))
        .accessibilityHint("Opens the pane")
        .accessibilityAction { onOpen(pane.ref) }
        .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("overview.pane.\(pane.ref.pane)")
    }
}

/// A pane's live block-mode mini-render: a `TerminalSurfaceView` hosting a
/// `MetalAtlasRenderer(detail: .blocks)` fed by the pane's shared feed.
private struct OverviewThumbnail: UIViewRepresentable {
    let feed: TerminalPaneFeed
    let fontSize: CGFloat

    func makeUIView(context: Context) -> OverviewThumbnailView {
        OverviewThumbnailView()
    }

    func updateUIView(_ view: OverviewThumbnailView, context: Context) {
        view.show(feed: feed, fontSize: fontSize)
    }

    static func dismantleUIView(_ view: OverviewThumbnailView, coordinator: ()) {
        view.detach()
    }
}

@MainActor
private final class OverviewThumbnailView: UIView {
    private let surface = TerminalSurfaceView(renderer: MetalAtlasRenderer(detail: .blocks))
    private var feed: TerminalPaneFeed?

    init() {
        super.init(frame: .zero)
        clipsToBounds = true
        isUserInteractionEnabled = false
        addSubview(surface)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(feed newFeed: TerminalPaneFeed, fontSize: CGFloat) {
        if abs(surface.renderer.fontSize - fontSize) > 0.001 {
            surface.setFontSize(fontSize)
            setNeedsLayout()
        }
        guard newFeed !== feed else { return }
        let id = ObjectIdentifier(self)
        feed?.stopObserving(id)
        feed = newFeed
        newFeed.observe(id, TerminalPaneFeed.Observer(
            rows: { [weak self] store, changes in self?.showRows(store, changes) },
            palette: { [weak self] palette in self?.setPalette(palette) }))
        surface.renderer.setPalette(newFeed.palette)
        var everything = PaneRowStore.Changes()
        everything.epochChanged = true
        showRows(newFeed.store, everything)
    }

    func detach() {
        feed?.stopObserving(ObjectIdentifier(self))
        feed = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let content = surface.renderer.contentSize
        surface.frame = CGRect(
            x: 0, y: 0, width: min(content.width, bounds.width), height: min(content.height, bounds.height))
    }

    private func showRows(_ store: PaneRowStore, _ changes: PaneRowStore.Changes) {
        let before = surface.renderer.contentSize
        surface.update(store: store, changes: changes)
        if changes.modesChanged || changes.epochChanged { updateBackground() }
        if surface.renderer.contentSize != before { setNeedsLayout() }
    }

    private func setPalette(_ palette: TerminalPalette) {
        surface.renderer.setPalette(palette)
        updateBackground()
    }

    private func updateBackground() {
        let rgb = surface.renderer.palette.defaultBackground(modeBits: surface.renderer.store.modeBits)
        backgroundColor = UIColor(cgColor: TerminalPalette.cgColor(rgb))
    }
}

extension View {
    /// Presents the workspace overview (§10.5) as a full-screen cover while `isPresented`.
    func workspaceOverview(
        _ model: WorkspaceOverviewModel, isPresented: Binding<Bool>, onDismiss: @escaping () -> Void
    ) -> some View {
        fullScreenCover(isPresented: isPresented, onDismiss: onDismiss) {
            WorkspaceOverview(model: model)
        }
    }
}

/// Opens the workspace overview of the terminal screen on display (the Cmd+Shift+\ menu command,
/// §7.6, §10.5). The screen publishes it with `.focusedSceneValue(\.workspaceOverview, …)`.
struct WorkspaceOverviewOpener {
    let open: @MainActor () -> Void
}

struct WorkspaceOverviewOpenerKey: FocusedValueKey {
    typealias Value = WorkspaceOverviewOpener
}

extension FocusedValues {
    /// The focused scene's terminal screen's overview, if a terminal screen is on display.
    var workspaceOverview: WorkspaceOverviewOpener? {
        get { self[WorkspaceOverviewOpenerKey.self] }
        set { self[WorkspaceOverviewOpenerKey.self] = newValue }
    }
}
#endif
