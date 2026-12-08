#if canImport(UIKit)
import IWezInput
import IWezModel
import SwiftUI

/// Settings (§7.2 item 4): hosts and their iCloud sync (§6.3), the key row, custom key mappings,
/// the accessory bar and saved commands (§6.6, §7.5, §7.11), the two prototype content gestures
/// (§7.3), the automatic resize to phone (§10.6), the app lock timeout, the PDU trace, and the
/// Debug screen.
struct SettingsView: View {
    let appLock: AppLock
    @Environment(HostDirectory.self) private var directory
    @Environment(AppRouter.self) private var router
    @Environment(InputSettings.self) private var inputSettings
    /// The key mapping the editor sheet shows.
    @State private var mappingDraft: KeyMappingDraft?
    /// The "replace the hosts on your other devices?" question is showing.
    @State private var confirmsCloudUpload = false
    @Environment(\.isCoveredByAppLock) private var isCovered

    var body: some View {
        @Bindable var settings = directory.settings
        Form {
            Section("Hosts") {
                ForEach(directory.records.records) { record in
                    NavigationLink(value: Route.hostSetup(record.id)) {
                        LabeledContent {
                            Text(verbatim: record.sshHost)
                        } label: {
                            Text(verbatim: record.alias)
                        }
                    }
                }
                Button("Add host") { router.push(.hostSetup(nil)) }
            }
            if let cloudSync = directory.cloudSync {
                Section {
                    Button("Upload this device's hosts to iCloud") { confirmsCloudUpload = true }
                        .accessibilityIdentifier("settings.uploadHostsToICloud")
                        .confirmationDialog(
                            "Replace the hosts on your other devices with this device's hosts?",
                            isPresented: $confirmsCloudUpload, titleVisibility: .visible
                        ) {
                            Button("Replace", role: .destructive) { cloudSync.uploadThisDevice() }
                        }
                } header: {
                    Text("iCloud")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if cloudSync.hasCloudList {
                            Text("Hosts sync through iCloud with your other devices signed in to the same account.")
                        } else {
                            Text("Nothing syncs yet. Upload from the device that has your hosts; your other devices then replace theirs with them.")
                        }
                        Text("Each device keeps its own SSH key: add this device's public key on every host.")
                        if let error = cloudSync.lastError {
                            Text(verbatim: error)
                        }
                    }
                }
            }
            KeyRowSettingsSection(input: inputSettings)
            KeyMappingsSettingsSection(input: inputSettings) { mappingDraft = $0 }
            AccessoryBarSettingsSections(input: inputSettings)
            SavedCommandsSettingsSection(input: inputSettings)
            Section {
                Toggle("Two-finger swipe changes tabs", isOn: $settings.twoFingerTabSwipe)
                    .accessibilityIdentifier("settings.twoFingerTabSwipe")
                Toggle("Pinch in to open the overview", isOn: $settings.pinchToOverview)
                    .accessibilityIdentifier("settings.pinchToOverview")
            } header: {
                Text("Gestures")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Swipe: works while the pane fits the width, not in full-size iPad windows; two fingers still scroll and pan.")
                    Text("Pinch: pinching in well past fit-width opens the workspace overview.")
                }
            }
            Section {
                Toggle("Resize to phone automatically", isOn: $settings.autoResizeToPhone)
                    .accessibilityIdentifier("settings.autoResizeToPhone")
            } header: {
                Text("Resize to phone")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("A pane you stay on for a second that is wider than the screen is resized to fit it, without asking, when it shows alone and is the active pane of a tab that is not zoomed. It gets its desktop size back when you leave it or the app.")
                    Text("Meanwhile the desktop shows the pane zoomed at that size, and some programs duplicate their output in the scrollback on every resize.")
                }
            }
            Section {
                Picker("Lock after", selection: $settings.appLockMinutes) {
                    ForEach(AppSettings.appLockMinuteChoices, id: \.self) { minutes in
                        Text(Self.lockChoice(minutes)).tag(minutes)
                    }
                }
            } header: {
                Text("App lock")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Face ID is asked at launch and after this long in the background.")
                    if appLock.isSkipped {
                        Text("App lock skipped (debug launch option).")
                    }
                    if let message = appLock.message {
                        Text(verbatim: message)
                    }
                }
            }
            Section {
                Toggle("PDU trace", isOn: $settings.pduTrace)
                    .onChange(of: settings.pduTrace) {
                        Task { await directory.tracingChanged() }
                    }
                NavigationLink("Debug", value: Route.debug)
            } header: {
                Text("Debug")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Writes every outgoing PDU to this run's trace file. Changing it reconnects every host.")
                    if directory.launchOptions.pduTrace {
                        Text("On for this run by launch option.")
                    }
                }
            }
        }
        .navigationTitle("Settings")
        .toolbar { EditButton() }
        .sheet(item: $mappingDraft.hidden(whileCovered: isCovered)) { draft in
            NavigationStack {
                KeyMappingEditor(
                    draft: draft,
                    mappings: inputSettings.keyMappings,
                    onSave: { mapping in
                        inputSettings.keyMappings = KeyMappingDraft.saving(mapping, into: inputSettings.keyMappings)
                    },
                    onDelete: { id in
                        inputSettings.keyMappings.removeAll { $0.id == id }
                    }
                )
            }
        }
    }

    static func lockChoice(_ minutes: Int) -> LocalizedStringKey {
        switch minutes {
        case 0: "Immediately"
        case 1: "1 minute"
        default: "\(minutes) minutes"
        }
    }
}
#endif
