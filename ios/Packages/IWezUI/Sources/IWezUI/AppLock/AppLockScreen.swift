#if canImport(UIKit)
import SwiftUI

/// The opaque cover over the app's content while it is locked or concealed (§6.3), through
/// `AppLockCover`: nothing of the content shows through it.
struct AppLockScreen: View {
    let lock: AppLock

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.fill")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("iWez is locked")
                .font(.title3.weight(.semibold))
            if lock.state == .locked {
                Button("Unlock") {
                    Task { await lock.unlock() }
                }
                .buttonStyle(.borderedProminent)
            }
            if let message = lock.message, lock.state == .locked {
                Text(verbatim: message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground))
    }
}
#endif
