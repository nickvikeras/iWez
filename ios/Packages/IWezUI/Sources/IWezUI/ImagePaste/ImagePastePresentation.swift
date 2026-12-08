#if canImport(UIKit)
import SwiftUI

extension View {
    /// Image paste on the terminal screen (§10.5): a small banner while an upload runs, and an
    /// alert when an image paste did not happen. `afterDismiss` runs once the alert closes.
    func imagePastePresentation(_ imagePaste: ImagePasteController, afterDismiss: @escaping @MainActor () -> Void) -> some View {
        modifier(ImagePastePresentation(imagePaste: imagePaste, afterDismiss: afterDismiss))
    }
}

private struct ImagePastePresentation: ViewModifier {
    let imagePaste: ImagePasteController
    let afterDismiss: @MainActor () -> Void
    @Environment(\.isCoveredByAppLock) private var isCovered

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if imagePaste.isUploading {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Uploading image…")
                            .font(.footnote)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.top, 8)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("terminal.imageUpload")
                    .transition(.opacity)
                }
            }
            .animation(.default, value: imagePaste.isUploading)
            .alert(
                imagePaste.problem?.title ?? "",
                isPresented: Binding(
                    get: { imagePaste.problem != nil },
                    set: { if !$0 { imagePaste.problem = nil } }
                ).hidden(whileCovered: isCovered),
                presenting: imagePaste.problem
            ) { _ in
                Button("OK", role: .cancel) { imagePaste.problem = nil }
            } message: { problem in
                Text(verbatim: problem.message)
            }
            .onChange(of: imagePaste.problem == nil) { _, answered in
                if answered { afterDismiss() }
            }
    }
}
#endif
