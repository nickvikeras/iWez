import Foundation
import IWezModel
import Observation

/// Image paste for one terminal screen (DESIGN §10.5): uploads a pasted image into the upload
/// directory of the pane's host (`HostRecord.defaultUploadDirectory` unless one is set), over the
/// host's SSH connection, then types the uploaded file's path into the pane as a paste
/// (`SendPaste`), under the armed grant when input is armed for the pane and a one-shot grant
/// otherwise, like the key row (§6.6). A path that could not be typed is named in the alert, so
/// the user can type it.
@MainActor
@Observable
final class ImagePasteController {
    /// Why an image paste did not happen, for an alert.
    enum Problem: Identifiable, Hashable, Sendable {
        /// The pasteboard holds no image.
        case noImage
        /// The host is not live.
        case notLive(host: String)
        /// The upload failed; the core's message.
        case uploadFailed(message: String)
        /// The image was uploaded to `path`, but the path could not be typed into the pane
        /// (another window types into it, §7.7, or the host stopped being live).
        case notTyped(path: String)

        var id: Self { self }

        var title: String {
            switch self {
            case .noImage: "No image to paste"
            case .notLive: "Host not connected"
            case .uploadFailed: "Image upload failed"
            case .notTyped: "Image uploaded, path not typed"
            }
        }

        var message: String {
            switch self {
            case .noImage:
                "The clipboard holds no image."
            case let .notLive(host):
                "\(host) is not connected, so the image cannot be uploaded."
            case let .uploadFailed(message):
                message
            case let .notTyped(path):
                "The image is at \(path) on the host, but its path could not be typed into the pane: "
                    + "another window is typing there, or the host is not connected."
            }
        }
    }

    /// Uploads started and not finished.
    private(set) var uploadsInFlight = 0
    /// The latest image paste that did not happen, until the alert is dismissed.
    var problem: Problem?
    /// The absolute path on the host of the latest image uploaded, nil before the first.
    private(set) var lastUploadedPath: String?

    /// The upload directory of a host.
    @ObservationIgnored var uploadDirectory: @MainActor (UUID) -> String = { _ in HostRecord.defaultUploadDirectory }
    @ObservationIgnored private let input: TerminalInputController
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let fileSuffix: @Sendable () -> UInt16

    /// - Parameters:
    ///   - input: The screen's input: the focused pane, the host's commands and the paste.
    ///   - now: The clock that names uploaded files.
    ///   - fileSuffix: The random part of an uploaded file's name.
    init(
        input: TerminalInputController, now: @escaping @Sendable () -> Date = { Date() },
        fileSuffix: @escaping @Sendable () -> UInt16 = { UInt16.random(in: .min ... .max) }
    ) {
        self.input = input
        self.now = now
        self.fileSuffix = fileSuffix
    }

    var isUploading: Bool { uploadsInFlight > 0 }

    /// Pastes `image` (nil: the pasteboard had none) into the focused pane: uploads it, then
    /// types its path into that pane, even if the screen shows another pane by then.
    func paste(_ image: PastedImage?) async {
        guard let pane = input.focusedPane else { return }
        await paste(image, to: pane)
    }

    /// Pastes the image `load` gives (nil: none) into the pane focused now, as `paste(_:)` does.
    /// The load (the pasteboard image's PNG encoding, off the main thread) counts as in flight,
    /// and a pane switch meanwhile does not change where the image goes. When the pane's host is
    /// not live, nothing is loaded and the alert says so at once.
    func paste(loading load: @escaping @Sendable () async -> PastedImage?) {
        guard let pane = input.focusedPane else { return }
        if case let .unavailable(unavailable) = uploadTarget(for: pane) {
            problem = unavailable
            return
        }
        uploadsInFlight += 1
        Task {
            let image = await load()
            uploadsInFlight -= 1
            await paste(image, to: pane)
        }
    }

    private func paste(_ image: PastedImage?, to pane: PaneRef) async {
        guard let image else {
            problem = .noImage
            return
        }
        let directory: String
        let commands: HostCommands
        switch uploadTarget(for: pane) {
        case let .ready(readyDirectory, readyCommands):
            (directory, commands) = (readyDirectory, readyCommands)
        case let .unavailable(unavailable):
            problem = unavailable
            return
        }
        let fileName = ImagePasteText.fileName(format: image.format, date: now(), suffix: fileSuffix())
        uploadsInFlight += 1
        let outcome = await commands.upload(image.data, fileName: fileName, directory: directory)
        uploadsInFlight -= 1
        switch outcome {
        case let .uploaded(path):
            lastUploadedPath = path
            if !input.sendPaste(ImagePasteText.typedPath(path), to: pane) {
                problem = .notTyped(path: path)
            }
        case let .failed(message):
            problem = .uploadFailed(message: message)
        }
    }

    /// Where an image for a pane uploads, or why it cannot upload now.
    private enum UploadTarget {
        case ready(directory: String, commands: HostCommands)
        case unavailable(Problem)
    }

    /// The upload directory and commands of `pane`'s host; unavailable while it is not live.
    private func uploadTarget(for pane: PaneRef) -> UploadTarget {
        let host = input.stores.hosts.status(of: pane.host)?.alias ?? ""
        guard input.stores.hosts.isLive(pane.host), let commands = input.hostActor(pane.host)?.commands else {
            return .unavailable(.notLive(host: host))
        }
        return .ready(directory: uploadDirectory(pane.host), commands: commands)
    }
}
