import Foundation

/// A host record passed on the command line with `-iwez.seedHost <json>`. `hasExplicitID` is false
/// when the JSON had no `id`; the record then updates the stored record with the same alias.
public struct HostRecordSeed: Sendable, Hashable {
    public var record: HostRecord
    public var hasExplicitID: Bool

    private struct JSON: Decodable {
        var id: UUID?
        var alias: String
        var sshHost: String
        var lanHost: String?
        var port: UInt16?
        var user: String
        var pinnedHostKey: String?
        var socketPath: String
        var execWeztermPath: String?
        var workspacePrefix: String?
    }

    public init(json: String) throws {
        let decoded = try JSONDecoder().decode(JSON.self, from: Data(json.utf8))
        record = HostRecord(
            id: decoded.id ?? UUID(),
            alias: decoded.alias,
            sshHost: decoded.sshHost,
            lanHost: decoded.lanHost,
            port: decoded.port ?? HostRecord.defaultPort,
            user: decoded.user,
            pinnedHostKey: decoded.pinnedHostKey,
            socketPath: decoded.socketPath,
            execWeztermPath: decoded.execWeztermPath,
            workspacePrefix: decoded.workspacePrefix
        )
        hasExplicitID = decoded.id != nil
    }
}

/// A screen the `openScreen` launch option opens at launch (agent runs only), for unattended
/// screenshots.
public enum LaunchScreen: String, Sendable, Hashable, CaseIterable {
    case debug
    /// The first host's setup form, or the new-host form when there is no host.
    case hostSetup
    case palette
    case settings
}

/// Run-scoped launch configuration: read only from the
/// process arguments, `-iwez.<key> <value>`, and never from or into `UserDefaults`, so one run's
/// values cannot leak into the next.
///
/// Keys: `openPane <pane id>`, `pduTrace YES|NO`, `seedHost <HostRecord JSON>`, and the agent-run
/// options `skipAppLock YES|NO`, `openScreen debug|hostSetup|palette|settings`, `seedOnly YES|NO`,
/// `seedUploadDir <path>`, `seedPlacesProgram <path>`, `exercise <name>`, `exercisePauseMs <ms>`,
/// `exercisePanes <role>=<pane id>,…`, `benchmark <name>` and `hardwareKeyboard YES|NO`.
/// The app decides whether agent-run options are allowed (its DEBUG and agent-run builds); when
/// they are not, each one is ignored and recorded in `problems`.
public struct LaunchOptions: Sendable, Hashable {
    public static let argumentPrefix = "-iwez."
    /// Keys honoured only when the caller allows agent-run options.
    public static let agentRunKeys: Set<String> = [
        "skipAppLock", "openScreen", "seedOnly", "seedUploadDir", "seedPlacesProgram", "exercise", "exercisePauseMs",
        "exercisePanes", "benchmark", "hardwareKeyboard",
    ]
    /// The directories of throwaway muxes (`scripts/throwaway.sh`), with macOS's `/private`
    /// spelling of `/tmp`: where `seedUploadDir` and an exercise's socket must lie.
    public static let throwawayDirectoryPrefixes = ["/tmp/iwez-", "/private/tmp/iwez-"]

    public var openPane: UInt64?
    public var pduTrace = false
    /// The skip for unattended agent runs: accepted only in builds that allow agent-run options
    /// (Debug and Profile, never Release); otherwise false.
    public var skipAppLock = false
    /// Agent runs only; otherwise nil.
    public var openScreen: LaunchScreen?
    /// Configuration, not run-scoped: `HostRecordStore.apply(seed:)` persists it.
    public var seedHost: HostRecordSeed?
    /// With `seedHost`, every other host record is removed too, so the seeded host is the only one
    /// the app connects to (unattended device runs). Stays true when `seedHost` is missing or did
    /// not parse: the app then connects to nothing. Agent runs only; otherwise false.
    public var seedOnly = false
    /// The upload directory (§10.5 image paste) the seeded host gets, so an agent-run exercise can
    /// paste an image into a throwaway host: only a directory under ``throwawayDirectoryPrefixes``
    /// without a `..` component, and only with `seedHost`, whose record then carries it. Agent
    /// runs only; otherwise nil.
    public var seedUploadDirectory: String?
    /// The places program (§7.12) the seeded host gets, so an agent run can list a throwaway
    /// host's places: only a path under ``throwawayDirectoryPrefixes`` without a `..` component,
    /// and only with `seedHost`, whose record then carries it. Agent runs only; otherwise nil.
    public var seedPlacesProgram: String?
    /// The name of a scripted exercise (`m1`, `m2`) the app runs against a throwaway host. The app, not this
    /// type, knows the names. Agent runs only; otherwise nil.
    public var exercise: String?
    /// How long each pause of the exercise waits at most for the session script's acknowledgement
    /// of its screenshot, in milliseconds (a positive number); nil leaves the exercise's default.
    /// Agent runs only; otherwise nil.
    public var exercisePauseMs: Int?
    /// Fixture panes an exercise uses besides `openPane`, by role (`text=12,mouse=14`): lowercase
    /// role names, each once, with a pane id. The exercise, not this type, knows the roles. Agent
    /// runs only; otherwise empty.
    public var exercisePanes: [String: UInt64] = [:]
    /// The name of a benchmark the app runs (for example `render`). The app, not this type, knows
    /// the names. Agent runs only; otherwise nil.
    public var benchmark: String?
    /// Treats a hardware keyboard as attached (`YES`) or absent (`NO`) regardless of what the
    /// system reports (§6.6, §7.6); nil follows the system. Agent runs only; otherwise nil.
    public var hardwareKeyboardOverride: Bool?
    /// Arguments that could not be used, for the Debug log.
    public var problems: [String] = []

    /// This process's options.
    public static func current(agentRunOptionsAllowed: Bool) -> LaunchOptions {
        LaunchOptions(arguments: ProcessInfo.processInfo.arguments, agentRunOptionsAllowed: agentRunOptionsAllowed)
    }

    public init(arguments: [String], agentRunOptionsAllowed: Bool) {
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let argument = arguments[index]
            index += 1
            guard argument.hasPrefix(Self.argumentPrefix) else { continue }
            let key = String(argument.dropFirst(Self.argumentPrefix.count))
            guard index < arguments.endIndex else {
                problems.append("\(argument): missing value")
                break
            }
            let value = arguments[index]
            index += 1
            if Self.agentRunKeys.contains(key), !agentRunOptionsAllowed {
                problems.append("\(argument): ignored in release builds")
                continue
            }
            switch key {
            case "openPane":
                if let pane = UInt64(value) { openPane = pane } else { problems.append("\(argument) \(value): not a pane id") }
            case "pduTrace":
                if let flag = Self.bool(value) { pduTrace = flag } else { problems.append("\(argument) \(value): not YES or NO") }
            case "skipAppLock":
                if let flag = Self.bool(value) { skipAppLock = flag } else { problems.append("\(argument) \(value): not YES or NO") }
            case "openScreen":
                if let screen = LaunchScreen(rawValue: value) {
                    openScreen = screen
                } else {
                    problems.append("\(argument) \(value): not one of \(LaunchScreen.allCases.map(\.rawValue).joined(separator: ", "))")
                }
            case "seedOnly":
                if let flag = Self.bool(value) { seedOnly = flag } else { problems.append("\(argument) \(value): not YES or NO") }
            case "seedUploadDir":
                if let directory = Self.throwawayDirectory(value) {
                    seedUploadDirectory = directory
                } else {
                    problems.append("\(argument) \(value): not a directory under \(Self.throwawayDirectoryPrefixes[0])")
                }
            case "seedPlacesProgram":
                if let program = Self.throwawayDirectory(value) {
                    seedPlacesProgram = program
                } else {
                    problems.append("\(argument) \(value): not a path under \(Self.throwawayDirectoryPrefixes[0])")
                }
            case "exercise":
                if let name = Self.name(value) { exercise = name } else { problems.append("\(argument): empty name") }
            case "exercisePauseMs":
                if let ms = Int(value), ms > 0 {
                    exercisePauseMs = ms
                } else {
                    problems.append("\(argument) \(value): not a positive number of milliseconds")
                }
            case "exercisePanes":
                if let panes = Self.rolePanes(value) {
                    exercisePanes = panes
                } else {
                    problems.append("\(argument) \(value): not <role>=<pane id>,… with distinct lowercase roles")
                }
            case "benchmark":
                if let name = Self.name(value) { benchmark = name } else { problems.append("\(argument): empty name") }
            case "hardwareKeyboard":
                if let flag = Self.bool(value) {
                    hardwareKeyboardOverride = flag
                } else {
                    problems.append("\(argument) \(value): not YES or NO")
                }
            case "seedHost":
                do {
                    seedHost = try HostRecordSeed(json: value)
                } catch {
                    problems.append("\(argument): \(error)")
                }
            default:
                problems.append("\(argument): unknown option")
            }
        }
        if seedOnly, seedHost == nil {
            problems.append("\(Self.argumentPrefix)seedOnly: no usable \(Self.argumentPrefix)seedHost, so no host connects")
        }
        if let directory = seedUploadDirectory {
            if seedHost == nil {
                problems.append("\(Self.argumentPrefix)seedUploadDir: ignored without \(Self.argumentPrefix)seedHost")
                seedUploadDirectory = nil
            } else {
                seedHost?.record.uploadDirectory = directory
            }
        }
        if let program = seedPlacesProgram {
            if seedHost == nil {
                problems.append("\(Self.argumentPrefix)seedPlacesProgram: ignored without \(Self.argumentPrefix)seedHost")
                seedPlacesProgram = nil
            } else {
                seedHost?.record.placesProgram = program
            }
        }
    }

    /// The trimmed value; nil when nothing is left.
    static func name(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The trimmed `value` when it is a path inside a throwaway mux's directory (`/tmp/iwez-<name>…`)
    /// with no `..` component; nil otherwise.
    public static func throwawayDirectory(_ value: String) -> String? {
        let path = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.split(separator: "/").contains("..") else { return nil }
        return throwawayDirectoryPrefixes.contains { path.hasPrefix($0) && path.count > $0.count } ? path : nil
    }

    /// `role=id,role=id` as a map; nil when empty, malformed, or a role repeats.
    static func rolePanes(_ value: String) -> [String: UInt64]? {
        var panes: [String: UInt64] = [:]
        for entry in value.split(separator: ",", omittingEmptySubsequences: false) {
            let parts = entry.split(separator: "=", omittingEmptySubsequences: false)
            guard parts.count == 2, let pane = UInt64(parts[1]), !parts[0].isEmpty,
                  parts[0].allSatisfy({ $0.isASCII && $0.isLowercase }), panes[String(parts[0])] == nil
            else { return nil }
            panes[String(parts[0])] = pane
        }
        return panes.isEmpty ? nil : panes
    }

    static func bool(_ value: String) -> Bool? {
        switch value.lowercased() {
        case "yes", "true", "1": true
        case "no", "false", "0": false
        default: nil
        }
    }
}

extension HostRecordStore {
    /// Persists a seeded host: replaces the record with the seed's id, or (without an id) the record
    /// with the same alias keeping its id, else adds it. With `removingOthers`, every other record
    /// is removed as well. Returns the stored record's id.
    @discardableResult
    public func apply(seed: HostRecordSeed, removingOthers: Bool = false) throws -> UUID {
        var record = seed.record
        if !seed.hasExplicitID, let existing = records.first(where: { $0.alias == record.alias }) {
            record.id = existing.id
        }
        try upsert(record)
        if removingOthers {
            for other in records where other.id != record.id {
                try remove(id: other.id)
            }
        }
        return record.id
    }
}
