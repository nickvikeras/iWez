#if canImport(UIKit)
import UIKit

extension PasteboardImage {
    /// The first image on `pasteboard` (§10.5, `choose(itemTypes:data:)`); nil when the pasteboard
    /// holds no image. Reads the items' type lists, then only the bytes of the chosen type, never
    /// every representation (`UIPasteboard.items`). Only a system paste action (Cmd+V, the edit
    /// menu's Paste) reads without the system asking for permission; anywhere else iOS asks each
    /// time, and a refusal reads as no image, so every other entry point is a system paste control
    /// that hands over item providers (`load(from:)`).
    @MainActor
    static func read(from pasteboard: UIPasteboard = .general) -> PasteboardImage? {
        guard pasteboard.hasImages else { return nil }
        let count = pasteboard.numberOfItems
        guard count > 0 else { return nil }
        let itemTypes = pasteboard.types(forItemSet: IndexSet(integersIn: 0..<count)) ?? []
        return choose(itemTypes: itemTypes) { item, type in
            pasteboard.data(forPasteboardType: type, inItemSet: IndexSet(integer: item))?.first
        }
    }

    /// The first image the item providers of a system paste control hold, chosen as `read(from:)`
    /// chooses (`candidates(itemTypes:)`), loading only the chosen type's bytes; nil when none
    /// gives an image's bytes.
    static func load(from providers: [NSItemProvider]) async -> PasteboardImage? {
        let itemTypes = providers.map(\.registeredTypeIdentifiers)
        for candidate in candidates(itemTypes: itemTypes) {
            let provider = providers[candidate.item]
            let bytes: Data? = await withCheckedContinuation { continuation in
                _ = provider.loadDataRepresentation(forTypeIdentifier: candidate.type) { data, _ in
                    continuation.resume(returning: data)
                }
            }
            if let bytes, !bytes.isEmpty { return candidate.image(bytes) }
        }
        return nil
    }

    /// The image to upload, with any encoding done in a detached task off the main thread.
    func encoded() async -> PastedImage? {
        if case let .kept(image) = self { return image }
        return await Task.detached(priority: .userInitiated) {
            self.pastedImage(encode: PasteboardImage.encode)
        }.value
    }
}

extension ImagePasteController {
    /// Cmd+V and the edit menu's Paste with an image and no text on the pasteboard (§10.5): reads
    /// it now, inside the paste action, encodes it off the main thread when needed, and pastes it
    /// into the pane focused now.
    func pasteFromPasteboard() {
        let found = PasteboardImage.read()
        paste(loading: { await found?.encoded() })
    }

    /// The pane menu's paste control (§10.5): the image in `providers`, loaded and encoded off the
    /// main thread, into the pane focused now.
    func paste(from providers: [NSItemProvider]) {
        let pasted = PastedProviders(providers: providers)
        paste(loading: { await PasteboardImage.load(from: pasted.providers)?.encoded() })
    }
}

/// A paste control's item providers, handed to the task that loads them. `NSItemProvider` loads
/// its representations from any thread, so the providers may cross into that task.
private struct PastedProviders: @unchecked Sendable {
    let providers: [NSItemProvider]
}
#endif
