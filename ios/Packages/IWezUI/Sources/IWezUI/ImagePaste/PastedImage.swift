import Foundation
import ImageIO
import UniformTypeIdentifiers

/// An image taken from the pasteboard for image paste (DESIGN §10.5): the bytes to upload and
/// their format, which names the file's extension.
struct PastedImage: Sendable, Hashable {
    /// The formats uploaded as they are. HEIC is not one: programs that take an image by path
    /// (model APIs among them) often cannot read it, so it is encoded as JPEG.
    enum Format: String, Sendable, Hashable, CaseIterable {
        case png
        case jpeg

        /// The file extension of an uploaded image of this format.
        var fileExtension: String {
            switch self {
            case .png: "png"
            case .jpeg: "jpg"
            }
        }

        /// The uniform type identifier ImageIO writes this format under.
        var typeIdentifier: String {
            switch self {
            case .png: UTType.png.identifier
            case .jpeg: UTType.jpeg.identifier
            }
        }

        /// The format of a pasteboard type identifier, nil for any type that is not kept as is.
        init?(typeIdentifier: String) {
            guard let type = UTType(typeIdentifier) else { return nil }
            if type.conforms(to: .png) {
                self = .png
            } else if type.conforms(to: .jpeg) {
                self = .jpeg
            } else {
                return nil
            }
        }
    }

    let data: Data
    let format: Format
}

/// The image an image paste found on the pasteboard, before any encoding (DESIGN §10.5): the
/// bytes of a kept format as they are, or an image in another format to encode. The pasteboard
/// is read one representation at a time, and the encoding happens off the main thread
/// (`encoded()`), so a large photo never blocks input or rendering.
enum PasteboardImage: Sendable, Equatable {
    case kept(PastedImage)
    /// An image's bytes in a format not kept as is, and the format to encode them as: JPEG for
    /// HEIC and HEIF (photos, which as PNG can pass the upload limit), PNG for the rest (TIFF,
    /// GIF, …).
    case toEncode(Data, as: PastedImage.Format)

    /// The first pasteboard item holding an image: the bytes of the first of its image types
    /// (`itemTypes[item]`, best first, as the pasteboard lists them) that is PNG or JPEG;
    /// otherwise the bytes of its first other image type, to encode. `data(item, type)` reads one
    /// type of one item and is asked only for image types, best first, until one gives bytes. Nil
    /// when no item gives an image's bytes.
    static func choose(itemTypes: [[String]], data: (_ item: Int, _ type: String) -> Data?) -> PasteboardImage? {
        for candidate in candidates(itemTypes: itemTypes) {
            if let bytes = data(candidate.item, candidate.type), !bytes.isEmpty { return candidate.image(bytes) }
        }
        return nil
    }

    /// An image type of one item, in the order `choose` reads them.
    struct Candidate {
        let item: Int
        let type: String
        let format: PastedImage.Format?

        /// `bytes` of this type: kept as they are for PNG and JPEG, else to encode.
        func image(_ bytes: Data) -> PasteboardImage {
            if let format { return .kept(PastedImage(data: bytes, format: format)) }
            let isPhoto = UTType(type).map { $0.conforms(to: .heif) || $0.conforms(to: .heic) } ?? false
            return .toEncode(bytes, as: isPhoto ? .jpeg : .png)
        }
    }

    /// The image types of every item, item by item: each item's PNG and JPEG types first,
    /// then its other image types, each group in the item's own order.
    static func candidates(itemTypes: [[String]]) -> [Candidate] {
        itemTypes.enumerated().flatMap { item, types in
            let imageTypes = types.filter { UTType($0)?.conforms(to: .image) == true }
                .map { Candidate(item: item, type: $0, format: PastedImage.Format(typeIdentifier: $0)) }
            return imageTypes.filter { $0.format != nil } + imageTypes.filter { $0.format == nil }
        }
    }

    /// The image to upload: kept bytes unchanged, or `encode` of the other bytes into their
    /// target format; nil when the encoding gives nothing.
    func pastedImage(encode: (Data, PastedImage.Format) -> Data?) -> PastedImage? {
        switch self {
        case let .kept(image):
            return image
        case let .toEncode(bytes, format):
            guard let data = encode(bytes, format), !data.isEmpty else { return nil }
            return PastedImage(data: data, format: format)
        }
    }

    /// `data` decoded and written as `format` at full size, upright: the EXIF orientation is
    /// applied to the pixels, because a program reading the file may ignore the tag. JPEG is
    /// written at quality 0.9. Nil when ImageIO cannot decode or write it.
    static func encode(_ data: Data, as format: PastedImage.Format) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        let upright: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, upright as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, format.typeIdentifier as CFString, 1, nil)
        else { return nil }
        let quality: [CFString: Any] = format == .jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.9] : [:]
        CGImageDestinationAddImage(destination, image, quality as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

/// The name and the typed text of an image paste (§10.5).
enum ImagePasteText {
    /// `iwez-paste-<UTC yyyyMMdd-HHmmss>-<4 hex digits>.<ext>`, e.g.
    /// `iwez-paste-20260927-221503-0a3f.png`; `suffix` gives the hex digits.
    static func fileName(format: PastedImage.Format, date: Date, suffix: UInt16) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let stamp = String(
            format: "%04d%02d%02d-%02d%02d%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0, parts.hour ?? 0,
            parts.minute ?? 0, parts.second ?? 0)
        return "iwez-paste-\(stamp)-\(String(format: "%04x", suffix)).\(format.fileExtension)"
    }

    /// Characters a path may hold and still be typed into a shell as one plain word.
    private static let plainCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-+,:@%")

    /// `path` as typed into the pane: unchanged when every character is plain, otherwise in
    /// single quotes (an embedded `'` becomes `'\''`), so a shell reads it as one word.
    static func typedPath(_ path: String) -> String {
        guard !path.isEmpty, !path.allSatisfy(plainCharacters.contains) else { return path }
        return "'" + path.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }
}
