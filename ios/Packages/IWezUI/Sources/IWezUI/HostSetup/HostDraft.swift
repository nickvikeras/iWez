import Foundation
import IWezModel

/// The host setup form's editable values (§6.3). The pinned host key is not part of the draft: it
/// changes only through trust on first use (`HostRecordStore.pin`) or "forget".
public struct HostDraft: Sendable, Hashable {
    public static let socketPathPlaceholder = "/run/user/1000/wezterm/sock"

    public var alias = ""
    public var sshHost = ""
    public var lanHost = ""
    public var port = String(HostRecord.defaultPort)
    public var user = ""
    public var socketPath = ""
    /// The exec fallback is off unless turned on.
    public var execFallback = false
    public var execWeztermPath = ""
    public var workspacePrefix = ""
    /// Where pasted images are uploaded on the host (§10.5); empty uploads to
    /// `HostRecord.defaultUploadDirectory`.
    public var uploadDirectory = ""
    /// The host's places program (§7.12); empty turns places off.
    public var placesProgram = ""

    public init() {}

    public init(record: HostRecord) {
        alias = record.alias
        sshHost = record.sshHost
        lanHost = record.lanHost ?? ""
        port = String(record.port)
        user = record.user
        socketPath = record.socketPath
        execFallback = record.execWeztermPath != nil
        execWeztermPath = record.execWeztermPath ?? ""
        workspacePrefix = record.workspacePrefix ?? ""
        uploadDirectory = record.uploadDirectory ?? ""
        placesProgram = record.placesProgram ?? ""
    }

    public enum Problem: Sendable, Hashable, CustomStringConvertible {
        case missingAlias
        case badPort
        case missingWeztermPath
        /// The core accepts only absolute paths of `[A-Za-z0-9._/-]` without empty, `.` or `..` components.
        case badPath(field: String)
        /// The upload directory must be absolute (`/…`) or relative to the home directory (`~`,
        /// `~/…`), on one line.
        case badUploadDirectory
        /// The places program must be absolute (`/…`) or under the home directory (`~/…`), on one
        /// line (§7.12).
        case badPlacesProgram

        public var description: String {
            switch self {
            case .missingAlias: "Enter an alias."
            case .badPort: "The port must be a number from 1 to 65535."
            case .missingWeztermPath: "Enter the absolute path of wezterm on the host, or turn the exec fallback off."
            case let .badPath(field):
                "The \(field) must be an absolute path of letters, digits, '.', '_', '-' and '/', without empty, '.' or '..' parts."
            case .badUploadDirectory:
                "The image upload directory must start with '/' or '~/' (or be '~'), on one line, or be empty to use \(HostRecord.defaultUploadDirectory)."
            case .badPlacesProgram:
                "The places program must start with '/' or '~/', on one line, or be empty to turn places off."
            }
        }
    }

    /// Everything that stops the draft from being saved. Missing SSH host, user or socket path is
    /// allowed: the Board then shows the host as not set up.
    public var problems: [Problem] {
        var problems: [Problem] = []
        if trimmed(alias).isEmpty { problems.append(.missingAlias) }
        if parsedPort == nil { problems.append(.badPort) }
        if execFallback {
            let path = trimmed(execWeztermPath)
            if path.isEmpty {
                problems.append(.missingWeztermPath)
            } else if !Self.isCorePath(path) {
                problems.append(.badPath(field: "wezterm path"))
            }
            let socket = trimmed(socketPath)
            if !socket.isEmpty, !Self.isCorePath(socket) { problems.append(.badPath(field: "socket path")) }
        }
        if !Self.isUploadDirectory(uploadDirectory) { problems.append(.badUploadDirectory) }
        if !Self.isPlacesProgram(placesProgram) { problems.append(.badPlacesProgram) }
        return problems
    }

    /// The record to save, keeping `id` and the stored `pinnedHostKey`; nil while `problems` is not empty.
    public func record(id: UUID, pinnedHostKey: String?) -> HostRecord? {
        guard problems.isEmpty, let port = parsedPort else { return nil }
        return HostRecord(
            id: id,
            alias: trimmed(alias),
            sshHost: trimmed(sshHost),
            lanHost: nonEmpty(lanHost),
            port: port,
            user: trimmed(user),
            pinnedHostKey: pinnedHostKey,
            socketPath: trimmed(socketPath),
            execWeztermPath: execFallback ? nonEmpty(execWeztermPath) : nil,
            workspacePrefix: nonEmpty(workspacePrefix),
            uploadDirectory: nonEmpty(uploadDirectory),
            placesProgram: nonEmpty(placesProgram)
        )
    }

    /// The exact command the core runs for the exec fallback (§3.2, contracts §4), or nil while the
    /// fallback is off. Empty fields show as `<socket path>` / `<wezterm path>`.
    public var execCommand: String? {
        guard execFallback else { return nil }
        let socket = nonEmpty(socketPath) ?? "<socket path>"
        let wezterm = nonEmpty(execWeztermPath) ?? "<wezterm path>"
        return "env -u SSH_AUTH_SOCK WEZTERM_UNIX_SOCKET=\(socket) \(wezterm) cli --prefer-mux --no-auto-start proxy"
    }

    var parsedPort: UInt16? {
        guard let value = UInt16(trimmed(port)), value > 0 else { return nil }
        return value
    }

    /// Absolute, only `[A-Za-z0-9._/-]`, no `.` or `..` components: the core's rule for exec paths.
    static func isCorePath(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let allowed = path.unicodeScalars.allSatisfy { scalar in
            switch scalar {
            case "a"..."z", "A"..."Z", "0"..."9", ".", "_", "/", "-": true
            default: false
            }
        }
        guard allowed else { return false }
        return !path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    /// Empty (the default directory), or an absolute or `~`-relative path without line breaks (§10.5:
    /// the path is typed into the pane, so a line break would run a command).
    static func isUploadDirectory(_ value: String) -> Bool {
        let path = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return true }
        guard !path.contains(where: \.isNewline) else { return false }
        return path.hasPrefix("/") || path == "~" || path.hasPrefix("~/")
    }

    /// Empty (places off), or an absolute or `~/`-relative path of at most 4096 bytes without line
    /// breaks: the core's rule for the places program (§7.12).
    static func isPlacesProgram(_ value: String) -> Bool {
        let path = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return true }
        guard path.utf8.count <= 4096, !path.contains(where: { $0.isNewline || $0 == "\0" }) else { return false }
        return path.hasPrefix("/") || path.hasPrefix("~/")
    }

    private func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func nonEmpty(_ value: String) -> String? {
        let value = trimmed(value)
        return value.isEmpty ? nil : value
    }
}
