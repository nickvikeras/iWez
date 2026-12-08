#if canImport(UIKit)
import IWezModel
import SwiftUI

/// The Debug screen (§6.1, §7.2): versions, the ingest meter per host (§4.5), the PDU trace
/// (§4.3), and the log of SSH events, warnings, states and resume outcomes.
struct DebugView: View {
    let appInfo: AppInfo
    @Environment(HostDirectory.self) private var directory

    var body: some View {
        List {
            VersionsSection(appInfo: appInfo)
            IngestSection()
            PDUTraceSection()
            LogSection()
        }
        .navigationTitle("Debug")
    }
}

private struct VersionsSection: View {
    let appInfo: AppInfo
    @Environment(HostDirectory.self) private var directory

    var body: some View {
        let hosts = directory.stores.hosts
        Section("Versions") {
            LabeledContent("iWez", value: "\(appInfo.appVersion) (\(appInfo.build))")
            VStack(alignment: .leading, spacing: 2) {
                Text("Core").font(.caption).foregroundStyle(.secondary)
                Text(verbatim: appInfo.coreInfo).font(.caption.monospaced())
            }
            ForEach(hosts.order, id: \.self) { id in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: hosts.status(of: id)?.alias ?? "").font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: DebugText.versions(of: hosts.status(of: id)?.state) ?? hosts.chip(for: id).label)
                        .font(.caption.monospaced())
                }
            }
        }
        .textSelection(.enabled)
    }
}

/// Bytes/s, messages/s, TCP bytes/s and the top panes, per host (§4.5).
private struct IngestSection: View {
    @Environment(HostDirectory.self) private var directory

    var body: some View {
        let stores = directory.stores
        Section("Ingest") {
            ForEach(stores.hosts.order, id: \.self) { id in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: stores.hosts.status(of: id)?.alias ?? "").font(.subheadline.weight(.semibold))
                    if let sample = stores.ingest.latest[id] {
                        Text(verbatim: [
                            DebugText.rate(bytesPerSecond: sample.bytesPerS),
                            DebugText.messageRate(sample.messagesPerS),
                            "TCP " + DebugText.rate(bytesPerSecond: sample.tcpBytesPerS),
                        ].joined(separator: " · "))
                        .font(.caption.monospaced())
                        ForEach(sample.topPanes, id: \.pane) { top in
                            HStack {
                                Text(verbatim: name(of: PaneRef(host: id, pane: top.pane)))
                                    .lineLimit(1)
                                Spacer()
                                Text(verbatim: DebugText.rate(bytesPerSecond: top.bytesPerS))
                                    .monospacedDigit()
                            }
                            .font(.caption)
                        }
                    } else {
                        Text("No sample yet.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func name(of pane: PaneRef) -> String {
        guard let location = directory.stores.model.location(of: pane) else { return "pane \(pane.pane)" }
        return "\(location.workspace.name) › \(location.tab.name) · \(location.pane.title)"
    }
}

/// This run's trace file: state, path, share, and its tail refreshed every 2 s.
private struct PDUTraceSection: View {
    @Environment(HostDirectory.self) private var directory
    @State private var tail: [String]?

    var body: some View {
        let url = URL(filePath: directory.tracePath)
        Section {
            LabeledContent("Tracing", value: directory.isTracing ? "on" : "off")
            Text(verbatim: directory.tracePath)
                .font(.caption.monospaced())
                .textSelection(.enabled)
            if tail != nil {
                ShareLink(item: url) {
                    Label("Share trace", systemImage: "square.and.arrow.up")
                }
            }
            if let tail {
                ScrollView(.horizontal) {
                    Text(verbatim: tail.isEmpty ? "(empty)" : tail.joined(separator: "\n"))
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                }
            } else {
                Text("No trace file this run.").font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("PDU trace")
        }
        .task {
            while !Task.isCancelled {
                tail = DebugText.tail(of: url, maxLines: 40)
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

/// SSH events, warnings, states and resume outcomes, newest first; launch option problems first.
private struct LogSection: View {
    @Environment(HostDirectory.self) private var directory

    var body: some View {
        let stores = directory.stores
        Section("Log") {
            ForEach(directory.launchOptions.problems, id: \.self) { problem in
                Text(verbatim: "launch option: \(problem)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.orange)
            }
            ForEach(stores.ingest.log.reversed()) { entry in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "\(entry.date.formatted(date: .omitted, time: .standard)) \(stores.hosts.status(of: entry.host)?.alias ?? "") \(Self.kind(entry.kind))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(verbatim: entry.message)
                        .font(.caption.monospaced())
                        .foregroundStyle(entry.kind == .warning ? Color.orange : Color.primary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    static func kind(_ kind: IngestStore.LogEntry.Kind) -> String {
        switch kind {
        case .state: "state"
        case .resume: "resume"
        case .ssh: "ssh"
        case .warning: "warning"
        }
    }
}
#endif
