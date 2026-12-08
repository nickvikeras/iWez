import Foundation
import IWezModel
import Testing
@testable import IWezUI

@Suite struct FuzzyMatcherTests {
    @Test func matchesOnlySubsequencesIgnoringCase() {
        #expect(FuzzyMatcher.score("fcg", in: "Fix codec gate") != nil)
        #expect(FuzzyMatcher.score("FIX", in: "fix codec gate") != nil)
        #expect(FuzzyMatcher.score("gcf", in: "Fix codec gate") == nil)
        #expect(FuzzyMatcher.score("relayz", in: "relay") == nil)
        #expect(FuzzyMatcher.score("", in: "anything") == 0)
        #expect(FuzzyMatcher.score("  ", in: "anything") == 0)
    }

    @Test func spacesInTheQueryAreIgnored() {
        #expect(FuzzyMatcher.score("dev iwez", in: "devhost iWez › master") != nil)
    }

    @Test func wordStartsBeatMidWordMatches() throws {
        let starts = try #require(FuzzyMatcher.score("cg", in: "codec gate"))
        let middle = try #require(FuzzyMatcher.score("cg", in: "xcxg"))
        #expect(starts > middle)
    }

    @Test func consecutiveMatchesBeatScatteredOnes() throws {
        let run = try #require(FuzzyMatcher.score("rel", in: "a relay"))
        let scattered = try #require(FuzzyMatcher.score("rel", in: "a rxexl"))
        #expect(run > scattered)
    }

    @Test func prefixBeatsTheSameWordLater() throws {
        let prefix = try #require(FuzzyMatcher.score("master", in: "master"))
        let later = try #require(FuzzyMatcher.score("master", in: "old master"))
        #expect(prefix > later)
    }

    @Test func anEarlierStrayLetterDoesNotLowerTheBestAlignment() throws {
        // A greedy match would take the `g` of "big"; the best alignment uses "gate" only.
        let withStray = try #require(FuzzyMatcher.score("gate", in: "big gate"))
        let withoutStray = try #require(FuzzyMatcher.score("gate", in: "bxx gate"))
        #expect(withStray == withoutStray)
    }

    @Test func camelCaseHumpsAreWordStarts() throws {
        let hump = try #require(FuzzyMatcher.score("pr", in: "paneRow"))
        let inner = try #require(FuzzyMatcher.score("pr", in: "paperwork"))
        #expect(hump > inner)
    }
}

@Suite struct PaletteIndexTests {
    static let devhost = UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!
    static let mac = UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!

    static func pane(_ id: UInt64, _ title: String, left: UInt16 = 0) -> MuxPane {
        MuxPane(paneID: id, title: title, cwd: nil, cols: 80, rows: 24, left: left, top: 0, isActive: left == 0, isZoomed: false)
    }

    static var hosts: [PaletteIndex.Host] {
        let devhost = Names.shownWorkspaces(host: Self.devhost, workspaces: [
            MuxWorkspace(name: "devhost:iWez", tabs: [
                MuxTab(tabID: 1, windowID: 1, title: "master", panes: [pane(1, "π ⠹ Fix codec gate")]),
                MuxTab(tabID: 2, windowID: 1, title: "relay", panes: [pane(2, "vim", left: 0), pane(3, "cargo test", left: 81)]),
            ]),
            MuxWorkspace(name: "empty", tabs: []),
        ], prefix: "devhost:")
        let mac = Names.shownWorkspaces(host: Self.mac, workspaces: [
            MuxWorkspace(name: "default", tabs: [
                MuxTab(tabID: 7, windowID: 2, title: "htop", panes: [pane(9, "htop")]),
            ]),
        ], prefix: nil)
        return [
            PaletteIndex.Host(id: Self.devhost, alias: "devhost", workspaces: devhost),
            PaletteIndex.Host(id: Self.mac, alias: "mac", workspaces: mac),
        ]
    }

    @Test func entriesCoverEveryWorkspaceTabAndPaneInBoardOrder() {
        let entries = PaletteIndex.entries(hosts: Self.hosts)
        #expect(entries.map(\.kind) == [.workspace, .tab, .pane, .tab, .pane, .pane, .workspace, .tab, .pane])
        #expect(entries.map(\.path) == [
            "iWez",
            "iWez › master",
            "iWez › master · π ⠹ Fix codec gate",
            "iWez › relay",
            "iWez › relay · vim",
            "iWez › relay · cargo test",
            "default",
            "default › htop",
            "default › htop · htop",
        ])
        #expect(Set(entries.map(\.id)).count == entries.count)
    }

    @Test func workspacesAndTabsOpenTheirMostRecentlyVisitedPaneElseTheirFirst() {
        let entries = PaletteIndex.entries(hosts: Self.hosts)
        let relay = entries.first { $0.kind == .tab && $0.tab == "relay" }
        #expect(relay?.target == .pane(PaneRef(host: Self.devhost, pane: 2)))
        let iwez = entries.first { $0.kind == .workspace && $0.workspace == "iWez" }
        #expect(iwez?.target == .pane(PaneRef(host: Self.devhost, pane: 1)))

        let visited = PaletteIndex.entries(hosts: Self.hosts, stamp: { $0 == .pane(PaneRef(host: Self.devhost, pane: 3)) ? 7 : nil })
        #expect(visited.first { $0.kind == .tab && $0.tab == "relay" }?.target == .pane(PaneRef(host: Self.devhost, pane: 3)))
        #expect(visited.first { $0.kind == .workspace && $0.workspace == "iWez" }?.target == .pane(PaneRef(host: Self.devhost, pane: 3)))
    }

    @Test func emptyQueryKeepsDisplayOrder() {
        let entries = PaletteIndex.entries(hosts: Self.hosts)
        #expect(PaletteIndex.search("", in: entries) == entries)
    }

    @Test func ownNameMatchesRankFirst() {
        let entries = PaletteIndex.entries(hosts: Self.hosts)
        let results = PaletteIndex.search("relay", in: entries)
        #expect(results.first?.kind == .tab)
        #expect(results.first?.tab == "relay")
        #expect(results.count == 3)  // the tab and, through their path, its two panes
    }

    @Test func queriesCanSpanHostAndWorkspace() {
        let entries = PaletteIndex.entries(hosts: Self.hosts)
        let results = PaletteIndex.search("mac htop", in: entries)
        #expect(!results.isEmpty)
        #expect(results.allSatisfy { $0.host == Self.mac })
        #expect(PaletteIndex.search("zzz", in: entries).isEmpty)
    }

    @Test func paneTitlesAreSearchedVerbatim() {
        let entries = PaletteIndex.entries(hosts: Self.hosts)
        let results = PaletteIndex.search("codec", in: entries)
        #expect(results.first?.target == .pane(PaneRef(host: Self.devhost, pane: 1)))
        #expect(results.first?.kind == .pane)
    }

    /// §7.12 "Order": most recently visited first, never visited in display order, and the
    /// displayed pane, its tab and its workspace last.
    @Test func theMostRecentlyVisitedComeFirstAndWhatIsDisplayedLast() {
        let stamps: [VisitHistory.Key: UInt64] = [
            .pane(PaneRef(host: Self.mac, pane: 9)): 3,
            .pane(PaneRef(host: Self.devhost, pane: 3)): 6,
            .tab(host: Self.mac, workspace: "default", name: "htop"): 2,
            .workspace(host: Self.mac, name: "default"): 1,
        ]
        let entries = PaletteIndex.entries(
            hosts: Self.hosts, displayed: PaneRef(host: Self.devhost, pane: 1), stamp: { stamps[$0] })
        #expect(entries.filter { $0.kind == .pane }.map(\.path) == [
            "iWez › relay · cargo test", "default › htop · htop", "iWez › relay · vim", "iWez › master · π ⠹ Fix codec gate",
        ])
        #expect(entries.filter { $0.kind == .tab }.map(\.path) == ["default › htop", "iWez › relay", "iWez › master"])
        #expect(entries.filter { $0.kind == .workspace }.map(\.path) == ["default", "iWez"])
        // Typing ranks by score; equal scores keep that order: the pane titled htop (visit 3)
        // before the tab named htop (visit 2).
        #expect(PaletteIndex.search("htop", in: entries).map(\.kind) == [.pane, .tab])
    }

    /// Workspace `devhost:iWez`: tab 1 titled `master`, tab 2 untitled at `…/worktrees/relay`.
    static var placesHost: PaletteIndex.Host {
        let relay = MuxPane(
            paneID: 2, title: "zsh", cwd: "file://devhost/home/alice/src/iWez/worktrees/relay/", cols: 80, rows: 24,
            left: 0, top: 0, isActive: true, isZoomed: false)
        let workspaces = Names.shownWorkspaces(host: Self.devhost, workspaces: [
            MuxWorkspace(name: "devhost:iWez", tabs: [
                MuxTab(tabID: 1, windowID: 1, title: "master", panes: [pane(1, "π idle")]),
                MuxTab(tabID: 2, windowID: 1, title: "", panes: [relay]),
            ]),
        ], prefix: "devhost:")
        let places = PlacesList(
            places: [
                Place(workspace: "iWez", tab: "master", cwd: "/home/alice/src/iWez/master"),
                Place(workspace: "iWez", tab: "relay", cwd: "/home/alice/src/iWez/worktrees/relay"),
                Place(workspace: "iWez", tab: "icloud", cwd: "/home/alice/src/iWez/worktrees/icloud"),
                Place(workspace: "api", tab: "master", cwd: "/home/alice/src/api/master"),
                Place(workspace: "api", tab: "fix", cwd: "/home/alice/src/api/worktrees/fix"),
            ],
            creators: [
                PlaceCreator(workspace: "iWez", label: "New worktree", cwd: "/home/alice/src/iWez/master", command: "git worktree add ../{name} && cd ../{name}"),
            ])
        return PaletteIndex.Host(id: Self.devhost, alias: "devhost", workspaces: workspaces, prefix: "devhost:", places: places)
    }

    /// §7.12 "Matching" and "Rows": a place matches the tab titled with its tab, else an untitled
    /// tab at its directory; the rest are `○` rows, after the live tabs; a workspace with places
    /// but no window is one `□` row that opens its first place; create commands are New rows.
    @Test func placesWithoutATabAreRowsAfterTheLiveOnes() {
        let host = Self.placesHost
        let entries = PaletteIndex.entries(hosts: [host])
        #expect(entries.filter { $0.kind == .tab }.map(\.path) == [
            "iWez › master", "iWez › relay", "iWez › icloud", "api › master", "api › fix",
        ])
        #expect(entries.filter { $0.kind == .tab }.map(\.isOpen) == [true, true, false, false, false])
        #expect(entries.filter { $0.kind == .workspace }.map(\.path) == ["iWez", "api"])
        let api = entries.first { $0.kind == .workspace && $0.workspace == "api" }
        #expect(api?.target == .place(host: Self.devhost, host.places!.places[3]))
        #expect(entries.filter { $0.kind == .create }.map(\.path) == ["New worktree · iWez"])
        #expect(Set(entries.map(\.id)).count == entries.count)
    }

    @Test func aVisitedPlaceRanksAboveLiveTabsNeverVisited() {
        let entries = PaletteIndex.entries(hosts: [Self.placesHost], stamp: {
            $0 == .tab(host: Self.devhost, workspace: "devhost:api", name: "fix") ? 4 : nil
        })
        #expect(entries.first { $0.kind == .tab }?.path == "api › fix")
    }

    /// A tab matches one place only.
    @Test func aTabMatchesAtMostOnePlace() {
        let workspaces = Names.shownWorkspaces(host: Self.devhost, workspaces: [
            MuxWorkspace(name: "w", tabs: [MuxTab(tabID: 1, windowID: 1, title: "a", panes: [Self.pane(1, "x")])]),
        ], prefix: nil)
        let twice = Place(workspace: "w", tab: "a", cwd: "/a")
        let first = PaletteIndex.matchingTab(for: twice, rawWorkspace: "w", in: workspaces, taken: [])
        #expect(first?.tabID == 1)
        #expect(PaletteIndex.matchingTab(for: twice, rawWorkspace: "w", in: workspaces, taken: [1]) == nil)
    }

    @Test func returnOpensTheFirstRowOfTheFirstSection() {
        let entries = PaletteIndex.entries(hosts: [Self.placesHost])
        let results = PaletteIndex.search("master", in: entries)
        #expect(PaletteIndex.firstRow(of: results)?.kind == .pane)
        #expect(PaletteIndex.firstRow(of: PaletteIndex.search("new worktree", in: entries))?.kind == .create)
    }
}
