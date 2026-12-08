import Foundation
import IWezModel
import Testing
@testable import IWezUI

@MainActor
@Suite struct LaunchScreenRoutingTests {
    @Test func eachScreenOpensAboveTheBoard() {
        let host = UUID()
        #expect(AppRouter(launchScreen: nil, firstHost: host).path.isEmpty)
        #expect(AppRouter(launchScreen: .settings, firstHost: host).path == [.settings])
        #expect(AppRouter(launchScreen: .debug, firstHost: host).path == [.settings, .debug])
        #expect(AppRouter(launchScreen: .hostSetup, firstHost: host).path == [.hostSetup(host)])
        #expect(AppRouter(launchScreen: .hostSetup, firstHost: nil).path == [.hostSetup(nil)])
        let palette = AppRouter(launchScreen: .palette, firstHost: host)
        #expect(palette.isPaletteShown && palette.path.isEmpty)
    }

    /// The split layout shows Settings, Debug and host setup in the sidebar, which a portrait
    /// iPad window hides by default: a launch on one of them shows it.
    @Test func aSidebarScreenStartsWithTheSidebarShown() {
        let host = UUID()
        for screen in [LaunchScreen.settings, .debug, .hostSetup] {
            #expect(AppRouter(launchScreen: screen, firstHost: host).columnVisibility == .all)
        }
        #expect(AppRouter(launchScreen: nil, firstHost: host).columnVisibility == .automatic)
        #expect(AppRouter(launchScreen: .palette, firstHost: host).columnVisibility == .automatic)
    }
}

@Suite struct BoardTextTests {
    @Test func splitBadgeOnlyForSplitTabs() {
        #expect(BoardText.splitBadge(paneCount: 1) == nil)
        #expect(BoardText.splitBadge(paneCount: 2) == "⊞2")
    }

    @Test func trustQuestionNamesTheOfferingEndpoint() {
        #expect(BoardText.trustQuestion(offered: "SHA256:abc", host: "devhost.example.ts.net", port: 22)
            == "Trust SHA256:abc offered by devhost.example.ts.net:22?")
        #expect(BoardText.trustQuestion(offered: "SHA256:abc", host: "fe80::1", port: 2222)
            == "Trust SHA256:abc offered by [fe80::1]:2222?")
    }

    @Test func marksReadInOrderAndNothingWhenClear() {
        let marks = ActivityMarks(bell: true, notification: "build done", progress: .percent(42), newOutput: true)
        #expect(BoardText.marksAccessibilityLabel(marks) == "bell, notification: build done, progress 42 percent, new output")
        #expect(BoardText.marksAccessibilityLabel(.none) == nil)
        #expect(BoardText.marksAccessibilityLabel(ActivityMarks(bell: false, notification: nil, progress: .error(0), newOutput: false)) == "progress error")
    }

    @Test func progressTextShowsNumbersOnly() {
        #expect(BoardText.progressText(.percent(7)) == "7%")
        #expect(BoardText.progressText(.error(30)) == "error 30%")
        #expect(BoardText.progressText(.error(0)) == "error")
        #expect(BoardText.progressText(.indeterminate) == nil)
        #expect(BoardText.progressText(.none) == nil)
    }

    @Test func chipLabelsReadWithoutSymbols() {
        #expect(BoardText.chipAccessibilityLabel(.offline(minutes: 12, reason: "Tailscale not connected"))
            == "offline for 12 minutes, Tailscale not connected")
        #expect(BoardText.chipAccessibilityLabel(.offline(minutes: 1, reason: "eof")) == "offline for 1 minute, eof")
        #expect(BoardText.chipAccessibilityLabel(.codecMismatch(server: 46, client: 45))
            == "codec mismatch: host speaks 46, iWez speaks 45")
    }
}

@Suite struct HostDraftTests {
    static let record = HostRecord(
        alias: "devhost", sshHost: "devhost.example.ts.net", lanHost: "192.168.1.5", port: 2222, user: "alice",
        pinnedHostKey: "SHA256:old", socketPath: "/run/user/1000/wezterm/sock", execWeztermPath: "/usr/bin/wezterm",
        workspacePrefix: "devhost:", uploadDirectory: "~/Pictures/iwez"
    )

    @Test func roundTripsARecordKeepingIdAndStoredPin() {
        let draft = HostDraft(record: Self.record)
        let saved = draft.record(id: Self.record.id, pinnedHostKey: "SHA256:stored")
        var expected = Self.record
        expected.pinnedHostKey = "SHA256:stored"
        #expect(saved == expected)
    }

    @Test func emptyOptionalFieldsBecomeNilAndTextIsTrimmed() {
        var draft = HostDraft()
        draft.alias = "  mac "
        draft.sshHost = " mac.example.ts.net"
        draft.lanHost = "   "
        draft.user = "alice"
        draft.socketPath = "/tmp/sock"
        draft.execWeztermPath = "/opt/homebrew/bin/wezterm"  // ignored: the fallback is off
        let record = draft.record(id: UUID(), pinnedHostKey: nil)
        #expect(record?.alias == "mac")
        #expect(record?.sshHost == "mac.example.ts.net")
        #expect(record?.lanHost == nil)
        #expect(record?.port == 22)
        #expect(record?.execWeztermPath == nil)
        #expect(record?.workspacePrefix == nil)
    }

    @Test func workspacePrefixIsTrimmedAndBlankMeansNone() {
        var draft = HostDraft(record: Self.record)
        draft.workspacePrefix = " devhost: "
        #expect(draft.record(id: UUID(), pinnedHostKey: nil)?.workspacePrefix == "devhost:")
        draft.workspacePrefix = "   "
        #expect(draft.record(id: UUID(), pinnedHostKey: nil)?.workspacePrefix == nil)
    }

    /// §10.5: the directory is typed into the pane, so it must be one line; empty stores none, so
    /// the host uploads to the default directory.
    @Test func uploadDirectoryIsAbsoluteOrHomeRelativeAndBlankMeansTheDefault() {
        var draft = HostDraft(record: Self.record)
        for good in ["/tmp/iwez", " ~/Pictures/iwez ", "~", "/srv/my shots"] {
            draft.uploadDirectory = good
            #expect(draft.problems.isEmpty, "\(good)")
        }
        #expect(draft.record(id: UUID(), pinnedHostKey: nil)?.uploadDirectory == "/srv/my shots")
        draft.uploadDirectory = "  "
        #expect(draft.record(id: UUID(), pinnedHostKey: nil)?.uploadDirectory == nil)
        for bad in ["Pictures", "~alice/Pictures", "./shots", "/tmp/a\nrm -rf x", "~/a\rb"] {
            draft.uploadDirectory = bad
            #expect(draft.problems == [.badUploadDirectory], "\(bad)")
            #expect(draft.record(id: UUID(), pinnedHostKey: nil) == nil)
        }
    }

    /// §7.12: the core runs only an absolute or `~/` path, on one line; empty turns places off.
    @Test func placesProgramIsAbsoluteOrHomeRelativeAndBlankTurnsPlacesOff() {
        var draft = HostDraft(record: Self.record)
        for good in ["/usr/local/bin/places", " ~/bin/places ", "/opt/my tools/places"] {
            draft.placesProgram = good
            #expect(draft.problems.isEmpty, "\(good)")
        }
        #expect(draft.record(id: UUID(), pinnedHostKey: nil)?.placesProgram == "/opt/my tools/places")
        draft.placesProgram = "  "
        #expect(draft.record(id: UUID(), pinnedHostKey: nil)?.placesProgram == nil)
        for bad in ["places", "~", "~alice/bin/p", "./p", "/bin/p\nrm -rf x", "/bin/a\0b", "/" + String(repeating: "a", count: 4096)] {
            draft.placesProgram = bad
            #expect(draft.problems == [.badPlacesProgram], "\(bad.prefix(20))")
            #expect(draft.record(id: UUID(), pinnedHostKey: nil) == nil)
        }
    }

    @Test func incompleteConnectionFieldsStillSaveAsNotSetUp() throws {
        var draft = HostDraft()
        draft.alias = "later"
        let record = try #require(draft.record(id: UUID(), pinnedHostKey: nil))
        #expect(!record.isSetUp)
    }

    @Test func invalidValuesBlockSaving() {
        var draft = HostDraft(record: Self.record)
        draft.alias = " "
        draft.port = "70000"
        #expect(draft.problems == [.missingAlias, .badPort])
        #expect(draft.record(id: UUID(), pinnedHostKey: nil) == nil)
        draft = HostDraft(record: Self.record)
        draft.port = "0"
        #expect(draft.problems == [.badPort])
    }

    @Test func execFallbackPathsFollowTheCoreRule() {
        var draft = HostDraft(record: Self.record)
        draft.execWeztermPath = ""
        #expect(draft.problems == [.missingWeztermPath])
        for bad in ["wezterm", "/usr/bin/../wezterm", "/usr/./bin/wezterm", "/usr/bin/wez term", "/usr/bin/wezterm;id", "/usr//bin/wezterm", "/usr/bin/", "/"] {
            draft.execWeztermPath = bad
            #expect(draft.problems == [.badPath(field: "wezterm path")], "\(bad)")
        }
        draft.execWeztermPath = "/usr/bin/wezterm"
        draft.socketPath = "/run/user/1000/../sock"
        #expect(draft.problems == [.badPath(field: "socket path")])
        draft.execFallback = false
        #expect(draft.problems.isEmpty)
    }

    @Test func execCommandIsExactlyWhatTheCoreRuns() {
        var draft = HostDraft(record: Self.record)
        #expect(draft.execCommand
            == "env -u SSH_AUTH_SOCK WEZTERM_UNIX_SOCKET=/run/user/1000/wezterm/sock /usr/bin/wezterm cli --prefer-mux --no-auto-start proxy")
        draft.execFallback = false
        #expect(draft.execCommand == nil)
        #expect(HostDraft().execFallback == false)
    }
}

@Suite struct HostRowTextTests {
    @Test func reconnectOnlyForFailedConnections() {
        #expect(BoardText.offersReconnect(.offline(minutes: 3, reason: "eof")))
        #expect(BoardText.offersReconnect(.authFailed(reason: "denied")))
        #expect(BoardText.offersReconnect(.codecMismatch(server: 46, client: 45)))
        for chip: HostChip in [.live, .connecting, .notSetUp, .disconnected,
                               .hostKeyUnknown(host: "h", port: 22, offered: "k"),
                               .hostKeyMismatch(host: "h", port: 22, expected: "a", offered: "b")] {
            #expect(!BoardText.offersReconnect(chip), "\(chip)")
        }
    }

    @Test func staleTextAddsTheSavedStatus() {
        #expect(BoardText.staleText("stale · 3 m", restoredSummary: "● live") == "stale · 3 m (was ● live)")
        #expect(BoardText.staleText("stale · 3 m", restoredSummary: nil) == "stale · 3 m")
        #expect(BoardText.staleText("stale · 3 m", restoredSummary: "") == "stale · 3 m")
    }
}

@Suite struct DebugTextTests {
    @Test func ratesScaleBy1024() {
        #expect(DebugText.rate(bytesPerSecond: 512) == "512 B/s")
        #expect(DebugText.rate(bytesPerSecond: 12.3 * 1024) == "12.3 KB/s")
        #expect(DebugText.rate(bytesPerSecond: 4 * 1024 * 1024) == "4.0 MB/s")
        #expect(DebugText.rate(bytesPerSecond: -3) == "0 B/s")
    }

    @Test func tailKeepsOnlyCompleteLastLines() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "iwez-ui-tail-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: url) }
        let lines = (1...50).map { "1790000000000 serial=\(100 + $0) pdu=ListPanes class=read" }
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)

        #expect(DebugText.tail(of: url, maxLines: 3) == Array(lines.suffix(3)))
        // A byte window that starts mid-line drops the cut line.
        let window = lines.suffix(2).joined(separator: "\n").utf8.count + 1 + 10
        #expect(DebugText.tail(of: url, maxLines: 10, maxBytes: window) == Array(lines.suffix(2)))
        #expect(DebugText.tail(of: url.appending(path: "missing")) == nil)
    }

    @Test func testResultsNameEveryOutcome() {
        #expect(DebugText.testResult(.ok(weztermVersion: "20240203", codec: 45, via: "devhost", transport: "streamlocal", hostKey: "SHA256:k", connectMs: 263.4, panes: 1))
            == "wezterm 20240203, codec 45, 1 pane, via devhost (streamlocal) in 263 ms; host key SHA256:k")
        #expect(DebugText.testResult(.codecMismatch(server: 46, client: 45)) == "The host speaks codec 46; this build speaks codec 45.")
        #expect(DebugText.testResult(.failed(stage: "auth", reason: "denied")) == "auth: denied")
    }
}
