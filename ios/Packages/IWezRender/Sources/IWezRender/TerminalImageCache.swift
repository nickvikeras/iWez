import CoreGraphics
import Foundation
import ImageIO
import Metal
import QuartzCore

/// The images terminal panes place (DESIGN §5, §6.5), as textures, for every
/// ``MetalAtlasRenderer`` of the app.
///
/// Image ids are content-derived (the same id always means the same pixels, on every host), so one
/// cache serves every host and pane. Images arrive only when asked for: a renderer that draws a
/// placement whose image the cache lacks reports the id (``need(_:request:)``) with its pane's
/// request closure; the cache asks once and again every ``requestRetryInterval`` while the image
/// is still needed and has not arrived, and after an ``unavailableRetryInterval`` for an image the
/// host reported unavailable. An image whose bytes do not decode is never asked for again: the same
/// id always brings the same bytes. When an image is in, every renderer that lacked it draws again.
///
/// Decoding runs off the main thread, at most ``maxConcurrentDecodes`` images at a time; the rest
/// wait in arrival order. `.rgba` frames are uploaded as they are; `.encoded` files are decoded
/// with ImageIO, every frame of an animated GIF, APNG, WebP or HEICS with its delay. Each frame is
/// scaled to at most ``maxDecodedSide`` pixels per side and stored premultiplied in sRGB-encoded
/// RGBA with mipmaps, the way the renderer blends (premultiplied source-over on encoded values).
///
/// Texture memory is bounded by ``byteBudget``: past it, the images drawn least recently are
/// dropped, except the newly loaded one and those the latest frame of a registered renderer
/// placed (`MetalAtlasRenderer.placedImages`). Rendering is on demand, so an image on a still
/// screen is not drawn again, yet it is still shown. When the shown images alone exceed the
/// budget they all stay, rather than panes evicting each other's images and fetching them over
/// and over. A dropped image is asked for again when drawn. An animation's frames are kept until
/// they reach the budget; later frames are left out. Bookkeeping of images asked for or reported
/// unavailable long ago, and of all but the newest ``undecodableLimit`` undecodable images, is
/// dropped once the entries pass ``pruneThreshold``, and after every decode.
///
/// An animated image shows frame by frame from the moment it is first drawn, looping: the frame at
/// `(now - firstShown) mod totalDuration`. A file's frame delay under ``shortestFrameDelay``
/// (including 0) shows for ``substituteFrameDelay``, like browsers; an `.rgba` frame shows for its
/// `durationMs` as sent, and for ``substituteFrameDelay`` when that is 0.
@MainActor
public final class TerminalImageCache {
    /// What a host sent for an image.
    public enum Content: Sendable {
        /// Straight (not premultiplied) sRGB RGBA8 frames of `width × height` pixels, rows top-down;
        /// one frame is a still image, more an animation.
        case rgba(width: Int, height: Int, frames: [Frame])
        /// An image file as the program sent it (PNG, JPEG, GIF, WebP, …).
        case encoded(Data)
    }

    /// One frame of ``Content/rgba(width:height:frames:)``.
    public struct Frame: Sendable {
        /// `width × height × 4` bytes.
        public var rgba: Data
        /// How long the frame shows in an animation.
        public var durationMs: UInt32

        public init(rgba: Data, durationMs: UInt32) {
            self.rgba = rgba
            self.durationMs = durationMs
        }
    }

    /// The default ``byteBudget``: 128 MiB of texture memory.
    public nonisolated static let defaultByteBudget = 128 << 20
    /// Longest decoded side; larger images are scaled down to fit.
    nonisolated static let maxDecodedSide = 4096
    /// A requested image that has not arrived is asked for again after this, while still needed.
    static let requestRetryInterval: CFTimeInterval = 10
    /// An image the host reported unavailable is not asked for again before this.
    static let unavailableRetryInterval: CFTimeInterval = 60
    /// Images decoding at once; each can hold up to ``byteBudget`` of textures until it is in.
    static let maxConcurrentDecodes = 2
    /// Undecodable images remembered (the newest), so they are not asked for again.
    static let undecodableLimit = 1024
    /// Entries past this count, or past twice the count after the latest prune, prompt a prune of
    /// stale bookkeeping.
    static let pruneThreshold = 1024
    /// Delays of file frames below this (including 0) show for ``substituteFrameDelay``.
    nonisolated static let shortestFrameDelay: CFTimeInterval = 0.02
    nonisolated static let substituteFrameDelay: CFTimeInterval = 0.1

    /// Texture bytes the cache keeps, beyond the images renderers' latest frames placed.
    public let byteBudget: Int
    /// Texture bytes of the loaded images (mipmaps included).
    private(set) var textureBytes = 0
    /// The clock for requests and recency (seconds, `CACurrentMediaTime` by default).
    var clock: () -> CFTimeInterval = { CACurrentMediaTime() }

    private enum State {
        case requested(at: CFTimeInterval)
        /// Waiting for a decode slot, or decoding.
        case decoding
        case loaded(LoadedImage)
        case unavailable(at: CFTimeInterval)
        /// The bytes did not decode; never asked for again.
        case undecodable(at: CFTimeInterval)
    }

    private struct PendingDecode: Sendable {
        var id: UInt64
        var content: Content
    }

    private struct LoadedImage {
        var frames: [DecodedFrame]
        var totalDuration: CFTimeInterval
        var bytes: Int
        /// The renderer time it was first drawn at: the start of its animation.
        var firstShown: CFTimeInterval?
        /// ``clock`` time it was last drawn (or loaded).
        var lastDrawn: CFTimeInterval
    }

    private struct WeakRenderer {
        weak var renderer: MetalAtlasRenderer?
    }

    private let context: MetalContext
    private var states: [UInt64: State] = [:]
    private var renderers: [WeakRenderer] = []
    /// Images waiting for a decode slot, oldest first.
    private var pendingDecodes: [PendingDecode] = []
    private var runningDecodes = 0
    /// Callers of ``receive(id:content:)``'s task, per image still decoding.
    private var decodeWaiters: [UInt64: [CheckedContinuation<Void, Never>]] = [:]
    /// ``states`` grows past this before the next prune.
    private var pruneAt = TerminalImageCache.pruneThreshold

    public init(byteBudget: Int = TerminalImageCache.defaultByteBudget) {
        guard let context = MetalContext.shared else {
            fatalError("TerminalImageCache: this device has no Metal GPU")
        }
        self.context = context
        self.byteBudget = max(byteBudget, 0)
    }

    // MARK: Arriving images

    /// Queues `content` for decoding as image `id` off the main thread; renderers that lacked it
    /// draw again once it is in. Does nothing for an image already loaded, decoding or undecodable.
    /// Bytes that do not decode make the image undecodable; frames that decode but get no bitmap or
    /// texture (memory pressure) make it unavailable, so it is asked for again after
    /// ``unavailableRetryInterval``. The returned task ends once the image is no longer decoding.
    @discardableResult
    public func receive(id: UInt64, content: Content) -> Task<Void, Never> {
        switch states[id] {
        case .loaded, .decoding, .undecodable:
            break
        default:
            states[id] = .decoding
            pendingDecodes.append(PendingDecode(id: id, content: content))
            startDecodes()
        }
        return Task { await self.decodeFinished(id) }
    }

    /// The host has no image `id` (or it is too large): it is not asked for again before
    /// ``unavailableRetryInterval``.
    public func receiveUnavailable(id: UInt64) {
        switch states[id] {
        case .loaded, .decoding, .undecodable: return
        default: states[id] = .unavailable(at: clock())
        }
    }

    /// Returns once image `id` is not decoding.
    private func decodeFinished(_ id: UInt64) async {
        guard case .decoding = states[id] else { return }
        await withCheckedContinuation { decodeWaiters[id, default: []].append($0) }
    }

    /// Starts the oldest pending decodes while fewer than ``maxConcurrentDecodes`` run.
    private func startDecodes() {
        while runningDecodes < Self.maxConcurrentDecodes, !pendingDecodes.isEmpty {
            let next = pendingDecodes.removeFirst()
            runningDecodes += 1
            let context = context
            let byteBudget = byteBudget
            Task {
                let outcome = await Self.decode(next.content, context: context, byteBudget: byteBudget)
                self.runningDecodes -= 1
                self.finishDecoding(id: next.id, outcome)
                self.startDecodes()
            }
        }
    }

    private func finishDecoding(id: UInt64, _ outcome: DecodeOutcome) {
        let now = clock()
        var loaded = false
        switch outcome {
        case let .decoded(decoded):
            states[id] = .loaded(LoadedImage(
                frames: decoded.frames, totalDuration: decoded.frames.reduce(0.0) { $0 + $1.duration },
                bytes: decoded.bytes, firstShown: nil, lastDrawn: now))
            textureBytes += decoded.bytes
            evictBeyondBudget(keeping: id)
            loaded = true
        case .undecodable:
            states[id] = .undecodable(at: now)
        case .outOfResources:
            // Memory may free up: asked for again like an image the host had no room for.
            states[id] = .unavailable(at: now)
        }
        prune(now: now)
        for waiter in decodeWaiters.removeValue(forKey: id) ?? [] { waiter.resume() }
        guard loaded else { return }
        renderers.removeAll { $0.renderer == nil }
        for entry in renderers { entry.renderer?.imageLoaded(id) }
    }

    /// Drops the least recently drawn images until the textures fit ``byteBudget``, except `kept`
    /// and the images the latest frame of a registered renderer placed.
    private func evictBeyondBudget(keeping kept: UInt64) {
        guard textureBytes > byteBudget else { return }
        renderers.removeAll { $0.renderer == nil }
        var shown: Set<UInt64> = [kept]
        for entry in renderers { shown.formUnion(entry.renderer?.placedImages ?? []) }
        let candidates = states.compactMap { (id, state) -> (id: UInt64, image: LoadedImage)? in
            guard case let .loaded(image) = state, !shown.contains(id) else { return nil }
            return (id, image)
        }.sorted { $0.image.lastDrawn < $1.image.lastDrawn }
        for candidate in candidates {
            guard textureBytes > byteBudget else { break }
            states[candidate.id] = nil
            textureBytes -= candidate.image.bytes
        }
    }

    /// Drops bookkeeping that no longer changes what is asked for: requests older than twice
    /// ``requestRetryInterval`` (one still needed is asked for again either way), unavailable
    /// reports past ``unavailableRetryInterval``, and all but the newest ``undecodableLimit``
    /// undecodable images.
    private func prune(now: CFTimeInterval) {
        var undecodable: [(id: UInt64, at: CFTimeInterval)] = []
        for (id, state) in states {
            switch state {
            case let .requested(at) where now - at > 2 * Self.requestRetryInterval:
                states[id] = nil
            case let .unavailable(at) where now - at >= Self.unavailableRetryInterval:
                states[id] = nil
            case let .undecodable(at):
                undecodable.append((id, at))
            default:
                break
            }
        }
        if undecodable.count > Self.undecodableLimit {
            let oldest = undecodable.sorted { $0.at < $1.at }.prefix(undecodable.count - Self.undecodableLimit)
            for entry in oldest { states[entry.id] = nil }
        }
        pruneAt = max(Self.pruneThreshold, 2 * states.count)
    }

    // MARK: Renderers

    /// Adds `renderer` to the renderers told when an image is in (held weakly).
    func register(_ renderer: MetalAtlasRenderer) {
        renderers.removeAll { $0.renderer == nil }
        guard !renderers.contains(where: { $0.renderer === renderer }) else { return }
        renderers.append(WeakRenderer(renderer: renderer))
    }

    /// One frame of an image to draw.
    struct DrawnFrame {
        let texture: any MTLTexture
        /// Renderer time at which the image shows another frame; infinite for a still image.
        let nextChange: CFTimeInterval
    }

    /// The frame of image `id` to draw at renderer time `now`, or nil when it is not loaded. Marks
    /// the image drawn; an animation starts at the first draw.
    func frame(of id: UInt64, at now: CFTimeInterval) -> DrawnFrame? {
        guard case var .loaded(image) = states[id], let last = image.frames.last else { return nil }
        image.lastDrawn = clock()
        let firstShown = image.firstShown ?? now
        image.firstShown = firstShown
        states[id] = .loaded(image)
        guard image.frames.count > 1, image.totalDuration > 0 else {
            return DrawnFrame(texture: last.texture, nextChange: .infinity)
        }
        let phase = max(now - firstShown, 0).truncatingRemainder(dividingBy: image.totalDuration)
        var frameEnd: CFTimeInterval = 0
        for frame in image.frames {
            frameEnd += frame.duration
            if phase < frameEnd { return DrawnFrame(texture: frame.texture, nextChange: now + (frameEnd - phase)) }
        }
        return DrawnFrame(texture: last.texture, nextChange: now + max(image.totalDuration - phase, 0))
    }

    /// A renderer drew placements of `ids` without their images: asks for each with `request`
    /// unless it is decoding (or waiting to), undecodable, was asked for within
    /// ``requestRetryInterval``, or was reported unavailable within ``unavailableRetryInterval``.
    /// Returns how many seconds from now the earliest of them may be asked for again, or nil when
    /// none waits for that (all are decoding, whose arrival redraws the renderer, loaded or
    /// undecodable). Without `request` nothing is asked for.
    func need(_ ids: Set<UInt64>, request: (@MainActor (UInt64) -> Void)?) -> CFTimeInterval? {
        guard let request else { return nil }
        let now = clock()
        if states.count > pruneAt { prune(now: now) }
        var retryAfter: CFTimeInterval?
        func retry(in delay: CFTimeInterval) { retryAfter = min(retryAfter ?? delay, delay) }
        for id in ids {
            switch states[id] {
            case .loaded, .decoding, .undecodable:
                continue
            case let .requested(at) where now - at < Self.requestRetryInterval:
                retry(in: at + Self.requestRetryInterval - now)
            case let .unavailable(at) where now - at < Self.unavailableRetryInterval:
                retry(in: at + Self.unavailableRetryInterval - now)
            default:
                states[id] = .requested(at: now)
                request(id)
                retry(in: Self.requestRetryInterval)
            }
        }
        return retryAfter
    }

    // MARK: Test hooks

    /// The texture size and duration of each frame of a loaded image.
    func framesForTesting(_ id: UInt64) -> [(width: Int, height: Int, duration: CFTimeInterval)]? {
        guard case let .loaded(image) = states[id] else { return nil }
        return image.frames.map { ($0.texture.width, $0.texture.height, $0.duration) }
    }

    /// The texture of frame `index` of a loaded image.
    func textureForTesting(_ id: UInt64, frame index: Int) -> (any MTLTexture)? {
        guard case let .loaded(image) = states[id], image.frames.indices.contains(index) else { return nil }
        return image.frames[index].texture
    }

    // MARK: Decoding

    /// Decodes and uploads every frame of `content` (until the frames reach `byteBudget`), then
    /// generates their mipmaps on `context`'s queue, ahead of any frame that samples them.
    /// ``DecodeOutcome/undecodable`` when no frame's bytes decode; ``DecodeOutcome/outOfResources``
    /// when frames decoded but none could get a bitmap or texture.
    @concurrent
    nonisolated static func decode(_ content: Content, context: MetalContext, byteBudget: Int) async -> DecodeOutcome {
        let frameCount: Int
        let frameAt: (Int) -> (image: CGImage, duration: CFTimeInterval)?
        switch content {
        case let .rgba(width, height, rgbaFrames):
            frameCount = rgbaFrames.count
            frameAt = { index in
                Self.rgbaImage(rgbaFrames[index].rgba, width: width, height: height).map {
                    ($0, Self.rgbaFrameDuration(milliseconds: rgbaFrames[index].durationMs))
                }
            }
        case let .encoded(data):
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return .undecodable }
            frameCount = CGImageSourceGetCount(source)
            frameAt = { index in Self.encodedFrame(source, at: index) }
        }

        var frames: [DecodedFrame] = []
        var bytes = 0
        var anyFrameDecoded = false
        for index in 0..<frameCount {
            guard let frame = frameAt(index) else { continue }
            anyFrameDecoded = true
            guard let texture = makeTexture(frame.image, device: context.device) else { continue }
            if !frames.isEmpty, bytes + texture.bytes > byteBudget { break }
            frames.append(DecodedFrame(texture: texture.texture, duration: frame.duration))
            bytes += texture.bytes
        }
        guard !frames.isEmpty else { return anyFrameDecoded ? .outOfResources : .undecodable }
        if let commandBuffer = context.queue.makeCommandBuffer(), let blit = commandBuffer.makeBlitCommandEncoder() {
            commandBuffer.label = "iwez.image-mipmaps"
            for frame in frames where frame.texture.mipmapLevelCount > 1 { blit.generateMipmaps(for: frame.texture) }
            blit.endEncoding()
            commandBuffer.commit()
        }
        return .decoded(DecodedImage(frames: frames, bytes: bytes))
    }

    /// A straight-alpha sRGB image over `rgba` (at least `width × height × 4` bytes).
    private nonisolated static func rgbaImage(_ rgba: Data, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, rgba.count >= width * height * 4,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: rgba as CFData)
        else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider, decode: nil,
            shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Frame `index` of an image file, at most ``maxDecodedSide`` per side, and its delay.
    private nonisolated static func encodedFrame(_ source: CGImageSource, at index: Int) -> (image: CGImage, duration: CFTimeInterval)? {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any] ?? [:]
        let width = properties[kCGImagePropertyPixelWidth as String] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight as String] as? Int ?? 0
        let image: CGImage?
        if width > 0, height > 0, max(width, height) <= maxDecodedSide {
            let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
            image = CGImageSourceCreateImageAtIndex(source, index, options as CFDictionary)
        } else {
            // Decodes straight to the bounded size, without the full-size bitmap.
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxDecodedSide,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
        }
        return image.map { ($0, frameDelay(properties)) }
    }

    /// The frame delay an animated GIF, APNG, WebP or HEICS frame's properties give (the unclamped
    /// delay when present), through ``frameDuration(_:)``.
    private nonisolated static func frameDelay(_ properties: [String: Any]) -> CFTimeInterval {
        let formats: [(dictionary: CFString, unclamped: CFString, clamped: CFString)] = [
            (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime),
            (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGDelayTime),
            (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime),
            (kCGImagePropertyHEICSDictionary, kCGImagePropertyHEICSUnclampedDelayTime, kCGImagePropertyHEICSDelayTime),
        ]
        for format in formats {
            guard let values = properties[format.dictionary as String] as? [String: Any] else { continue }
            let delay = values[format.unclamped as String] as? Double ?? values[format.clamped as String] as? Double
            if let delay { return frameDuration(delay) }
        }
        return frameDuration(0)
    }

    /// `seconds`, or ``substituteFrameDelay`` when it is under ``shortestFrameDelay``.
    nonisolated static func frameDuration(_ seconds: CFTimeInterval) -> CFTimeInterval {
        seconds.isFinite && seconds >= shortestFrameDelay ? seconds : substituteFrameDelay
    }

    /// An `.rgba` frame's duration: `milliseconds` as sent, or ``substituteFrameDelay`` for 0.
    nonisolated static func rgbaFrameDuration(milliseconds: UInt32) -> CFTimeInterval {
        milliseconds == 0 ? substituteFrameDelay : Double(milliseconds) / 1000
    }

    /// `image` drawn premultiplied into a new sRGB RGBA texture, scaled to at most
    /// ``maxDecodedSide`` per side, with a mipmap chain to fill; and the texture's bytes.
    private nonisolated static func makeTexture(_ image: CGImage, device: any MTLDevice) -> (texture: any MTLTexture, bytes: Int)? {
        let scale = min(1, Double(maxDecodedSide) / Double(max(image.width, image.height, 1)))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = bitmap.data
        else { return nil }
        bitmap.interpolationQuality = .high
        bitmap.clear(CGRect(x: 0, y: 0, width: width, height: height))
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: MetalContext.imagePixelFormat, width: width, height: height, mipmapped: true)
        // Mipmap generation renders into the smaller levels.
        descriptor.usage = [.shaderRead, .renderTarget]
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.label = "iwez.image"
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: pixels, bytesPerRow: width * 4)
        // The mip chain adds a third to the base level.
        return (texture, width * height * 4 * 4 / 3)
    }
}

/// One decoded frame: its texture and how long it shows.
struct DecodedFrame {
    let texture: any MTLTexture
    let duration: CFTimeInterval
}

/// The frames ``TerminalImageCache/decode(_:context:byteBudget:)`` uploaded.
struct DecodedImage: @unchecked Sendable {
    // The textures are written once, before the decode returns, and only sampled afterwards.
    var frames: [DecodedFrame]
    var bytes: Int
}

/// How ``TerminalImageCache/decode(_:context:byteBudget:)`` ended.
enum DecodeOutcome: Sendable {
    case decoded(DecodedImage)
    /// No frame's bytes decode; the same id always brings the same bytes.
    case undecodable
    /// Frames decoded, but no bitmap or texture could be allocated for any of them.
    case outOfResources
}
