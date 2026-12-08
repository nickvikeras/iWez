import Foundation
import Observation

/// Where ``HostRecordCloudSync`` keeps the host list: `NSUbiquitousKeyValueStore.default` in the
/// app.
@MainActor
public protocol HostRecordCloudStorage: AnyObject {
    func data(forKey key: String) -> Data?
    func set(_ data: Data?, forKey key: String)
}

extension NSUbiquitousKeyValueStore: HostRecordCloudStorage {}

/// Keeps the host records the same on every device signed in to the same iCloud account (§6.3),
/// through iCloud key-value storage. The whole list is one value, ``cloudKey``; the last device to
/// write it wins.
///
/// - Nothing leaves a device until iCloud holds a list: ``uploadThisDevice()`` (Settings) puts it
///   there, and every other device then replaces its own hosts with it.
/// - Once iCloud holds a list, every local change (host setup, trust on first use, "forget")
///   uploads the whole list, and every downloaded list replaces this device's records.
/// - A list this build cannot decode (written by a newer build) is neither adopted nor
///   overwritten by a local change.
@MainActor
@Observable
public final class HostRecordCloudSync {
    public static let cloudKey = "hostRecords.v1"

    /// iCloud holds a host list, so this device's changes upload.
    public private(set) var hasCloudList = false
    /// The last download or upload problem, for Settings; nil after a success.
    public private(set) var lastError: String?
    /// Called after a downloaded list replaced this device's records.
    @ObservationIgnored public var recordsReplaced: (@MainActor () -> Void)?

    @ObservationIgnored private let records: HostRecordStore
    @ObservationIgnored private let cloud: any HostRecordCloudStorage

    public init(records: HostRecordStore, cloud: any HostRecordCloudStorage) {
        self.records = records
        self.cloud = cloud
        records.didCommit = { [weak self] list in self?.upload(list, isExplicit: false) }
    }

    /// Call at launch and whenever iCloud reports a change: replaces this device's records with
    /// iCloud's list when they differ. Returns true when it replaced them.
    @discardableResult
    public func cloudChanged() -> Bool {
        guard let data = cloud.data(forKey: Self.cloudKey) else {
            hasCloudList = false
            return false
        }
        hasCloudList = true
        let downloaded: [HostRecord]
        do {
            downloaded = try JSONDecoder().decode([HostRecord].self, from: data)
        } catch {
            lastError = "The host list in iCloud cannot be read: \(error)"
            return false
        }
        lastError = nil
        guard downloaded != records.records else { return false }
        do {
            try records.replaceAll(with: downloaded)
        } catch {
            lastError = "The host list from iCloud cannot be saved: \(error)"
            return false
        }
        recordsReplaced?()
        return true
    }

    /// Makes this device's hosts the list in iCloud; every other device replaces its hosts with it.
    public func uploadThisDevice() {
        upload(records.records, isExplicit: true)
    }

    /// A local change uploads only over a readable list already in iCloud; an explicit upload
    /// (Settings) also starts the list or replaces an unreadable one.
    private func upload(_ list: [HostRecord], isExplicit: Bool) {
        if let current = cloud.data(forKey: Self.cloudKey) {
            let decoded = try? JSONDecoder().decode([HostRecord].self, from: current)
            if decoded == list { return }
            if decoded == nil, !isExplicit { return }
        } else if !isExplicit {
            return
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            cloud.set(try encoder.encode(list), forKey: Self.cloudKey)
            hasCloudList = true
            lastError = nil
        } catch {
            lastError = "The host list cannot be uploaded: \(error)"
        }
    }
}
