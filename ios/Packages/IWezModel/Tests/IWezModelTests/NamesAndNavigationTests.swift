import Foundation
import Testing
@testable import IWezModel

@Suite struct NamesTests {
    @Test func workspacePrefixIsStrippedOnlyFromPrefixedNames() {
        #expect(Names.workspaceName("devhost:iWez", prefix: "devhost:") == "iWez")
        #expect(Names.workspaceName("default", prefix: "devhost:") == "default")
        #expect(Names.workspaceName("devhost", prefix: "devhost:") == "devhost")
        #expect(Names.workspaceName("mac:iWez", prefix: "devhost:") == "mac:iWez")
        #expect(Names.workspaceName("devhost:", prefix: "devhost:") == "devhost:")
        #expect(Names.workspaceName("devhost:iWez", prefix: nil) == "devhost:iWez")
        #expect(Names.workspaceName("devhost:iWez", prefix: "") == "devhost:iWez")
    }

    @Test func titledTabShowsItsTitle() {
        #expect(Names.tabName(title: "relay", activePaneCwd: "/home/alice/master", activePaneTitle: "zsh") == "relay")
    }

    @Test func untitledTabShowsLastFolderOfActivePaneCwd() {
        let cases: [(String, String)] = [
            ("file://devhost/home/alice/src/iWez/worktrees/relay", "relay"),
            ("file:///Users/alice/src/iWez/master", "master"),
            ("file://devhost/home/alice/src/iWez/master/", "master"),
            ("/home/alice/src/iWez/worktrees/relay", "relay"),
            ("file:///tmp/with%20space", "with space"),
        ]
        for (cwd, expected) in cases {
            #expect(Names.tabName(title: "", activePaneCwd: cwd, activePaneTitle: "zsh") == expected, "\(cwd)")
        }
    }

    @Test func untitledTabWithoutFolderShowsPaneTitle() {
        #expect(Names.tabName(title: "", activePaneCwd: nil, activePaneTitle: "π ⠹ Fix codec gate") == "π ⠹ Fix codec gate")
        #expect(Names.tabName(title: "", activePaneCwd: "/", activePaneTitle: "htop") == "htop")
        #expect(Names.tabName(title: "", activePaneCwd: "file://devhost/", activePaneTitle: "htop") == "htop")
        #expect(Names.tabName(title: "", activePaneCwd: "", activePaneTitle: "htop") == "htop")
    }

    @Test func untitledTabUsesTheActivePaneNotTheFirst() {
        let tab = Fixture.tab(1, [
            Fixture.pane(1, cwd: "/w/first", left: 0),
            Fixture.pane(2, cwd: "/w/active", left: 100, active: true),
        ])
        let shown = Names.shownTab(host: Fixture.host, tab: tab, titles: [:])
        #expect(shown.name == "active")
    }

    @Test func workspaceOrderIsDefaultFirstThenAlphabeticalByShownName() {
        let raw = ["devhost:zeta", "devhost:Alpha", "default", "beta", "devhost:iWez", "devhost:item10", "devhost:item9"]
        let shown = Names.shownWorkspaces(
            host: Fixture.host, workspaces: raw.map { MuxWorkspace(name: $0, tabs: []) }, prefix: "devhost:"
        )
        #expect(shown.map(\.name) == ["default", "Alpha", "beta", "item9", "item10", "iWez", "zeta"])
    }

    @Test func tabsKeepDesktopOrderAndPanesRunTopToBottomThenLeftToRight() {
        let tab = Fixture.tab(1, [
            Fixture.pane(1, left: 150, top: 0),
            Fixture.pane(2, left: 0, top: 30),
            Fixture.pane(3, left: 0, top: 0),
            Fixture.pane(4, left: 150, top: 30),
        ])
        let workspace = MuxWorkspace(name: "w", tabs: [Fixture.tab(9, []), tab, Fixture.tab(2, [])])
        let shown = Names.shownWorkspaces(host: Fixture.host, workspaces: [workspace], prefix: nil)[0]
        #expect(shown.tabs.map(\.tabID) == [9, 1, 2])
        #expect(shown.tabs[1].panes.map(\.ref.pane) == [3, 1, 2, 4])
    }

    @Test func paneTitlesAreVerbatimWithLiveOverlay() {
        let workspace = MuxWorkspace(name: "w", tabs: [Fixture.tab(1, [Fixture.pane(1, title: "π ⠹ Fix flaky test…", active: true), Fixture.pane(2, top: 5)])])
        let shown = Names.shownWorkspaces(host: Fixture.host, workspaces: [workspace], prefix: nil, titles: [2: "✳ Claude Code"])[0]
        #expect(shown.tabs[0].panes.map(\.title) == ["π ⠹ Fix flaky test…", "✳ Claude Code"])
        #expect(shown.tabs[0].panes[0].ref == PaneRef(host: Fixture.host, pane: 1))
    }
}

@Suite struct NavigationTests {
    let workspace = Names.shownWorkspaces(host: Fixture.host, workspaces: Fixture.workspaces, prefix: "devhost:")
        .first { $0.name == "iWez" }!

    func ref(_ pane: UInt64) -> PaneRef { PaneRef(host: Fixture.host, pane: pane) }

    @Test func sequenceIsTabMajor() {
        #expect(PaneSequence(workspace: workspace).panes.map(\.pane) == [1, 2, 3, 4])
    }

    @Test func stepsReportTabBoundaries() {
        let sequence = PaneSequence(workspace: workspace)
        #expect(sequence.step(from: ref(1), .next) == PageStep(pane: ref(2), crossesTabBoundary: true))
        #expect(sequence.step(from: ref(2), .next) == PageStep(pane: ref(3), crossesTabBoundary: false))
        #expect(sequence.step(from: ref(3), .next) == PageStep(pane: ref(4), crossesTabBoundary: true))
        #expect(sequence.step(from: ref(3), .previous) == PageStep(pane: ref(2), crossesTabBoundary: false))
        #expect(sequence.step(from: ref(4), .next) == nil)
        #expect(sequence.step(from: ref(1), .previous) == nil)
        #expect(sequence.step(from: ref(99), .next) == nil)
    }

    @Test func neighboursAreThePlusMinusOnePanes() {
        let sequence = PaneSequence(workspace: workspace)
        #expect(sequence.neighbours(of: ref(1)) == [ref(2)])
        #expect(sequence.neighbours(of: ref(2)) == [ref(1), ref(3)])
        #expect(sequence.neighbours(of: ref(4)) == [ref(3)])
        #expect(sequence.firstPane(ofTabOffset: 1, from: ref(1)) == ref(2))
        #expect(sequence.firstPane(ofTabOffset: -1, from: ref(4)) == ref(2))
        #expect(sequence.firstPane(ofTabOffset: 1, from: ref(4)) == nil)
    }

    @Test func workspaceSequenceRunsAcrossHostsInBoardOrder() {
        let other = UUID()
        let first = Names.shownWorkspaces(host: Fixture.host, workspaces: Fixture.workspaces, prefix: "devhost:")
        let second = Names.shownWorkspaces(host: other, workspaces: [MuxWorkspace(name: "mac", tabs: [])], prefix: nil)
        let sequence = WorkspaceSequence(hosts: [first, second])
        let defaultWS = WorkspaceRef(host: Fixture.host, rawName: "default")
        let iwez = WorkspaceRef(host: Fixture.host, rawName: "devhost:iWez")
        let mac = WorkspaceRef(host: other, rawName: "mac")
        #expect(sequence.workspaces == [defaultWS, iwez, mac])
        #expect(sequence.step(from: iwez, .next) == mac)
        #expect(sequence.step(from: iwez, .previous) == defaultWS)
        #expect(sequence.step(from: mac, .next) == nil)
    }
}

@Suite struct SubscriptionPolicyTests {
    let sequence: [UInt64] = [1, 2, 3, 4]

    func desired(_ viewers: SubscriptionPolicy.Viewer...) -> [(pane: UInt64, params: SubscriptionParams)] {
        SubscriptionPolicy.desired(viewers: viewers) { sequence.contains($0) ? sequence : [] }
    }

    @Test func viewedAtTenHertzNeighboursAtTwo() {
        let wanted = desired(.init(panes: [2]))
        #expect(wanted.map(\.pane) == [2, 1, 3])
        #expect(wanted.map(\.params) == [.viewed, .neighbour, .neighbour])
        #expect(wanted[0].params == SubscriptionParams(lod: .full, maxHz: 10))
        #expect(wanted[1].params == SubscriptionParams(lod: .full, maxHz: 2))
        #expect(desired().isEmpty)
        #expect(desired(.init(panes: [9])).map(\.pane) == [9])
    }

    @Test func theHighestRateAnyViewerWantsWins() {
        let wanted = desired(.init(panes: [1]), .init(panes: [2]), .init(panes: [], thumbnails: [1, 4, 9]))
        #expect(wanted.map(\.pane) == [1, 2, 3, 4, 9])
        #expect(wanted.map(\.params) == [.viewed, .viewed, .neighbour, .thumbnail, .thumbnail])
        #expect(SubscriptionParams(lod: .thumb, maxHz: 10).merged(with: .neighbour) == .viewed)
    }
}
