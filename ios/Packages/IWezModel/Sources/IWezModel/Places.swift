import Foundation
import Observation

/// A place a host's places program lists (§7.12): a tab titled `tab` in workspace `workspace`
/// (without the host's workspace prefix), at `cwd` on the host.
public struct Place: Sendable, Hashable {
    public var workspace: String
    public var tab: String
    /// An absolute path on the host.
    public var cwd: String

    public init(workspace: String, tab: String, cwd: String) {
        self.workspace = workspace
        self.tab = tab
        self.cwd = cwd
    }
}

/// A command a host's places program offers for creating a place (§7.12): `command` is a §7.11
/// template, typed into a new tab of `workspace` at `cwd`.
public struct PlaceCreator: Sendable, Hashable {
    public var workspace: String
    public var label: String
    /// An absolute path on the host.
    public var cwd: String
    public var command: String

    public init(workspace: String, label: String, cwd: String, command: String) {
        self.workspace = workspace
        self.label = label
        self.cwd = cwd
        self.command = command
    }
}

/// A places program's output, parsed and checked (§7.12 "Format").
public struct PlacesList: Sendable, Hashable {
    public static let version = 1
    public static let maxPlaces = 2000
    public static let maxCreators = 200
    public static let maxStringBytes = 4096

    /// In the program's order; a place repeating an earlier workspace and tab is left out.
    public var places: [Place]
    public var creators: [PlaceCreator]

    public init(places: [Place], creators: [PlaceCreator]) {
        self.places = places
        self.creators = creators
    }

    /// Why an output is not a valid list; `description` names the first problem.
    public struct ParseError: Error, Sendable, Hashable, CustomStringConvertible {
        public var description: String
    }

    /// Parses `output`. Unknown keys are ignored; anything else that does not follow §7.12
    /// rejects the whole list.
    public static func parse(_ output: String) throws(ParseError) -> PlacesList {
        let raw: Raw
        do {
            raw = try JSONDecoder().decode(Raw.self, from: Data(output.utf8))
        } catch let error as DecodingError {
            throw ParseError(description: Self.describe(error))
        } catch {
            throw ParseError(description: "not JSON: \(error.localizedDescription)")
        }
        guard let version = raw.version else { throw ParseError(description: "version is missing") }
        guard version == Self.version else {
            throw ParseError(description: "version \(version) is not supported (want \(Self.version))")
        }
        guard let rawPlaces = raw.places else { throw ParseError(description: "places is missing") }
        let rawCreators = raw.create ?? []
        guard rawPlaces.count <= maxPlaces else {
            throw ParseError(description: "\(rawPlaces.count) places is over the limit of \(maxPlaces)")
        }
        guard rawCreators.count <= maxCreators else {
            throw ParseError(description: "\(rawCreators.count) create entries is over the limit of \(maxCreators)")
        }
        var places: [Place] = []
        var seen: Set<[String]> = []
        for (index, place) in rawPlaces.enumerated() {
            let at = "places[\(index)]"
            let checked = Place(
                workspace: try text(place.workspace, "\(at).workspace"),
                tab: try text(place.tab, "\(at).tab"),
                cwd: try path(place.cwd, "\(at).cwd"))
            if seen.insert([checked.workspace, checked.tab]).inserted { places.append(checked) }
        }
        var creators: [PlaceCreator] = []
        for (index, creator) in rawCreators.enumerated() {
            let at = "create[\(index)]"
            creators.append(PlaceCreator(
                workspace: try text(creator.workspace, "\(at).workspace"),
                label: try text(creator.label, "\(at).label"),
                cwd: try path(creator.cwd, "\(at).cwd"),
                command: try text(creator.command, "\(at).command")))
        }
        return PlacesList(places: places, creators: creators)
    }

    private struct Raw: Decodable {
        var version: Int?
        var places: [RawPlace]?
        var create: [RawCreator]?
    }

    private struct RawPlace: Decodable {
        var workspace: String?
        var tab: String?
        var cwd: String?
    }

    private struct RawCreator: Decodable {
        var workspace: String?
        var label: String?
        var cwd: String?
        var command: String?
    }

    /// A non-empty string of at most `maxStringBytes` bytes with no control characters.
    private static func text(_ value: String?, _ field: String) throws(ParseError) -> String {
        guard let value else { throw ParseError(description: "\(field) is missing") }
        guard !value.isEmpty else { throw ParseError(description: "\(field) is empty") }
        guard value.utf8.count <= maxStringBytes else {
            throw ParseError(description: "\(field) is longer than \(maxStringBytes) bytes")
        }
        guard !value.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw ParseError(description: "\(field) contains a control character")
        }
        return value
    }

    /// `text` that is also an absolute path.
    private static func path(_ value: String?, _ field: String) throws(ParseError) -> String {
        let value = try text(value, field)
        guard value.hasPrefix("/") else { throw ParseError(description: "\(field) is not an absolute path") }
        return value
    }

    /// `places[2].tab: expected a string`-style text for a decoding error.
    private static func describe(_ error: DecodingError) -> String {
        func path(_ codingPath: [any CodingKey]) -> String {
            codingPath.reduce(into: "") { text, key in
                if let index = key.intValue {
                    text += "[\(index)]"
                } else {
                    text += text.isEmpty ? key.stringValue : ".\(key.stringValue)"
                }
            }
        }
        switch error {
        case let .typeMismatch(type, context), let .valueNotFound(type, context):
            let at = path(context.codingPath)
            return "\(at.isEmpty ? "the output" : at): expected \(Self.typeName(type))"
        case let .dataCorrupted(context):
            let at = path(context.codingPath)
            return at.isEmpty ? "not JSON" : "\(at): \(context.debugDescription)"
        case let .keyNotFound(key, context):
            let at = path(context.codingPath + [key])
            return "\(at) is missing"
        @unknown default:
            return "not a places list"
        }
    }

    private static func typeName(_ type: Any.Type) -> String {
        switch type {
        case is String.Type: "a string"
        case is Int.Type: "a number"
        case is [RawPlace].Type, is [RawCreator].Type: "an array"
        default: "an object"
        }
    }
}

/// Each host's places (§7.12): the program set in its record, the last good list, and why the
/// last run failed. The list is fetched through the host's `HostCommands` when the host goes live
/// (`hostWentLive`) and when the palette opens (`refreshStale`); at most one run per host is in
/// flight, and a failed run keeps the last good list.
@MainActor
@Observable
public final class PlacesStore {
    /// A list younger than this is not fetched again when the palette opens.
    public static let staleAfter: TimeInterval = 10

    public struct HostPlaces: Sendable, Hashable {
        public var list: PlacesList?
        public var fetchedAt: Date?
        /// Why the last run failed (the core's message, or the parse error); nil after a success.
        public var failure: String?
    }

    public private(set) var hosts: [UUID: HostPlaces] = [:]
    @ObservationIgnored private var programs: [UUID: String] = [:]
    @ObservationIgnored private var commands: [UUID: HostCommands] = [:]
    @ObservationIgnored private var running: [UUID: Task<Void, Never>] = [:]
    /// Hosts that went live while a run was in flight: they run again when it ends, since that
    /// run may have used the connection that went away.
    @ObservationIgnored private var rerun: Set<UUID> = []
    @ObservationIgnored private let now: @Sendable () -> Date
    /// Called with the parse error of output that is not a valid list, for the Debug log (the
    /// core logs every run itself).
    @ObservationIgnored var onInvalidOutput: (@MainActor (UUID, String) -> Void)?

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    public func places(host: UUID) -> HostPlaces? {
        hosts[host]
    }

    /// Mirrors the host records' places programs: a host whose program changed or was removed
    /// loses its list.
    func configure(records: [HostRecord]) {
        var wanted: [UUID: String] = [:]
        for record in records {
            guard let program = record.placesProgram?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !program.isEmpty else { continue }
            wanted[record.id] = program
        }
        for (host, program) in programs where wanted[host] != program {
            running.removeValue(forKey: host)?.cancel()
            rerun.remove(host)
            hosts[host] = nil
        }
        for host in hosts.keys where wanted[host] == nil { hosts[host] = nil }
        programs = wanted
        commands = commands.filter { wanted[$0.key] != nil }
    }

    /// The host's current `HostCommands` (a new actor's), or nil once it has none.
    public func attach(_ commands: HostCommands?, host: UUID) {
        if let commands {
            self.commands[host] = commands
        } else {
            self.commands[host] = nil
            running.removeValue(forKey: host)?.cancel()
            rerun.remove(host)
        }
    }

    /// The host went live: its list is fetched again.
    func hostWentLive(_ host: UUID) {
        refresh(host: host, force: true)
    }

    /// The palette opened: every host in `live` whose list is missing or older than
    /// `staleAfter` is fetched again.
    public func refreshStale(live: Set<UUID>) {
        for host in programs.keys where live.contains(host) {
            refresh(host: host, force: false)
        }
    }

    /// Waits until every run in flight has finished (tests).
    public func settle() async {
        while let task = running.values.first {
            await task.value
        }
    }

    private func refresh(host: UUID, force: Bool) {
        if force, running[host] != nil { rerun.insert(host) }
        guard let program = programs[host], let commands = commands[host], running[host] == nil else { return }
        if !force, let fetchedAt = hosts[host]?.fetchedAt, now().timeIntervalSince(fetchedAt) < Self.staleAfter {
            return
        }
        running[host] = Task { [weak self] in
            let outcome = await commands.listPlaces(program: program)
            guard !Task.isCancelled else { return }
            self?.finish(host: host, program: program, outcome: outcome)
        }
    }

    private func finish(host: UUID, program: String, outcome: PlacesOutcome) {
        running[host] = nil
        if rerun.remove(host) != nil { refresh(host: host, force: true) }
        guard programs[host] == program else { return }
        var entry = hosts[host] ?? HostPlaces()
        entry.fetchedAt = now()
        switch outcome {
        case let .listed(output):
            do {
                entry.list = try PlacesList.parse(output)
                entry.failure = nil
            } catch {
                let failure = "the places program's output: \(error.description)"
                entry.failure = failure
                onInvalidOutput?(host, failure)
            }
        case let .failed(message):
            entry.failure = message
        }
        hosts[host] = entry
    }
}
