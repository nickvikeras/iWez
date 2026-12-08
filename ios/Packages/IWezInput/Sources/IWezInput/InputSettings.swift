import Foundation
import Observation

/// Persisted input settings (§6.6, §7.5, §7.11): the key row, the custom key mappings, the
/// accessory bar and the saved commands. Stored as JSON in the injected `UserDefaults`; a value
/// that fails to decode reads as the default.
@MainActor
@Observable
public final class InputSettings {
    public static let keyRowKey = "iwez.input.keyRow"
    public static let keyMappingsKey = "iwez.input.keyMappings"
    public static let accessoryBarKey = "iwez.input.accessoryBar"
    public static let savedCommandsKey = "iwez.input.savedCommands"

    @ObservationIgnored private let defaults: UserDefaults
    /// Inside ``withRunScopedChanges(_:)``: changes hold for this process only and are not written
    /// to `defaults`.
    @ObservationIgnored private var runScoped = false

    public var keyRow: KeyRowConfiguration {
        didSet { store(keyRow, forKey: Self.keyRowKey) }
    }

    /// Custom key mappings; none by default.
    public var keyMappings: [KeyMapping] {
        didSet { store(keyMappings, forKey: Self.keyMappingsKey) }
    }

    public var accessoryBar: AccessoryBarConfiguration {
        didSet { store(accessoryBar, forKey: Self.accessoryBarKey) }
    }

    /// Saved commands (§7.11); none by default.
    public var savedCommands: [SavedCommand] {
        didSet { store(savedCommands, forKey: Self.savedCommandsKey) }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        keyRow = Self.load(KeyRowConfiguration.self, from: defaults, forKey: Self.keyRowKey) ?? .default
        keyMappings = Self.load([KeyMapping].self, from: defaults, forKey: Self.keyMappingsKey) ?? []
        accessoryBar = Self.load(AccessoryBarConfiguration.self, from: defaults, forKey: Self.accessoryBarKey) ?? .default
        savedCommands = Self.load([SavedCommand].self, from: defaults, forKey: Self.savedCommandsKey) ?? []
    }

    /// Restores the default key row (keys and visibility).
    public func resetKeyRow() {
        keyRow = .default
    }

    /// Restores the default accessory bar (keys, groups and swipe-up alternates).
    public func resetAccessoryBar() {
        accessoryBar = .default
    }

    /// Runs `body` with every input setting scoped to it: what it changes takes effect in this
    /// process (the screens read it as they read Settings) but is never saved, and every setting
    /// gets back the value it had, however `body` ends. An agent-run exercise seeds its saved
    /// command this way, so a run, even one cut short, never changes the user's settings.
    public func withRunScopedChanges<Value>(_ body: @MainActor () async throws -> Value) async rethrows -> Value {
        let saved = (keyRow, keyMappings, accessoryBar, savedCommands)
        let outer = runScoped
        runScoped = true
        defer {
            (keyRow, keyMappings, accessoryBar, savedCommands) = saved
            runScoped = outer
        }
        return try await body()
    }

    private func store<Value: Encodable>(_ value: Value, forKey key: String) {
        guard !runScoped else { return }
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }

    private static func load<Value: Decodable>(
        _ type: Value.Type,
        from defaults: UserDefaults,
        forKey key: String
    ) -> Value? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
