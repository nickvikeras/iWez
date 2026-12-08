#if canImport(UIKit)
import IWezModel
import SwiftUI

/// Host-key rows under a host's header (§6.3): the trust-on-first-use question, or the hard stop
/// for a changed key. Other chips need no row, so callers include this view only when `isNeeded`
/// is true: a List makes a (blank) row of any view it is given.
struct HostPromptRows: View {
    let chip: HostChip

    static func isNeeded(for chip: HostChip) -> Bool {
        switch chip {
        case .hostKeyUnknown, .hostKeyMismatch: true
        default: false
        }
    }

    var body: some View {
        switch chip {
        case let .hostKeyUnknown(endpointHost, port, offered):
            TrustHostKeyRow(offered: offered, host: endpointHost, port: port)
        case let .hostKeyMismatch(endpointHost, port, expected, offered):
            HostKeyMismatchView(host: endpointHost, port: port, expected: expected, offered: offered)
        default:
            EmptyView()
        }
    }
}

/// "Trust SHA256:… offered by host:port?" Trusting pins the key only to the records for the host
/// and port that offered it (`HostRecordStore.pin`), then reconnects them.
struct TrustHostKeyRow: View {
    let offered: String
    let host: String
    let port: UInt16
    @Environment(HostDirectory.self) private var directory
    @State private var error: String?
    @State private var isWorking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: BoardText.trustQuestion(offered: offered, host: host, port: port))
                .font(.callout)
                .textSelection(.enabled)
            Text("Compare it with `ssh-keygen -lf` on the host before trusting it.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Trust") {
                Task { await trust() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isWorking)
            if let error {
                Text(verbatim: error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(.vertical, 4)
    }

    private func trust() async {
        isWorking = true
        defer { isWorking = false }
        do {
            let pinned = try directory.records.pin(offered: offered, host: host, port: port)
            if pinned.isEmpty {
                error = "No host record for \(BoardText.endpoint(host: host, port: port)) is waiting for a host key."
                return
            }
            error = nil
            await directory.recordsChanged()
        } catch {
            self.error = String(describing: error)
        }
    }
}

/// The hard stop for a changed host key (§6.3): expected and offered fingerprints, no way to
/// trust the new key from here.
struct HostKeyMismatchView: View {
    let host: String
    let port: UInt16
    let expected: String
    let offered: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text(verbatim: BoardText.mismatchMessage(host: host, port: port))
                    .font(.callout.weight(.semibold))
            } icon: {
                Image(systemName: "exclamationmark.octagon.fill")
                    .foregroundStyle(.red)
            }
            LabeledContent("Expected") {
                Text(verbatim: expected).font(.caption.monospaced())
            }
            LabeledContent("Offered") {
                Text(verbatim: offered).font(.caption.monospaced())
            }
            Text("If the host's key changed on purpose, forget the pinned key in host setup.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .textSelection(.enabled)
        .padding(.vertical, 4)
        .listRowBackground(Color.red.opacity(0.12))
    }
}
#endif
