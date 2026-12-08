import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import IWezModel

@MainActor
@Suite final class HostRecordStoreTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "iwez-model-tests-\(UUID().uuidString)")
    var fileURL: URL { directory.appending(path: "hosts.json") }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    @Test func persistsAndReloads() throws {
        let store = try HostRecordStore(fileURL: fileURL)
        #expect(store.records.isEmpty)
        let record = Fixture.record()
        try store.upsert(record)
        var renamed = record
        renamed.alias = "devhost (tailnet)"
        try store.upsert(renamed)
        let reloaded = try HostRecordStore(fileURL: fileURL)
        #expect(reloaded.records == [renamed])
        try reloaded.remove(id: record.id)
        #expect(try HostRecordStore(fileURL: fileURL).records.isEmpty)
    }

    @Test func portDefaultsTo22WhenMissing() throws {
        let json = #"{"id":"00000000-0000-0000-0000-00000000000B","alias":"a","sshHost":"h","user":"u","socketPath":"/s"}"#
        let record = try JSONDecoder().decode(HostRecord.self, from: Data(json.utf8))
        #expect(record.port == 22)
        #expect(record.execWeztermPath == nil)
    }

    @Test func hostsFromBeforeImagePasteDecodeWithImagePasteOffAndTheDirectoryRoundTrips() throws {
        let old = #"{"id":"00000000-0000-0000-0000-00000000000B","alias":"a","port":22,"sshHost":"h","user":"u","socketPath":"/s","workspacePrefix":"a:"}"#
        var record = try JSONDecoder().decode(HostRecord.self, from: Data(old.utf8))
        #expect(record.uploadDirectory == nil)
        #expect(record.workspacePrefix == "a:")

        record.uploadDirectory = "~/Pictures/iwez"
        let store = try HostRecordStore(fileURL: fileURL)
        try store.upsert(record)
        #expect(try HostRecordStore(fileURL: fileURL).record(id: record.id)?.uploadDirectory == "~/Pictures/iwez")
    }

    @Test func hostsFromBeforePlacesDecodeWithPlacesOffAndTheProgramRoundTrips() throws {
        let old = #"{"id":"00000000-0000-0000-0000-00000000000B","alias":"a","port":22,"sshHost":"h","user":"u","socketPath":"/s","uploadDirectory":"~/p"}"#
        var record = try JSONDecoder().decode(HostRecord.self, from: Data(old.utf8))
        #expect(record.placesProgram == nil)
        #expect(record.uploadDirectory == "~/p")

        record.placesProgram = "~/bin/places"
        let store = try HostRecordStore(fileURL: fileURL)
        try store.upsert(record)
        #expect(try HostRecordStore(fileURL: fileURL).record(id: record.id)?.placesProgram == "~/bin/places")
    }

    @Test func tofuPinsOnlyToTheRecordsOfTheOfferingHost() throws {
        let store = try HostRecordStore(fileURL: fileURL)
        let devhost = Fixture.record(id: UUID())
        var devhostOtherPort = Fixture.record(id: UUID())
        devhostOtherPort.port = 2224
        let mac = HostRecord(alias: "mac", sshHost: "mac.example.ts.net", user: "alice", socketPath: "/Users/alice/.local/share/wezterm/sock")
        var pinnedAlready = Fixture.record(id: UUID())
        pinnedAlready.pinnedHostKey = "SHA256:old"
        for record in [devhost, devhostOtherPort, mac, pinnedAlready] { try store.upsert(record) }

        // Offered by the LAN name on port 22 (case and trailing dot ignored).
        let pinned = try store.pin(offered: "SHA256:new", host: "Devhost.", port: 22)
        #expect(pinned == [devhost.id])
        #expect(store.record(id: devhost.id)?.pinnedHostKey == "SHA256:new")
        #expect(store.record(id: devhostOtherPort.id)?.pinnedHostKey == nil)
        #expect(store.record(id: mac.id)?.pinnedHostKey == nil)
        #expect(store.record(id: pinnedAlready.id)?.pinnedHostKey == "SHA256:old")

        #expect(try store.pin(offered: "SHA256:x", host: "unknown.example", port: 22).isEmpty)
        #expect(try HostRecordStore(fileURL: fileURL).record(id: devhost.id)?.pinnedHostKey == "SHA256:new")

        try store.forgetPinnedHostKey(id: pinnedAlready.id)
        #expect(try store.pin(offered: "SHA256:mac", host: "devhost.example.ts.net", port: 22) == [pinnedAlready.id])
    }

    @Test func configComesFromTheRecord() {
        var record = Fixture.record()
        record.pinnedHostKey = "SHA256:k"
        record.execWeztermPath = "/usr/bin/wezterm"
        let config = HostConnectionConfig(record: record, pduTracePath: "/tmp/t", clientName: HostConnectionConfig.clientName(device: "iPad"))
        #expect(config == HostConnectionConfig(
            hostID: record.id.uuidString, sshHost: "devhost.example.ts.net", lanHost: "devhost", port: 22, user: "alice",
            pinnedHostKey: "SHA256:k", socketPath: "/run/user/1000/wezterm/sock", execWeztermPath: "/usr/bin/wezterm",
            pduTracePath: "/tmp/t", clientName: "iWez (iPad)"
        ))
    }
}

final class MemoryKeyStorage: DeviceKeyStorage {
    let items = Mutex<[String: Data]>([:])

    func read(account: String) throws -> Data? { items.withLock { $0[account] } }
    func add(account: String, label: String, data: Data) throws { items.withLock { $0[account] = data } }
}

@Suite struct DeviceKeyTests {
    /// Scalar 0x01…0x20. The expected line was produced once with
    /// `ssh-keygen -i -m PKCS8 -f pub.pem` from this key's public PEM.
    static let fixedKey = try! P256.Signing.PrivateKey(rawRepresentation: Data((1...32).map { UInt8($0) }))
    static let expectedLine = "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBFFcPW6545a5BNP+yn9U/c0MwemXvzddylFa0KbDtANfRTa+OlDzGPv5pUdZAqIhUCvvDVfgjFOyzApW8X2fk1Q= iwez@iPad-iPad16,3"

    @Test func authorizedKeysLineMatchesSshKeygen() {
        let key = DeviceKey(softwareKey: Self.fixedKey)
        #expect(key.kind == .softwareDevKey)
        #expect(key.publicKeySEC1.count == 65)
        #expect(key.publicKeySEC1.first == 0x04)
        let comment = DeviceIdentity.keyComment(deviceName: "iPad", modelIdentifier: "iPad16,3")
        #expect(key.authorizedKeysLine(comment: comment) == Self.expectedLine)
    }

    @Test func keyCommentIsOneToken() {
        #expect(DeviceIdentity.keyComment(deviceName: "Alice's iPad Pro", modelIdentifier: "iPad16,3") == "iwez@Alice's-iPad-Pro-iPad16,3")
    }

    @Test func signsRawRSOverSHA256() async throws {
        let key = DeviceKey(softwareKey: Self.fixedKey)
        let message = Data("ssh session data".utf8)
        let signature = try await key.sign(message)
        #expect(signature.count == 64)
        let publicKey = try P256.Signing.PublicKey(x963Representation: key.publicKeySEC1)
        #expect(publicKey.isValidSignature(try P256.Signing.ECDSASignature(rawRepresentation: signature), for: message))
    }

    @Test func createsOnceThenReloadsTheSameKey() throws {
        let storage = MemoryKeyStorage()
        let (first, created) = try DeviceKey.loadOrCreate(storage: storage, secureEnclaveAvailable: false)
        #expect(created)
        #expect(first.kind == .softwareDevKey)
        #expect(first.kind.label == "dev key")
        let (second, createdAgain) = try DeviceKey.loadOrCreate(storage: storage, secureEnclaveAvailable: false)
        #expect(!createdAgain)
        #expect(second.publicKeySEC1 == first.publicKeySEC1)
    }

    @Test func unreadableStoredKeyIsAnErrorNotAReplacement() throws {
        let storage = MemoryKeyStorage()
        try storage.add(account: DeviceKeyKind.softwareDevKey.rawValue, label: "x", data: Data([1, 2, 3]))
        #expect(throws: DeviceKeyError.self) {
            _ = try DeviceKey.loadOrCreate(storage: storage, secureEnclaveAvailable: false)
        }
        #expect(storage.items.withLock { $0.count } == 1)
    }
}

@MainActor
@Suite(.serialized) struct LaunchOptionsTests {
    @Test(arguments: [true, false]) func parsesRunScopedValues(agentRun: Bool) throws {
        let seed = #"{"alias":"throwaway","sshHost":"127.0.0.1","port":2225,"user":"alice","socketPath":"/tmp/iwez-a/sock"}"#
        let options = LaunchOptions(arguments: [
            "/path/App", "-iwez.openPane", "7", "-iwez.pduTrace", "YES", "-iwez.skipAppLock", "YES",
            "-iwez.seedHost", seed, "-iwez.bogus", "1", "-NSDoubleLocalizedStrings", "YES",
        ], agentRunOptionsAllowed: agentRun)
        #expect(options.openPane == 7)
        #expect(options.pduTrace)
        #expect(options.skipAppLock == agentRun)
        let seeded = try #require(options.seedHost)
        #expect(!seeded.hasExplicitID)
        #expect(seeded.record.port == 2225)
        #expect(seeded.record.socketPath == "/tmp/iwez-a/sock")
        if agentRun {
            #expect(options.problems == ["-iwez.bogus: unknown option"])
        } else {
            #expect(options.problems == ["-iwez.skipAppLock: ignored in release builds", "-iwez.bogus: unknown option"])
        }
    }

    @Test func badValuesAreReportedNotGuessed() {
        let options = LaunchOptions(
            arguments: ["App", "-iwez.openPane", "abc", "-iwez.pduTrace", "maybe", "-iwez.seedHost"],
            agentRunOptionsAllowed: true
        )
        #expect(options.openPane == nil)
        #expect(!options.pduTrace)
        #expect(options.problems.count == 3)
        #expect(LaunchOptions(arguments: ["App"], agentRunOptionsAllowed: true) == LaunchOptions(arguments: [], agentRunOptionsAllowed: true))
    }

    @Test(arguments: [true, false]) func openScreenIsAgentRunOnlyAndRejectsUnknownScreens(agentRun: Bool) {
        let options = LaunchOptions(arguments: ["App", "-iwez.openScreen", "hostSetup"], agentRunOptionsAllowed: agentRun)
        let bad = LaunchOptions(arguments: ["App", "-iwez.openScreen", "terminal"], agentRunOptionsAllowed: agentRun)
        #expect(bad.openScreen == nil)
        #expect(bad.problems.count == 1)
        if agentRun {
            #expect(options.openScreen == .hostSetup)
            #expect(options.problems.isEmpty)
            #expect(LaunchOptions(arguments: ["-iwez.openScreen", "palette"], agentRunOptionsAllowed: true).openScreen == .palette)
        } else {
            #expect(options.openScreen == nil)
            #expect(options.problems == ["-iwez.openScreen: ignored in release builds"])
        }
    }

    @Test func exerciseBenchmarkAndHardwareKeyboardInAgentRuns() {
        let options = LaunchOptions(arguments: [
            "App", "-iwez.exercise", "actions", "-iwez.benchmark", "render", "-iwez.hardwareKeyboard", "NO",
        ], agentRunOptionsAllowed: true)
        #expect(options.exercise == "actions")
        #expect(options.benchmark == "render")
        #expect(options.hardwareKeyboardOverride == false)
        #expect(options.problems.isEmpty)
        #expect(LaunchOptions(arguments: ["App", "-iwez.hardwareKeyboard", "YES"], agentRunOptionsAllowed: true).hardwareKeyboardOverride == true)

        let absent = LaunchOptions(arguments: ["App"], agentRunOptionsAllowed: true)
        #expect(absent.exercise == nil && absent.benchmark == nil && absent.hardwareKeyboardOverride == nil)

        let bad = LaunchOptions(arguments: [
            "App", "-iwez.exercise", " ", "-iwez.benchmark", "", "-iwez.hardwareKeyboard", "sometimes",
        ], agentRunOptionsAllowed: true)
        #expect(bad.exercise == nil && bad.benchmark == nil && bad.hardwareKeyboardOverride == nil)
        #expect(bad.problems == [
            "-iwez.exercise: empty name", "-iwez.benchmark: empty name", "-iwez.hardwareKeyboard sometimes: not YES or NO",
        ])
    }

    @Test func exerciseBenchmarkAndHardwareKeyboardAreIgnoredOutsideAgentRuns() {
        let options = LaunchOptions(arguments: [
            "App", "-iwez.exercise", "actions", "-iwez.benchmark", "render", "-iwez.hardwareKeyboard", "YES",
        ], agentRunOptionsAllowed: false)
        #expect(options.exercise == nil && options.benchmark == nil && options.hardwareKeyboardOverride == nil)
        #expect(options.problems == [
            "-iwez.exercise: ignored in release builds", "-iwez.benchmark: ignored in release builds",
            "-iwez.hardwareKeyboard: ignored in release builds",
        ])
    }

    @Test(arguments: [true, false]) func exercisePauseMsIsAPositiveMillisecondCountInAgentRunsOnly(agentRun: Bool) {
        let options = LaunchOptions(arguments: ["App", "-iwez.exercisePauseMs", "60000"], agentRunOptionsAllowed: agentRun)
        if agentRun {
            #expect(options.exercisePauseMs == 60_000)
            #expect(options.problems.isEmpty)
            #expect(LaunchOptions(arguments: ["App", "-iwez.exercisePauseMs", "1"], agentRunOptionsAllowed: true).exercisePauseMs == 1)
        } else {
            #expect(options.exercisePauseMs == nil)
            #expect(options.problems == ["-iwez.exercisePauseMs: ignored in release builds"])
        }
        #expect(LaunchOptions(arguments: ["App"], agentRunOptionsAllowed: agentRun).exercisePauseMs == nil)
    }

    @Test(arguments: ["0", "-5", "3s", "", "1.5"]) func exercisePauseMsRejectsWhatIsNotAPositiveCount(value: String) {
        let options = LaunchOptions(arguments: ["App", "-iwez.exercisePauseMs", value], agentRunOptionsAllowed: true)
        #expect(options.exercisePauseMs == nil)
        #expect(options.problems == ["-iwez.exercisePauseMs \(value): not a positive number of milliseconds"])
    }

    @Test func neverReadFromOrWrittenToUserDefaults() {
        let defaults = UserDefaults.standard
        let domain = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        let persistentBefore = defaults.persistentDomain(forName: domain) as NSDictionary?
        // Launch arguments also land in the volatile argument domain; a value there (or a value a
        // previous run persisted) must not reach the options.
        let argumentDomain = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defaults.setVolatileDomain(argumentDomain.merging(["iwez.openPane": "9", "iwez.pduTrace": "YES"]) { $1 }, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(argumentDomain, forName: UserDefaults.argumentDomain) }
        #expect(defaults.string(forKey: "iwez.openPane") == "9")

        let fromOtherArgs = LaunchOptions(arguments: ["App"], agentRunOptionsAllowed: true)
        #expect(fromOtherArgs.openPane == nil)
        #expect(!fromOtherArgs.pduTrace)

        let options = LaunchOptions(arguments: ["App", "-iwez.openPane", "3", "-iwez.pduTrace", "YES"], agentRunOptionsAllowed: true)
        #expect(options.openPane == 3)
        let persistentAfter = defaults.persistentDomain(forName: domain) as NSDictionary?
        #expect(persistentAfter == persistentBefore)
        #expect(!(persistentAfter?.allKeys.contains { ($0 as? String)?.hasPrefix("iwez.") == true } ?? false))
    }

    @Test func seedHostUpsertsTheRecordByIDOrAlias() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "iwez-model-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appending(path: "hosts.json")
        let store = try HostRecordStore(fileURL: fileURL)
        let first = try HostRecordSeed(json: #"{"alias":"t","sshHost":"a","user":"u","socketPath":"/tmp/iwez-a/sock"}"#)
        let id = try store.apply(seed: first)
        let second = try HostRecordSeed(json: #"{"alias":"t","sshHost":"b","user":"u","socketPath":"/tmp/iwez-a/sock"}"#)
        #expect(try store.apply(seed: second) == id)
        #expect(store.records.map(\.sshHost) == ["b"])
        let explicit = try HostRecordSeed(json: #"{"id":"00000000-0000-0000-0000-0000000000CC","alias":"t","sshHost":"c","user":"u","socketPath":"/s"}"#)
        #expect(explicit.hasExplicitID)
        try store.apply(seed: explicit)
        #expect(try HostRecordStore(fileURL: fileURL).records.map(\.sshHost) == ["b", "c"])
    }

    @Test func seedOnlyLeavesTheSeededHostAsTheOnlyRecord() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "iwez-model-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appending(path: "hosts.json")
        let store = try HostRecordStore(fileURL: fileURL)
        let real = Fixture.record(id: UUID())
        try store.upsert(real)
        let seedID = UUID()
        try store.upsert(Fixture.record(id: seedID))
        let seed = try HostRecordSeed(json: #"{"id":"\#(seedID.uuidString)","alias":"t","sshHost":"127.0.0.1","port":2251,"user":"u","socketPath":"/tmp/iwez-a/sock"}"#)

        try store.apply(seed: seed, removingOthers: true)

        let reloaded = try HostRecordStore(fileURL: fileURL).records
        #expect(reloaded.map(\.id) == [seedID])
        #expect(reloaded.first?.sshHost == "127.0.0.1")
    }

    @Test(arguments: [true, false]) func seedOnlyIsAgentRunOnlyAndFailsClosedWithoutASeed(agentRun: Bool) {
        let seed = #"{"alias":"t","sshHost":"a","user":"u","socketPath":"/s"}"#
        let options = LaunchOptions(arguments: ["App", "-iwez.seedHost", seed, "-iwez.seedOnly", "YES"], agentRunOptionsAllowed: agentRun)
        let withoutSeed = LaunchOptions(arguments: ["App", "-iwez.seedOnly", "YES"], agentRunOptionsAllowed: agentRun)
        if agentRun {
            #expect(options.seedOnly)
            #expect(options.problems.isEmpty)
            #expect(withoutSeed.seedOnly)
            #expect(withoutSeed.problems == ["-iwez.seedOnly: no usable -iwez.seedHost, so no host connects"])
        } else {
            #expect(!options.seedOnly)
            #expect(options.problems == ["-iwez.seedOnly: ignored in release builds"])
            #expect(!withoutSeed.seedOnly)
            #expect(withoutSeed.problems == ["-iwez.seedOnly: ignored in release builds"])
        }
    }

    @Test func seedOnlyStaysSetWhenTheSeedIsUnusable() {
        let malformed = LaunchOptions(arguments: ["App", "-iwez.seedHost", #"{"alias":"#, "-iwez.seedOnly", "YES"], agentRunOptionsAllowed: true)
        #expect(malformed.seedHost == nil)
        // The app sees a seed-only run without a seed and connects to nothing.
        #expect(malformed.seedOnly)
        #expect(malformed.problems.last == "-iwez.seedOnly: no usable -iwez.seedHost, so no host connects")
    }
}
