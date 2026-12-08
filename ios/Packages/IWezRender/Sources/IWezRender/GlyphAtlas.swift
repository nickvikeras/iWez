import CoreGraphics
import Foundation
import Metal

/// Where one glyph sits in a ``GlyphAtlas`` texture.
struct AtlasEntry: Sendable, Equatable {
    /// Top-left texel in the atlas texture.
    var x: UInt16
    var y: UInt16
    var width: UInt16
    var height: UInt16
    /// Top-left of the glyph relative to the top-left of its (row-scaled) cell, in device pixels.
    var offsetX: Int16
    var offsetY: Int16
    /// In the BGRA color texture (drawn as is) rather than the R8 coverage texture (tinted).
    var isColor: Bool
}

/// Shelf packing: rows ("shelves") of glyphs, each shelf as tall as the first glyph placed on
/// it. A glyph goes on the shortest shelf it fits (skipping shelves more than half again as tall
/// while a new shelf still fits), else on a new shelf below the last.
struct ShelfPacker: Sendable {
    struct Shelf: Sendable {
        var y: Int
        var height: Int
        /// Next free x.
        var x: Int
    }

    private(set) var width: Int
    private(set) var height: Int
    private(set) var shelves: [Shelf] = []
    private var nextY = 0

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    /// Reserves a `width × height` rectangle; nil when the texture is full.
    mutating func place(width glyphWidth: Int, height glyphHeight: Int) -> (x: Int, y: Int)? {
        let w = glyphWidth
        let h = glyphHeight
        guard w <= width, h <= height else { return nil }
        func bestShelf(maxHeight: Int) -> Int? {
            var best: Int?
            for (index, shelf) in shelves.enumerated()
            where shelf.height >= h && shelf.height <= maxHeight && shelf.x + w <= width {
                if best.map({ shelf.height < shelves[$0].height }) ?? true { best = index }
            }
            return best
        }
        let canOpenShelf = nextY + h <= height
        if let index = bestShelf(maxHeight: canOpenShelf ? h + h / 2 : .max) {
            let x = shelves[index].x
            shelves[index].x += w
            return (x, shelves[index].y)
        }
        guard canOpenShelf else { return nil }
        shelves.append(Shelf(y: nextY, height: h, x: w))
        nextY += h
        return (0, shelves[shelves.count - 1].y)
    }

    /// Grows the packing area; existing shelves keep their places and gain width.
    mutating func grow(width: Int, height: Int) {
        self.width = max(self.width, width)
        self.height = max(self.height, height)
    }
}

/// The glyph atlas of one font size at one display scale (DESIGN §6.5): an R8 texture of glyph
/// coverage (text, custom glyphs and curly underline tiles, tinted in the shader) and a BGRA8
/// texture of color glyphs (emoji). Each distinct ``GlyphKey`` is rasterized by CoreText once,
/// on first use, by ``entry(for:)`` on the calling thread; renderers call it off the main thread
/// and only look entries up (``cachedEntry(for:)``) on it.
///
/// Every glyph is uploaded inside a border of zero texels, so filtering at its edges (a clamped,
/// scaled-down drawable) never reads a neighbour or uninitialized texture memory.
///
/// On overflow a texture doubles (copying what it holds) up to ``maxTextureSide``; at that size
/// it is replaced by an empty one instead, its entries are dropped and ``generation`` changes, so
/// renderers rebuild their rows and re-rasterize only what they show. Textures in use by command
/// buffers in flight stay alive until those complete. Thread-safe.
final class GlyphAtlas: @unchecked Sendable {
    // Mutable state is guarded by `lock`; MTLTexture uploads (`replace(region:…)`) of disjoint
    // regions are safe while the GPU samples other regions.
    let rasterizer: GlyphRasterizer
    let device: any MTLDevice
    /// Largest texture side, in texels (the device limit, 16384 on every Apple GPU of iOS 27).
    let maxTextureSide: Int

    private struct Page {
        var texture: any MTLTexture
        var packer: ShelfPacker
        let pixelFormat: MTLPixelFormat
        let bytesPerPixel: Int
    }

    private let lock = NSLock()
    private var entries: [GlyphKey: AtlasEntry] = [:]
    /// Keys that have no ink (nothing to draw).
    private var blanks: Set<GlyphKey> = []
    private var mono: Page
    private var color: Page
    private var currentGeneration = 0
    private var mainThreadRasterizationCount = 0

    /// What the atlas holds for a key.
    enum Lookup: Equatable {
        case entry(AtlasEntry)
        /// Rasterized, without ink: nothing to draw.
        case blank
        /// Not rasterized yet.
        case miss
    }

    /// An empty atlas. `initialSide` is the starting side of the coverage texture (the color
    /// texture starts at half of it).
    init(rasterizer: GlyphRasterizer, device: any MTLDevice, initialSide: Int = 512, maxTextureSide: Int = 16384) {
        self.rasterizer = rasterizer
        self.device = device
        self.maxTextureSide = maxTextureSide
        let monoSide = min(initialSide, maxTextureSide)
        let colorSide = max(min(initialSide / 2, maxTextureSide), 16)
        mono = Page(
            texture: Self.makeTexture(device, .r8Unorm, monoSide, monoSide),
            packer: ShelfPacker(width: monoSide, height: monoSide), pixelFormat: .r8Unorm, bytesPerPixel: 1)
        color = Page(
            texture: Self.makeTexture(device, .bgra8Unorm, colorSide, colorSide),
            packer: ShelfPacker(width: colorSide, height: colorSide), pixelFormat: .bgra8Unorm, bytesPerPixel: 4)
    }

    /// Bumped whenever a texture was cleared: every entry handed out before is stale.
    var generation: Int {
        lock.withLock { currentGeneration }
    }

    /// The current textures, for binding at encode time.
    var textures: (mono: any MTLTexture, color: any MTLTexture) {
        lock.withLock { (mono.texture, color.texture) }
    }

    /// What the atlas holds for `key`, without rasterizing.
    func cachedEntry(for key: GlyphKey) -> Lookup {
        lock.withLock {
            if let entry = entries[key] { return .entry(entry) }
            return blanks.contains(key) ? .blank : .miss
        }
    }

    /// The glyph for `key`, rasterizing and uploading it on first use; nil when it has no ink.
    func entry(for key: GlyphKey) -> AtlasEntry? {
        switch cachedEntry(for: key) {
        case .entry(let entry): return entry
        case .blank: return nil
        case .miss: break
        }
        // Rasterize outside the lock; a concurrent miss on the same key keeps the first upload.
        let bitmap = rasterizer.rasterize(key)
        let onMainThread = Thread.isMainThread
        return lock.withLock {
            if onMainThread { mainThreadRasterizationCount += 1 }
            if let entry = entries[key] { return entry }
            guard let bitmap else {
                blanks.insert(key)
                return nil
            }
            guard let entry = insert(bitmap) else {
                blanks.insert(key)
                return nil
            }
            entries[key] = entry
            return entry
        }
    }

    /// Places and uploads `bitmap` with its zero border; grows or clears its page when full.
    /// Caller holds `lock`.
    private func insert(_ bitmap: GlyphBitmap) -> AtlasEntry? {
        var page = bitmap.isColor ? color : mono
        defer {
            if bitmap.isColor { color = page } else { mono = page }
        }
        let border = Self.border
        let paddedWidth = bitmap.width + 2 * border
        let paddedHeight = bitmap.height + 2 * border
        var origin = page.packer.place(width: paddedWidth, height: paddedHeight)
        while origin == nil, page.packer.width < maxTextureSide || page.packer.height < maxTextureSide {
            grow(&page)
            origin = page.packer.place(width: paddedWidth, height: paddedHeight)
        }
        if origin == nil {
            evict(&page, isColor: bitmap.isColor)
            origin = page.packer.place(width: paddedWidth, height: paddedHeight)
        }
        guard let origin else { return nil }
        let bytesPerPixel = page.bytesPerPixel
        var padded = [UInt8](repeating: 0, count: paddedWidth * paddedHeight * bytesPerPixel)
        let rowBytes = bitmap.width * bytesPerPixel
        for y in 0..<bitmap.height {
            let destination = ((y + border) * paddedWidth + border) * bytesPerPixel
            padded.replaceSubrange(
                destination..<(destination + rowBytes), with: bitmap.bytes[(y * rowBytes)..<((y + 1) * rowBytes)])
        }
        padded.withUnsafeBytes { bytes in
            page.texture.replace(
                region: MTLRegionMake2D(origin.x, origin.y, paddedWidth, paddedHeight), mipmapLevel: 0,
                withBytes: bytes.baseAddress!, bytesPerRow: paddedWidth * bytesPerPixel)
        }
        return AtlasEntry(
            x: UInt16(origin.x + border), y: UInt16(origin.y + border),
            width: UInt16(bitmap.width), height: UInt16(bitmap.height),
            offsetX: Int16(clamping: bitmap.offsetX), offsetY: Int16(clamping: bitmap.offsetY),
            isColor: bitmap.isColor)
    }

    /// Zero texels around every glyph.
    static let border = 1

    /// Doubles `page`'s texture (up to the limit), copying its contents to the same texels.
    private func grow(_ page: inout Page) {
        let old = page.texture
        let width = min(old.width * 2, maxTextureSide)
        let height = min(old.height * 2, maxTextureSide)
        let texture = Self.makeTexture(device, page.pixelFormat, width, height)
        let bytesPerRow = old.width * page.bytesPerPixel
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * old.height)
        let region = MTLRegionMake2D(0, 0, old.width, old.height)
        bytes.withUnsafeMutableBytes { buffer in
            old.getBytes(buffer.baseAddress!, bytesPerRow: bytesPerRow, from: region, mipmapLevel: 0)
            texture.replace(region: region, mipmapLevel: 0, withBytes: buffer.baseAddress!, bytesPerRow: bytesPerRow)
        }
        page.texture = texture
        page.packer.grow(width: width, height: height)
    }

    /// Replaces `page`'s texture with an empty one of the same size and drops its entries.
    private func evict(_ page: inout Page, isColor: Bool) {
        page.texture = Self.makeTexture(device, page.pixelFormat, page.texture.width, page.texture.height)
        page.packer = ShelfPacker(width: page.texture.width, height: page.texture.height)
        entries = entries.filter { $0.value.isColor != isColor }
        blanks.removeAll()
        currentGeneration += 1
    }

    private static func makeTexture(_ device: any MTLDevice, _ format: MTLPixelFormat, _ width: Int, _ height: Int) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            fatalError("GlyphAtlas: cannot allocate a \(width)×\(height) \(format) texture")
        }
        return texture
    }

    // MARK: Test hooks

    /// Sizes of the coverage and color textures.
    var textureSizes: (mono: CGSize, color: CGSize) {
        lock.withLock {
            (CGSize(width: mono.texture.width, height: mono.texture.height),
             CGSize(width: color.texture.width, height: color.texture.height))
        }
    }

    /// Glyphs currently held.
    var entryCount: Int { lock.withLock { entries.count } }

    /// Glyphs rasterized on the main thread so far (renderers never should).
    var mainThreadRasterizations: Int { lock.withLock { mainThreadRasterizationCount } }
}

/// The process-wide atlas cache: renderers with the same font size and display scale (split
/// panes, several windows, the overview's mini-renders) share one ``GlyphAtlas``. Entries are
/// weak: an atlas goes away with the last renderer using it.
enum GlyphAtlasCache {
    private struct Key: Hashable {
        var fontSize: CGFloat
        var scale: CGFloat
    }

    private struct WeakAtlas {
        weak var atlas: GlyphAtlas?
    }

    private static let lock = NSLock()
    // Guarded by `lock`.
    nonisolated(unsafe) private static var atlases: [Key: WeakAtlas] = [:]

    /// The shared atlas for `fontSize` points at `scale` pixels per point.
    static func atlas(fontSize: CGFloat, scale: CGFloat, device: any MTLDevice) -> GlyphAtlas {
        let key = Key(fontSize: fontSize, scale: scale)
        return lock.withLock {
            if let atlas = atlases[key]?.atlas { return atlas }
            atlases = atlases.filter { $0.value.atlas != nil }
            let atlas = GlyphAtlas(rasterizer: GlyphRasterizer(fontSize: fontSize, scale: scale), device: device)
            atlases[key] = WeakAtlas(atlas: atlas)
            return atlas
        }
    }
}
