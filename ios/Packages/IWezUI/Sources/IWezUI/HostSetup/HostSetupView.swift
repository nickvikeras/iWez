#if canImport(UIKit)
import IWezModel
import SwiftUI

/// Host setup (§6.3, §7.2 item 4): the device key, the host record form, the pinned host key with
/// "forget", "test connection", save and delete.
struct HostSetupView: View {
    let deviceKey: Result<DeviceKey, any Error>
    /// The record being edited; a new host gets its id when the screen first appears.
    @State private var recordID: UUID

    @Environment(HostDirectory.self) private var directory
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isCoveredByAppLock) private var isCovered
    @State private var draft: HostDraft
    @State private var test: TestState = .idle
    @State private var error: String?
    @State private var confirmingDelete = false
    @State private var confirmingForget = false

    enum TestState: Equatable {
        case idle
        case running
        case finished(TestResult)
    }

    /// `record` is the stored record for `hostID`, or nil for a new host.
    init(hostID: UUID?, record: HostRecord?, deviceKey: Result<DeviceKey, any Error>) {
        self.deviceKey = deviceKey
        _recordID = State(initialValue: record?.id ?? hostID ?? UUID())
        _draft = State(initialValue: record.map(HostDraft.init(record:)) ?? HostDraft())
    }

    /// Not saved yet.
    private var isNew: Bool {
        directory.records.record(id: recordID) == nil
    }

    private var pinnedHostKey: String? {
        directory.records.record(id: recordID)?.pinnedHostKey
    }

    var body: some View {
        Form {
            DeviceKeySection(deviceKey: deviceKey)
            hostSection
            hostKeySection
            muxSection
            Section {
                TitledField("Workspace prefix", text: $draft.workspacePrefix, prompt: "devhost:")
            } header: {
                Text("Workspaces")
            } footer: {
                Text("Hidden from workspace names that start with it.")
            }
            Section {
                TitledField("Image upload directory", text: $draft.uploadDirectory, prompt: HostRecord.defaultUploadDirectory)
            } header: {
                Text("Image paste")
            } footer: {
                Text("Images you paste into a pane upload to this directory over the host's SSH connection, then the file's path is typed into the pane. Leave it empty to use \(HostRecord.defaultUploadDirectory).")
            }
            Section {
                TitledField("Places program", text: $draft.placesProgram, prompt: "~/bin/places")
            } header: {
                Text("Places")
            } footer: {
                Text("A program on the host that lists the workspaces and tabs you can open there, and commands that create new ones, for the palette. It runs with no arguments over the host's SSH connection. Leave it empty to turn places off.")
            }
            testSection
            if !draft.problems.isEmpty || error != nil {
                Section {
                    ForEach(draft.problems, id: \.self) { problem in
                        Text(verbatim: problem.description).foregroundStyle(.red)
                    }
                    if let error {
                        Text(verbatim: error).foregroundStyle(.red)
                    }
                }
            }
            if !isNew {
                Section {
                    Button("Delete host", role: .destructive) { confirmingDelete = true }
                }
            }
        }
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .navigationTitle(isNew ? "New host" : draft.alias)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    Task {
                        if await save() { dismiss() }
                    }
                }
                .disabled(!draft.problems.isEmpty)
            }
        }
        .confirmationDialog(
            "Delete \(draft.alias)?", isPresented: $confirmingDelete.hidden(whileCovered: isCovered), titleVisibility: .visible
        ) {
            Button("Delete host", role: .destructive) { Task { await delete() } }
        }
        .confirmationDialog(
            "Forget the pinned host key?", isPresented: $confirmingForget.hidden(whileCovered: isCovered),
            titleVisibility: .visible
        ) {
            Button("Forget", role: .destructive) { Task { await forget() } }
        } message: {
            Text("The next connection asks you to trust the key the host offers.")
        }
    }

    private var hostSection: some View {
        Section("Host") {
            TitledField("Alias", text: $draft.alias, prompt: "devhost")
            TitledField("SSH host (MagicDNS)", text: $draft.sshHost, prompt: "devhost.tail1234.ts.net", keyboard: .URL)
            TitledField("LAN fallback host", text: $draft.lanHost, prompt: "optional", keyboard: .URL)
            TitledField("Port", text: $draft.port, prompt: String(HostRecord.defaultPort), keyboard: .numberPad)
            TitledField("User", text: $draft.user, prompt: "alice")
        }
    }

    private var hostKeySection: some View {
        Section {
            if let pinned = pinnedHostKey {
                Text(verbatim: pinned)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .accessibilityLabel("Pinned host key: \(pinned)")
                Button("Forget", role: .destructive) { confirmingForget = true }
            } else {
                Text("Not pinned yet: the first connection asks you to trust the host's key.")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Pinned host key")
        }
    }

    private var muxSection: some View {
        Section {
            TitledField("Mux socket path", text: $draft.socketPath, prompt: HostDraft.socketPathPlaceholder)
            Toggle("Exec fallback", isOn: $draft.execFallback)
            if draft.execFallback {
                TitledField("Exec fallback: wezterm path on the host", text: $draft.execWeztermPath, prompt: "/usr/bin/wezterm")
                if let command = draft.execCommand {
                    Text(verbatim: command)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
            }
        } header: {
            Text("Mux")
        } footer: {
            Text("The exec fallback runs the command above over SSH when the socket cannot be opened directly.")
        }
    }

    private var testSection: some View {
        Section("Test connection") {
            Button {
                Task { await runTest() }
            } label: {
                HStack {
                    Text("Test connection")
                    if test == .running {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(test == .running || testRecord == nil)
            if case let .finished(result) = test {
                TestResultView(result: result) { offered, host, port in
                    Task { await trustFromTest(offered: offered, host: host, port: port) }
                }
            }
        }
    }

    /// The draft as a record to test, when it is complete enough to connect.
    private var testRecord: HostRecord? {
        guard let record = draft.record(id: recordID, pinnedHostKey: pinnedHostKey), record.isSetUp else { return nil }
        return record
    }

    private func runTest() async {
        guard let record = testRecord else { return }
        test = .running
        test = .finished(await directory.testConnection(record))
    }

    @discardableResult
    private func save() async -> Bool {
        guard let record = draft.record(id: recordID, pinnedHostKey: pinnedHostKey) else { return false }
        do {
            try directory.records.upsert(record)
            error = nil
            await directory.recordsChanged()
            return true
        } catch {
            self.error = String(describing: error)
            return false
        }
    }

    /// Trust on first use from a test result: saves the draft, then pins the key only to the
    /// records of the host and port that offered it, and tests again.
    private func trustFromTest(offered: String, host: String, port: UInt16) async {
        guard await save() else { return }
        do {
            let pinned = try directory.records.pin(offered: offered, host: host, port: port)
            if !pinned.contains(recordID) {
                error = "\(BoardText.endpoint(host: host, port: port)) is not this host's SSH or LAN host and port, so its key was not pinned here."
            }
            if !pinned.isEmpty { await directory.recordsChanged() }
        } catch {
            self.error = String(describing: error)
            return
        }
        await runTest()
    }

    private func forget() async {
        do {
            try directory.records.forgetPinnedHostKey(id: recordID)
            error = nil
            await directory.recordsChanged()
        } catch {
            self.error = String(describing: error)
        }
    }

    private func delete() async {
        do {
            try directory.records.remove(id: recordID)
            await directory.recordsChanged()
            dismiss()
        } catch {
            self.error = String(describing: error)
        }
    }
}

/// A host setup text field with its title always shown above it and read by VoiceOver.
struct TitledField: View {
    let title: String
    @Binding var text: String
    let prompt: String
    var keyboard: UIKeyboardType = .default

    init(_ title: String, text: Binding<String>, prompt: String, keyboard: UIKeyboardType = .default) {
        self.title = title
        _text = text
        self.prompt = prompt
        self.keyboard = keyboard
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(title, text: $text, prompt: Text(verbatim: prompt))
                .keyboardType(keyboard)
                .accessibilityLabel(title)
        }
    }
}

/// A test connection's result; an unknown key offers "Trust and save" for the offering host/port.
struct TestResultView: View {
    let result: TestResult
    let trust: @MainActor (_ offered: String, _ host: String, _ port: UInt16) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(verbatim: DebugText.testResult(result))
                    .font(.callout)
                    .textSelection(.enabled)
            } icon: {
                Image(systemName: icon.name).foregroundStyle(icon.color)
            }
            if case let .hostKeyUnknown(host, port, offered) = result {
                Button("Trust and save") { trust(offered, host, port) }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var icon: (name: String, color: Color) {
        switch result {
        case .ok: ("checkmark.circle.fill", .green)
        case .hostKeyUnknown: ("questionmark.circle.fill", .orange)
        case .hostKeyMismatch: ("exclamationmark.octagon.fill", .red)
        case .codecMismatch, .failed: ("xmark.circle.fill", .red)
        }
    }
}
#endif
