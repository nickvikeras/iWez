import Foundation
import IWezModel
import Testing
@testable import IWezUI

/// A workspace window opening its first pane (DESIGN §7.7) while the model loads, and the user's
/// own navigation meanwhile.
@Suite struct WorkspaceWindowOpeningTests {
    private static let host = UUID(uuidString: "00000000-0000-0000-0000-0000000000E7")!
    private static let restored = PaneRef(host: host, pane: 4)
    private static let entry = PaneRef(host: host, pane: 1)
    private static let chosen = PaneRef(host: host, pane: 9)

    /// What the window opens with the model holding `panes` (the workspace loaded when it holds
    /// the entry pane).
    private func paneToOpen(
        _ opening: WorkspaceWindowOpening, model panes: Set<PaneRef>, isPaletteShown: Bool = false
    ) -> PaneRef? {
        opening.paneToOpen(
            isPaletteShown: isPaletteShown, isInModel: { panes.contains($0) },
            entryPane: { panes.contains(Self.entry) ? Self.entry : nil })
    }

    @Test func theWindowOpensTheRestoredPaneOrElseTheEntryPaneOnceTheModelHasIt() {
        var opening = WorkspaceWindowOpening.waiting
        #expect(paneToOpen(opening, model: [Self.restored, Self.entry]) == nil)
        opening.sceneAppeared(start: Self.restored)
        #expect(paneToOpen(opening, model: []) == nil)
        #expect(paneToOpen(opening, model: [Self.restored, Self.entry]) == Self.restored)
        // The restored pane closed while the app was away.
        #expect(paneToOpen(opening, model: [Self.entry]) == Self.entry)
    }

    /// The user opened a pane from the Board before the workspace loaded: the late workspace
    /// leaves the window where the user went.
    @Test func theUsersOwnNavigationWhileWaitingSettlesTheWindow() {
        var opening = WorkspaceWindowOpening.waiting
        opening.sceneAppeared(start: Self.restored)
        opening.pathChanged([])
        #expect(paneToOpen(opening, model: [Self.restored]) == Self.restored)

        opening.pathChanged([.terminal(Self.chosen)])
        #expect(opening == .done)
        #expect(paneToOpen(opening, model: [Self.restored, Self.entry, Self.chosen]) == nil)
        // Back on the Board, the window still stays where the user put it.
        opening.pathChanged([])
        #expect(paneToOpen(opening, model: [Self.restored, Self.entry, Self.chosen]) == nil)
    }

    /// The window never opens over the palette; it opens once the palette closes unused.
    @Test func thePaletteHoldsTheOpeningBack() {
        var opening = WorkspaceWindowOpening.waiting
        opening.sceneAppeared(start: nil)
        #expect(paneToOpen(opening, model: [Self.entry], isPaletteShown: true) == nil)
        #expect(paneToOpen(opening, model: [Self.entry], isPaletteShown: false) == Self.entry)
    }
}
