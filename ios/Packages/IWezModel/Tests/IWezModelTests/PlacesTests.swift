import Foundation
import Testing
@testable import IWezModel

/// §7.12 "Format".
@Suite struct PlacesListTests {
    @Test func parsesPlacesAndCreateCommandsIgnoringUnknownKeys() throws {
        let list = try PlacesList.parse(#"""
            {"version": 1, "generator": "places",
             "places": [{"workspace": "iWez", "tab": "relay", "cwd": "/home/alice/w/iWez/worktrees/relay", "extra": 3}],
             "create": [{"workspace": "iWez", "label": "New worktree", "cwd": "/home/alice/w/iWez/master",
                         "command": "git worktree add ../{name} && cd ../{name}"}]}
            """#)
        #expect(list.places == [Place(workspace: "iWez", tab: "relay", cwd: "/home/alice/w/iWez/worktrees/relay")])
        #expect(list.creators == [PlaceCreator(
            workspace: "iWez", label: "New worktree", cwd: "/home/alice/w/iWez/master", command: "git worktree add ../{name} && cd ../{name}")])
        #expect(try PlacesList.parse(#"{"version":1,"places":[]}"#) == PlacesList(places: [], creators: []))
    }

    @Test func aRepeatedWorkspaceAndTabKeepsTheFirstPlace() throws {
        let list = try PlacesList.parse(#"""
            {"version": 1, "places": [{"workspace": "w", "tab": "a", "cwd": "/1"}, {"workspace": "w", "tab": "a", "cwd": "/2"}]}
            """#)
        #expect(list.places.map(\.cwd) == ["/1"])
    }

    /// Any invalid entry rejects the whole list, and the error names it.
    @Test func rejectsInvalidOutputNamingTheProblem() {
        let cases: [(String, String)] = [
            ("", "not JSON"),
            ("[]", "the output: expected an object"),
            (#"{"places": []}"#, "version is missing"),
            (#"{"version": 2, "places": []}"#, "version 2 is not supported (want 1)"),
            (#"{"version": 1}"#, "places is missing"),
            (#"{"version": 1, "places": [{"workspace": "w", "tab": "a"}]}"#, "places[0].cwd is missing"),
            (#"{"version": 1, "places": [{"workspace": "w", "tab": "", "cwd": "/a"}]}"#, "places[0].tab is empty"),
            (#"{"version": 1, "places": [{"workspace": "w", "tab": 3, "cwd": "/a"}]}"#, "places[0].tab: expected a string"),
            (#"{"version": 1, "places": [{"workspace": "w", "tab": "a", "cwd": "a"}]}"#, "places[0].cwd is not an absolute path"),
            (#"{"version": 1, "places": [{"workspace": "w\u001b[2J", "tab": "a", "cwd": "/a"}]}"#,
             "places[0].workspace contains a control character"),
            (#"{"version": 1, "places": [], "create": [{"workspace": "w", "label": "x", "cwd": "/a"}]}"#,
             "create[0].command is missing"),
        ]
        for (output, message) in cases {
            #expect(throws: PlacesList.ParseError(description: message), "\(output)") { try PlacesList.parse(output) }
        }
    }

    @Test func enforcesTheLimits() throws {
        let place = #"{"workspace": "w", "tab": "t", "cwd": "/a"}"#
        let over = "{\"version\": 1, \"places\": [" + Array(repeating: place, count: PlacesList.maxPlaces + 1).joined(separator: ",") + "]}"
        #expect(throws: PlacesList.ParseError(description: "2001 places is over the limit of 2000")) { try PlacesList.parse(over) }
        let long = String(repeating: "x", count: PlacesList.maxStringBytes + 1)
        #expect(throws: PlacesList.ParseError(description: "places[0].tab is longer than 4096 bytes")) {
            try PlacesList.parse(#"{"version": 1, "places": [{"workspace": "w", "tab": "\#(long)", "cwd": "/a"}]}"#)
        }
    }
}

/// §7.12 "When": runs when the host goes live and when the palette finds the list stale; a failure
/// keeps the last good list.
@MainActor
@Suite struct PlacesStoreTests {
    let stores = IWezStores()
    let factory = FakeFactory()
    let actor: HostActor
    let clock = TestClock()

    final class TestClock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_000)
    }

    static func record(program: String? = "~/bin/places") -> HostRecord {
        var record = Fixture.record()
        record.placesProgram = program
        return record
    }

    init() {
        stores.sync(records: [Self.record()])
        actor = HostActor(record: Self.record(), factory: factory, stores: stores)
        stores.places.attach(actor.commands, host: Fixture.host)
    }

    var places: PlacesStore { stores.places }

    func goLive() async {
        actor.sink.yield(.state(.live(weztermVersion: "v", codec: 45, via: "devhost", transport: "streamlocal", connectMs: 1)))
        await actor.settle()
        await places.settle()
    }

    @Test func goingLiveRunsTheProgramAndKeepsItsList() async {
        await actor.start()
        factory.core.placesOutcome = .listed(output: #"{"version":1,"places":[{"workspace":"w","tab":"a","cwd":"/a"}]}"#)
        await goLive()
        #expect(factory.core.log.contains("listPlaces ~/bin/places"))
        #expect(places.places(host: Fixture.host)?.list?.places == [Place(workspace: "w", tab: "a", cwd: "/a")])
        #expect(places.places(host: Fixture.host)?.failure == nil)
    }

    @Test func aFailedRunKeepsTheLastGoodListAndSaysWhy() async {
        await actor.start()
        factory.core.placesOutcome = .listed(output: #"{"version":1,"places":[{"workspace":"w","tab":"a","cwd":"/a"}]}"#)
        await goLive()
        factory.core.placesOutcome = .failed(message: "exit status 127: not found")
        await goLive()
        #expect(places.places(host: Fixture.host)?.list?.places.count == 1)
        #expect(places.places(host: Fixture.host)?.failure == "exit status 127: not found")

        factory.core.placesOutcome = .listed(output: #"{"version":1}"#)
        await goLive()
        #expect(places.places(host: Fixture.host)?.failure == "the places program's output: places is missing")
        #expect(stores.ingest.log.contains { $0.message == "the places program's output: places is missing" })
        #expect(places.places(host: Fixture.host)?.list?.places.count == 1)
    }

    @Test func aChangedOrRemovedProgramDropsTheList() async {
        await actor.start()
        await goLive()
        #expect(places.places(host: Fixture.host)?.list != nil)
        stores.sync(records: [Self.record(program: "/usr/local/bin/other")])
        #expect(places.places(host: Fixture.host) == nil)
        await goLive()
        #expect(factory.core.log.contains("listPlaces /usr/local/bin/other"))
        stores.sync(records: [Self.record(program: nil)])
        #expect(places.places(host: Fixture.host) == nil)
    }

    @Test func thePaletteRefreshesOnlyAStaleListOfALiveHost() async {
        let store = PlacesStore(now: { [clock] in clock.now })
        store.configure(records: [Self.record()])
        store.attach(actor.commands, host: Fixture.host)
        await actor.start()
        let runs = { factory.core.log.filter { $0.hasPrefix("listPlaces") }.count }
        store.refreshStale(live: [])
        await store.settle()
        #expect(runs() == 0)

        store.refreshStale(live: [Fixture.host])
        await store.settle()
        #expect(runs() == 1)
        clock.now += PlacesStore.staleAfter - 1
        store.refreshStale(live: [Fixture.host])
        await store.settle()
        #expect(runs() == 1)
        clock.now += 2
        store.refreshStale(live: [Fixture.host])
        await store.settle()
        #expect(runs() == 2)
    }

    /// A host that goes live again while its run is in flight runs again once it ends: that run
    /// may have gone over the connection that dropped.
    @Test func goingLiveDuringARunRunsAgainAfterIt() async {
        await actor.start()
        places.hostWentLive(Fixture.host)
        places.hostWentLive(Fixture.host)
        await places.settle()
        #expect(factory.core.log.filter { $0.hasPrefix("listPlaces") }.count == 2)
    }
}

/// §7.12 "Visits".
@MainActor
@Suite struct VisitHistoryTests {
    static let other = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!

    @Test func eachShownPaneIsAVisitToItsPaneTabAndWorkspace() async {
        let stores = IWezStores()
        stores.sync(records: [Fixture.record()])
        let factory = FakeFactory()
        let actor = HostActor(record: Fixture.record(), factory: factory, stores: stores)
        await actor.start()
        actor.sink.yield(.model(generation: 1, workspaces: Fixture.workspaces))
        await actor.settle()
        await actor.show(viewer: ViewerID(), panes: [2, 3])
        await actor.settle()
        let visits = stores.visits
        let pane = { (id: UInt64) in PaneRef(host: Fixture.host, pane: id) }
        // The focused pane (the first shown) is the most recent.
        #expect(visits.panesByRecency == [pane(2), pane(3)])
        let tab = visits.stamp(.tab(host: Fixture.host, workspace: "devhost:iWez", name: "pane 2"))
        #expect(tab != nil)
        #expect(visits.stamp(.workspace(host: Fixture.host, name: "devhost:iWez")) != nil)

        actor.sink.yield(.paneGone(pane: 3))
        await actor.settle()
        #expect(visits.panesByRecency == [pane(2)])
    }

    /// Pane ids are unique only within one mux: a restart (`.marksDropped`) forgets the host's
    /// pane visits, and the first model of a run forgets those of panes it does not list. Tab and
    /// workspace visits, keyed by name, stay.
    @Test func paneVisitsDoNotOutliveTheirMux() async {
        let pane = { (id: UInt64) in PaneRef(host: Fixture.host, pane: id) }
        let visits = VisitHistory()
        visits.visit(pane(1), tab: "a", workspace: "devhost:iWez")
        visits.visit(pane(9), tab: nil, workspace: nil)
        let stores = IWezStores(visits: visits)
        stores.sync(records: [Fixture.record()])
        let actor = HostActor(record: Fixture.record(), factory: FakeFactory(), stores: stores)
        await actor.start()
        actor.sink.yield(.model(generation: 1, workspaces: Fixture.workspaces))
        await actor.settle()
        #expect(visits.panesByRecency == [pane(1)])

        actor.sink.yield(.marksDropped)
        await actor.settle()
        #expect(visits.panesByRecency.isEmpty)
        #expect(visits.stamp(.tab(host: Fixture.host, workspace: "devhost:iWez", name: "a")) != nil)
    }

    @Test func visitsSurviveARelaunchAndOnlyTheNewestAreKept() throws {
        let suite = "iwez-visits-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = VisitHistory(defaults: defaults, limit: 4)
        let pane = { (id: UInt64) in PaneRef(host: Fixture.host, pane: id) }
        history.visit(pane(1), tab: "a", workspace: "w")
        history.visit(pane(2), tab: nil, workspace: nil)
        history.visit(pane(3), tab: nil, workspace: nil)

        let relaunched = VisitHistory(defaults: defaults, limit: 4)
        #expect(relaunched.panesByRecency == [pane(3), pane(2), pane(1)])
        #expect(relaunched.stamp(.tab(host: Fixture.host, workspace: "w", name: "a")) != nil)
        // pane 1's workspace stamp is the oldest of the five and was dropped.
        #expect(relaunched.stamp(.workspace(host: Fixture.host, name: "w")) == nil)
        relaunched.visit(pane(1), tab: nil, workspace: nil)
        #expect(VisitHistory(defaults: defaults, limit: 4).panesByRecency.first == pane(1))
    }

    @Test func removedHostsLoseTheirVisits() {
        let history = VisitHistory()
        history.visit(PaneRef(host: Fixture.host, pane: 1), tab: nil, workspace: nil)
        history.visit(PaneRef(host: Self.other, pane: 1), tab: nil, workspace: nil)
        history.removeHosts(notIn: [Fixture.host])
        #expect(history.panesByRecency == [PaneRef(host: Fixture.host, pane: 1)])
    }
}
