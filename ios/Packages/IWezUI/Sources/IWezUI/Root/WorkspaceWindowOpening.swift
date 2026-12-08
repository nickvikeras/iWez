import IWezModel

/// How far a workspace window (DESIGN §7.7, `IWezRootView.window`) is in opening its first pane.
///
/// The window opens on the pane asked for or restored once the model has it, else on its
/// workspace's entry pane once the model has the workspace. The window is usable while it waits
/// (Board, palette): the user's own navigation settles it where the user went, and it never opens
/// over the palette.
enum WorkspaceWindowOpening: Equatable {
    /// The scene has not appeared yet.
    case waiting
    /// Waiting for the model: the pane asked for or restored, if any.
    case opening(PaneRef?)
    /// The pane is open, or the user went elsewhere first; the window navigates freely from here.
    case done

    /// The scene appeared, asked or restored to show `start`.
    mutating func sceneAppeared(start: PaneRef?) {
        guard self == .waiting else { return }
        self = .opening(start)
    }

    /// The window's navigation stack became `path`. A route pushed while the window waits (a
    /// Board row, the palette, "Open in New Window" finding this window) settles it.
    mutating func pathChanged(_ path: [Route]) {
        guard case .opening = self, !path.isEmpty else { return }
        self = .done
    }

    /// The pane to open now, or nil: the window is not waiting, the palette is up, or the model
    /// has neither the start pane (`isInModel`) nor the workspace's `entryPane` yet.
    func paneToOpen(
        isPaletteShown: Bool, isInModel: (PaneRef) -> Bool, entryPane: () -> PaneRef?
    ) -> PaneRef? {
        guard case let .opening(start) = self, !isPaletteShown else { return nil }
        if let start, isInModel(start) { return start }
        return entryPane()
    }
}
