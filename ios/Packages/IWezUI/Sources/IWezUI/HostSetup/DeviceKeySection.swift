#if canImport(UIKit)
import IWezModel
import SwiftUI
import UIKit

/// The device key (§6.3): its kind and the `authorized_keys` line with Copy, Share and a QR code.
struct DeviceKeySection: View {
    let deviceKey: Result<DeviceKey, any Error>
    @Environment(\.displayScale) private var displayScale
    @State private var copied = false

    var body: some View {
        Section {
            switch deviceKey {
            case let .success(key):
                let line = key.authorizedKeysLine()
                LabeledContent("Kind", value: key.kind.label)
                CharacterWrappedText(text: line)
                    .accessibilityLabel(line)
                HStack {
                    Button {
                        UIPasteboard.general.string = line
                        copied = true
                    } label: {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    Spacer()
                    ShareLink(item: line) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                }
                .buttonStyle(.borderless)
                if let qr = QRCode.image(for: line) {
                    Image(decorative: qr, scale: displayScale)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 260)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("QR code of the authorized_keys line")
                }
            case let .failure(error):
                Text(verbatim: String(describing: error))
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        } header: {
            Text("This device's key")
        } footer: {
            Text("Add this line to `~/.ssh/authorized_keys` on the host.")
        }
    }
}
#endif
