#if canImport(UIKit)
import IWezModel
import SwiftUI

extension View {
    /// Makes the §7.10 actions available below this view: puts an `ActionController` in the
    /// environment (for `PaneActionsMenu`, `TabActionsMenu`, `WorkspaceActionsMenu`,
    /// `HostActionsMenu` and any view that calls the controller) and presents its sheets, the
    /// close and resize-to-phone (§10.6) confirmations and `.actionFailureAlert()`.
    ///
    /// Needs `HostDirectory` and `AppRouter` in the environment. When a view above already
    /// installed a controller, this one is used and nothing is presented twice: a scene's root
    /// applies `.actionSheets()` once around its navigation, and the Board and the terminal screen
    /// apply it too so they work on their own.
    func actionSheets() -> some View {
        modifier(ActionScope())
    }

    /// Shows `ActionsStore.latestFailure` (the mux's reason, or why the action could not be sent)
    /// until the user dismisses it. Included in `.actionSheets()`.
    func actionFailureAlert() -> some View {
        modifier(ActionFailureAlert())
    }
}

/// Uses the environment's controller, or owns one with its presentations.
private struct ActionScope: ViewModifier {
    @Environment(ActionController.self) private var inherited: ActionController?
    @Environment(HostDirectory.self) private var directory
    @Environment(AppRouter.self) private var router

    @ViewBuilder
    func body(content: Content) -> some View {
        if inherited != nil {
            content
        } else {
            OwnedActionScope(content: content, directory: directory, router: router)
        }
    }
}

private struct OwnedActionScope<Content: View>: View {
    let content: Content
    @State private var controller: ActionController

    init(content: Content, directory: HostDirectory, router: AppRouter) {
        self.content = content
        _controller = State(initialValue: ActionController(directory: directory, router: router))
    }

    var body: some View {
        content
            .environment(controller)
            .modifier(ActionPresentations(controller: controller))
    }
}

/// The controller's sheets, close and resize-to-phone confirmations, and the failure alert.
private struct ActionPresentations: ViewModifier {
    @Bindable var controller: ActionController
    @Environment(HostDirectory.self) private var directory
    @Environment(\.isCoveredByAppLock) private var isCovered

    func body(content: Content) -> some View {
        content
            .sheet(item: $controller.sheet.hidden(whileCovered: isCovered)) { sheet in
                Group {
                    switch sheet {
                    case let .newWorkspace(host):
                        NewWorkspaceSheet(host: host, prefix: controller.workspacePrefix(host: host))
                    case let .renameTab(tab, session):
                        RenameSheet(target: .tab(tab), session: session)
                    case let .renameWorkspace(workspace, session):
                        RenameSheet(
                            target: .workspace(workspace, prefix: controller.workspacePrefix(host: workspace.host)),
                            session: session)
                    }
                }
                .environment(directory)
                .environment(controller)
            }
            .alert(
                controller.pendingClose?.title ?? "",
                isPresented: Binding(
                    get: { controller.pendingClose != nil },
                    set: { if !$0 { controller.cancelClose() } }
                ).hidden(whileCovered: isCovered),
                presenting: controller.pendingClose
            ) { request in
                Button(request.confirmLabel, role: .destructive) { controller.confirm(request) }
                Button("Cancel", role: .cancel) { controller.cancelClose() }
            } message: { request in
                Text(verbatim: request.message)
            }
            .alert(
                controller.pendingResize?.title ?? "",
                isPresented: Binding(
                    get: { controller.pendingResize != nil },
                    set: { if !$0 { controller.cancelResize() } }
                ).hidden(whileCovered: isCovered),
                presenting: controller.pendingResize
            ) { request in
                Button(ActionText.resizeToPhoneConfirm) { controller.confirm(request) }
                Button("Cancel", role: .cancel) { controller.cancelResize() }
            } message: { request in
                Text(verbatim: request.message)
            }
            .actionFailureAlert()
    }
}

private struct ActionFailureAlert: ViewModifier {
    @Environment(HostDirectory.self) private var directory
    @Environment(\.isCoveredByAppLock) private var isCovered

    func body(content: Content) -> some View {
        let stores = directory.stores
        let failure = stores.actions.latestFailure
        content.alert(
            failure.map { ActionText.failureTitle($0.action, hostAlias: stores.hosts.status(of: $0.host)?.alias) } ?? "",
            isPresented: Binding(
                get: { stores.actions.latestFailure != nil },
                set: { if !$0 { stores.actions.dismissFailure() } }
            ).hidden(whileCovered: isCovered),
            presenting: failure
        ) { _ in
            Button("OK", role: .cancel) { stores.actions.dismissFailure() }
        } message: { failure in
            Text(verbatim: failure.message)
        }
    }
}

/// New workspace (§7.10): a name shown after the host's prefix, and a directory picked from the
/// host's open panes or typed as a path.
struct NewWorkspaceSheet: View {
    let host: UUID
    @Environment(ActionController.self) private var actions
    @Environment(HostDirectory.self) private var directory
    @Environment(\.dismiss) private var dismiss
    @State private var form: NewWorkspaceForm

    /// `prefix`: the host record's workspace prefix (§6.3).
    init(host: UUID, prefix: String?) {
        self.host = host
        _form = State(initialValue: NewWorkspaceForm(prefix: prefix))
    }

    var body: some View {
        let stores = directory.stores
        let alias = stores.hosts.status(of: host)?.alias ?? ""
        let directories = ActionPlanner.directories(hostWorkspaces: stores.model.workspaces(host: host))
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 2) {
                        if let prefix = form.shownPrefix {
                            Text(verbatim: prefix)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        TextField("Name", text: $form.name)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .onSubmit(create)
                            .accessibilityLabel(form.shownPrefix.map { "Workspace name, after the prefix \($0)" } ?? "Workspace name")
                    }
                } header: {
                    Text("Workspace")
                } footer: {
                    if let raw = form.rawName {
                        Text(verbatim: "Created as \(raw)")
                    }
                }
                Section {
                    TextField("Path on \(alias.isEmpty ? "the host" : alias)", text: $form.directory)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Directory path")
                    ForEach(directories, id: \.self) { path in
                        Button {
                            form.directory = path
                        } label: {
                            HStack {
                                Text(verbatim: path)
                                    .font(.callout.monospaced())
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                                Spacer(minLength: 8)
                                if form.trimmedDirectory == path {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.tint)
                                }
                            }
                        }
                        .accessibilityLabel(path)
                        .accessibilityAddTraits(form.trimmedDirectory == path ? .isSelected : [])
                    }
                } header: {
                    Text("Directory")
                } footer: {
                    Text(form.directoryIsInvalid
                         ? "Use an absolute path, starting with /."
                         : "Pick a directory of an open pane or type a path. Empty: the mux's default directory.")
                }
            }
            .navigationTitle(alias.isEmpty ? "New workspace" : "New workspace on \(alias)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create", action: create)
                        .disabled(!form.canCreate || !actions.isEnabled(host: host))
                }
            }
        }
    }

    private func create() {
        guard form.canCreate else { return }
        if actions.newWorkspace(host: host, name: form.name, directory: form.trimmedDirectory) {
            dismiss()
        }
    }
}

/// Rename tab or workspace (§7.10), starting from the shown name (§7.1).
struct RenameSheet: View {
    let target: RenameTarget
    /// The host's live session the sheet was opened in.
    let session: UInt64
    @Environment(ActionController.self) private var actions
    @Environment(\.dismiss) private var dismiss
    @State private var text: String

    init(target: RenameTarget, session: UInt64) {
        self.target = target
        self.session = session
        _text = State(initialValue: target.shownName)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $text)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit(save)
                } footer: {
                    if case .tab = target {
                        Text("Empty: the tab is named after its directory.")
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(!target.canSave(text) || !actions.isEnabled(host: target.host))
                }
            }
        }
    }

    private var title: String {
        switch target {
        case .tab: "Rename tab"
        case .workspace: "Rename workspace"
        }
    }

    private func save() {
        guard target.canSave(text), actions.isEnabled(host: target.host) else { return }
        switch target {
        case let .tab(tab): actions.renameTab(tab, to: text, askedIn: session)
        case let .workspace(workspace, _): actions.renameWorkspace(workspace, to: text, askedIn: session)
        }
        dismiss()
    }
}
#endif
