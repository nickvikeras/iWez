import Foundation
@testable import IWezModel
import Testing

@MainActor
private final class FakeCloud: HostRecordCloudStorage {
    var values: [String: Data] = [:]
    var writes = 0
    func data(forKey key: String) -> Data? { values[key] }
    func set(_ data: Data?, forKey key: String) {
        writes += 1
        values[key] = data
    }
}

@MainActor
@Suite final class HostRecordCloudSyncTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "iwez-cloud-tests-\(UUID().uuidString)")

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func store(_ name: String) throws -> HostRecordStore {
        try HostRecordStore(fileURL: directory.appending(path: "\(name).json"))
    }

    @Test func nothingUploadsUntilADeviceUploadsExplicitly() throws {
        let cloud = FakeCloud()
        let records = try store("ipad")
        let sync = HostRecordCloudSync(records: records, cloud: cloud)
        try records.upsert(Fixture.record(id: UUID()))
        #expect(cloud.writes == 0)
        #expect(!sync.hasCloudList)

        sync.uploadThisDevice()
        #expect(sync.hasCloudList)
        var edited = try #require(records.records.first)
        edited.alias = "renamed"
        try records.upsert(edited)
        let uploaded = try JSONDecoder().decode([HostRecord].self, from: #require(cloud.values[HostRecordCloudSync.cloudKey]))
        #expect(uploaded == [edited])
    }

    @Test func downloadedListReplacesThisDevicesRecordsWithoutUploadingItBack() throws {
        let cloud = FakeCloud()
        let phone = try store("phone")
        try phone.upsert(Fixture.record(id: UUID()))
        HostRecordCloudSync(records: phone, cloud: cloud).uploadThisDevice()

        let ipad = try store("ipad")
        try ipad.upsert(HostRecord(alias: "stale", sshHost: "old.example", user: "alice", socketPath: "/tmp/sock"))
        let sync = HostRecordCloudSync(records: ipad, cloud: cloud)
        var replaced = 0
        sync.recordsReplaced = { replaced += 1 }
        let writesBefore = cloud.writes
        #expect(sync.cloudChanged())

        #expect(ipad.records == phone.records)
        #expect(try store("ipad").records == phone.records)
        #expect(replaced == 1)
        #expect(cloud.writes == writesBefore)
        #expect(!sync.cloudChanged())
        #expect(replaced == 1)
    }

    @Test func unreadableCloudListIsNeitherAdoptedNorOverwrittenByALocalChange() throws {
        let cloud = FakeCloud()
        let newer = Data(#"[{"future":true}]"#.utf8)
        cloud.values[HostRecordCloudSync.cloudKey] = newer
        let records = try store("ipad")
        let local = Fixture.record(id: UUID())
        try records.upsert(local)
        let sync = HostRecordCloudSync(records: records, cloud: cloud)

        #expect(!sync.cloudChanged())
        #expect(records.records == [local])
        #expect(sync.lastError != nil)
        try records.upsert(Fixture.record(id: UUID()))
        #expect(cloud.values[HostRecordCloudSync.cloudKey] == newer)
    }
}
