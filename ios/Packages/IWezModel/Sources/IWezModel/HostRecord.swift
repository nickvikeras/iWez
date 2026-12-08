import Foundation
import Observation

/// One configured host (§6.3).
public struct HostRecord: Sendable, Hashable, Codable, Identifiable {
    public static let defaultPort: UInt16 = 22
    /// Where pasted images are uploaded on a host with no `uploadDirectory` (§10.5).
    public static let defaultUploadDirectory = "~/.cache/iwez/images"

    public var id: UUID
    public var alias: String
    /// Primary (MagicDNS) name.
    public var sshHost: String
    /// LAN fallback, raced against `sshHost` when that has no TCP connection after a head start or
    /// cannot be reached (§4.6).
    public var lanHost: String?
    public var port: UInt16
    public var user: String
    /// `SHA256:<base64>`; nil until trusted on first use.
    public var pinnedHostKey: String?
    public var socketPath: String
    /// Absolute path of `wezterm` on the host for the exec fallback; nil = fallback off.
    public var execWeztermPath: String?
    /// Hidden from workspace names (§7.1), e.g. `devhost:`.
    public var workspacePrefix: String?
    /// Where pasted images are uploaded on the host, absolute or `~`-relative (§10.5); nil uploads
    /// to `defaultUploadDirectory`.
    public var uploadDirectory: String?
    /// The host's places program (§7.12), absolute or `~`-relative; nil turns places off for this
    /// host.
    public var placesProgram: String?

    public init(
        id: UUID = UUID(), alias: String, sshHost: String, lanHost: String? = nil, port: UInt16 = HostRecord.defaultPort,
        user: String, pinnedHostKey: String? = nil, socketPath: String, execWeztermPath: String? = nil,
        workspacePrefix: String? = nil, uploadDirectory: String? = nil, placesProgram: String? = nil
    ) {
        self.id = id
        self.alias = alias
        self.sshHost = sshHost
        self.lanHost = lanHost
        self.port = port
        self.user = user
        self.pinnedHostKey = pinnedHostKey
        self.socketPath = socketPath
        self.execWeztermPath = execWeztermPath
        self.workspacePrefix = workspacePrefix
        self.uploadDirectory = uploadDirectory
        self.placesProgram = placesProgram
    }

    enum CodingKeys: String, CodingKey {
        case id, alias, sshHost, lanHost, port, user, pinnedHostKey, socketPath, execWeztermPath, workspacePrefix
        case uploadDirectory, placesProgram
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        alias = try c.decode(String.self, forKey: .alias)
        sshHost = try c.decode(String.self, forKey: .sshHost)
        lanHost = try c.decodeIfPresent(String.self, forKey: .lanHost)
        port = try c.decodeIfPresent(UInt16.self, forKey: .port) ?? Self.defaultPort
        user = try c.decode(String.self, forKey: .user)
        pinnedHostKey = try c.decodeIfPresent(String.self, forKey: .pinnedHostKey)
        socketPath = try c.decode(String.self, forKey: .socketPath)
        execWeztermPath = try c.decodeIfPresent(String.self, forKey: .execWeztermPath)
        workspacePrefix = try c.decodeIfPresent(String.self, forKey: .workspacePrefix)
        uploadDirectory = try c.decodeIfPresent(String.self, forKey: .uploadDirectory)
        placesProgram = try c.decodeIfPresent(String.self, forKey: .placesProgram)
    }

    /// Enough is filled in to try a connection; otherwise the Board shows "not set up".
    public var isSetUp: Bool {
        !sshHost.isEmpty && !user.isEmpty && !socketPath.isEmpty
    }

    /// True when `host`:`port` names this record's primary or LAN host.
    public func matches(host: String, port: UInt16) -> Bool {
        guard port == self.port else { return false }
        let wanted = Self.normalizedHostName(host)
        return [sshHost, lanHost].compactMap(\.self).contains { Self.normalizedHostName($0) == wanted }
    }

    static func normalizedHostName(_ name: String) -> String {
        var name = name.lowercased()
        while name.hasSuffix(".") { name.removeLast() }
        return name
    }
}

public enum HostRecordStoreError: Error, Equatable {
    case unreadable(String)
    case unwritable(String)
}

/// The persisted host records: one JSON file in Application Support, written atomically after
/// every change.
@MainActor
@Observable
public final class HostRecordStore {
    public private(set) var records: [HostRecord]
    @ObservationIgnored public let fileURL: URL
    /// Called with the records after every successful write (`HostRecordCloudSync` uploads them).
    @ObservationIgnored public var didCommit: (@MainActor ([HostRecord]) -> Void)?

    /// Loads `fileURL`; a missing file means no records.
    public init(fileURL: URL) throws {
        self.fileURL = fileURL
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            records = []
            return
        }
        do {
            records = try JSONDecoder().decode([HostRecord].self, from: Data(contentsOf: fileURL))
        } catch {
            throw HostRecordStoreError.unreadable(String(describing: error))
        }
    }

    /// `Application Support/iWez/hosts.json`.
    public nonisolated static func defaultFileURL() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        return base.appending(path: "iWez", directoryHint: .isDirectory).appending(path: "hosts.json")
    }

    public func record(id: UUID) -> HostRecord? {
        records.first { $0.id == id }
    }

    /// Replaces the record with the same id, or appends it.
    public func upsert(_ record: HostRecord) throws {
        var updated = records
        if let i = updated.firstIndex(where: { $0.id == record.id }) {
            updated[i] = record
        } else {
            updated.append(record)
        }
        try commit(updated)
    }

    public func remove(id: UUID) throws {
        try commit(records.filter { $0.id != id })
    }

    /// Replaces every record (a host list downloaded from iCloud).
    public func replaceAll(with updated: [HostRecord]) throws {
        try commit(updated)
    }

    /// Trust on first use (§6.3): pins `offered` to every record whose SSH or LAN host and port are
    /// the ones that offered it and which has no pinned key yet. Never pins to any other record,
    /// whatever a form is showing. Returns the ids of the records it pinned.
    @discardableResult
    public func pin(offered: String, host: String, port: UInt16) throws -> [UUID] {
        var updated = records
        var pinned: [UUID] = []
        for i in updated.indices where updated[i].pinnedHostKey == nil && updated[i].matches(host: host, port: port) {
            updated[i].pinnedHostKey = offered
            pinned.append(updated[i].id)
        }
        if !pinned.isEmpty { try commit(updated) }
        return pinned
    }

    /// Drops a record's pinned key, so its next connection asks again (after a deliberate host-key change).
    public func forgetPinnedHostKey(id: UUID) throws {
        var updated = records
        guard let i = updated.firstIndex(where: { $0.id == id }) else { return }
        updated[i].pinnedHostKey = nil
        try commit(updated)
    }

    private func commit(_ updated: [HostRecord]) throws {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(updated)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            throw HostRecordStoreError.unwritable(String(describing: error))
        }
        records = updated
        didCommit?(updated)
    }
}
