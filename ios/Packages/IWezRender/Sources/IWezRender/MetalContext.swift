import Foundation
import Metal

/// One instanced quad of a row or of the cursor (DESIGN §6.5). Layout matches `CellInstance` in
/// ``MetalContext/shaderSource``: 32 bytes.
struct CellInstance: Sendable, Equatable {
    /// What the fragment shader draws.
    enum Kind: UInt32 {
        /// A rectangle in ``color`` (backgrounds, lines, cursor shapes, `.blocks` cells).
        case solid = 0
        /// Coverage from the R8 atlas, tinted with ``color``.
        case coverage = 1
        /// A color glyph from the BGRA atlas, drawn as is.
        case colorGlyph = 2
        /// A dotted or dashed line: ``color`` where `(x - rect.x) mod period < dash`.
        case dashes = 3
    }

    /// x, y, width, height in device pixels: x from the content's left edge, y from the row's top.
    var rect: SIMD4<Float>
    /// Atlas texel x, y of a glyph; for ``Kind/dashes``, z is the dash length and w the period.
    var atlas: SIMD4<UInt16>
    /// sRGB-encoded RGBA8, red in the low byte.
    var color: UInt32
    /// Bits 0–1: ``Kind``; bits 2–3: the run's blink class (``PaneFrame/Blink`` raw value).
    var flags: UInt32

    init(rect: SIMD4<Float>, kind: Kind, color: UInt32, atlas: SIMD4<UInt16> = .zero, blink: UInt8 = 0) {
        self.rect = rect
        self.atlas = atlas
        self.color = color
        self.flags = kind.rawValue | UInt32(blink & 3) << 2
    }

    /// Opaque `0xRRGGBB` as ``color``.
    static func pack(_ rgb: UInt32) -> UInt32 {
        (rgb >> 16 & 0xff) | (rgb >> 8 & 0xff) << 8 | (rgb & 0xff) << 16 | 0xff << 24
    }
}

/// Per-frame shader uniforms (`FrameUniforms` in the shader).
struct FrameUniforms {
    /// Size of the drawn region in content device pixels: the target shows exactly this area.
    var viewport: SIMD2<Float>
    /// Top-left of the drawn region in content device pixels: the pan uniform.
    var origin: SIMD2<Float>
    /// The displayed top row, relative to the renderer's row anchor: the scroll uniform.
    var topRow: Int32
    /// Cell height in device pixels.
    var rowHeight: Float
    /// Bit `n` set: instances of blink class `n` are hidden this frame.
    var hiddenBlink: UInt32
    var padding: UInt32 = 0
}

/// Per-draw uniforms (`DrawUniforms` in the shader): one draw per row (per layer when images are
/// shown), one per image, plus the cursor.
struct DrawUniforms {
    /// minX, minY, maxX, maxY in row-local device pixels; quads are clipped to it.
    var clip: SIMD4<Float>
    /// The row, relative to the renderer's row anchor.
    var row: Int32
}

/// One image quad of a row (DESIGN §6.5), drawn with the texture bound for its draw. Layout matches
/// `ImageInstance` in ``MetalContext/shaderSource``: 32 bytes.
struct ImageInstance: Sendable, Equatable {
    /// x, y, width, height in device pixels: x from the content's left edge, y from the row's top.
    var rect: SIMD4<Float>
    /// Normalized texture coordinates (origin top-left): x0, y0 at the rect's top-left corner,
    /// x1, y1 at its bottom-right corner.
    var texture: SIMD4<Float>
}

/// The Metal objects every renderer shares: the device, one command queue (so atlas and image
/// uploads and frames of all renderers are ordered), and the cell and image pipelines.
///
/// The shader is compiled from ``shaderSource`` at runtime with `makeLibrary(source:options:)`:
/// SwiftPM's command-line builds (`swift test`) do not compile `.metal` resources, and the same
/// source then serves the Xcode app build. Compilation starts on a background queue when the
/// context is created; ``pipeline`` and ``imagePipeline`` wait for it, so the first frame never
/// encodes without them.
final class MetalContext: @unchecked Sendable {
    // `compiled` is written once before `pipelineReady` is left and only read after waiting on it.

    /// The system's default device, or nil where Metal is unavailable.
    static let shared: MetalContext? = MTLCreateSystemDefaultDevice().map(MetalContext.init(device:))

    /// Largest texture side on every Apple GPU family iOS 27 runs on.
    static let maxTextureSide = 16384

    let device: any MTLDevice
    let queue: any MTLCommandQueue
    /// 1×1 textures bound when a renderer has no atlas (`.blocks`).
    let emptyTextures: (mono: any MTLTexture, color: any MTLTexture)

    private let pipelineReady = DispatchGroup()
    private var compiled: Result<Pipelines, any Error>?

    private struct Pipelines {
        let cells: any MTLRenderPipelineState
        let images: any MTLRenderPipelineState
    }

    private init(device: any MTLDevice) {
        self.device = device
        guard let queue = device.makeCommandQueue() else { fatalError("MetalContext: no command queue") }
        self.queue = queue
        func empty(_ format: MTLPixelFormat) -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 1, height: 1, mipmapped: false)
            descriptor.usage = .shaderRead
            guard let texture = device.makeTexture(descriptor: descriptor) else { fatalError("MetalContext: no texture") }
            return texture
        }
        emptyTextures = (empty(.r8Unorm), empty(.bgra8Unorm))
        pipelineReady.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            compiled = Result { try Self.makePipelines(device: device) }
            pipelineReady.leave()
        }
    }

    /// The cell pipeline; blocks until the shader has compiled.
    var pipeline: any MTLRenderPipelineState { pipelines.cells }

    /// The image pipeline (`image_vertex`/`image_fragment`); blocks until the shader has compiled.
    var imagePipeline: any MTLRenderPipelineState { pipelines.images }

    private var pipelines: Pipelines {
        pipelineReady.wait()
        switch compiled {
        case .success(let pipelines): return pipelines
        case .failure(let error): fatalError("MetalContext: shader failed to compile: \(error)")
        case nil: fatalError("MetalContext: shader compilation never finished")
        }
    }

    /// The drawable and offscreen pixel format: sRGB-encoded values, blended as encoded values the
    /// way CoreGraphics blends in an sRGB bitmap; the layer is tagged sRGB.
    static let pixelFormat = MTLPixelFormat.bgra8Unorm

    /// The pixel format of image textures: premultiplied sRGB-encoded RGBA, sampled as encoded
    /// values like the rest of the frame.
    static let imagePixelFormat = MTLPixelFormat.rgba8Unorm

    private static func makePipelines(device: any MTLDevice) throws -> Pipelines {
        let library = try device.makeLibrary(source: shaderSource, options: nil)
        func make(_ label: String, vertex: String, fragment: String) throws -> any MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = label
            descriptor.vertexFunction = library.makeFunction(name: vertex)
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            let attachment = descriptor.colorAttachments[0]!
            attachment.pixelFormat = pixelFormat
            attachment.isBlendingEnabled = true
            // Premultiplied source-over.
            attachment.sourceRGBBlendFactor = .one
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
        return Pipelines(
            cells: try make("iwez.cells", vertex: "cell_vertex", fragment: "cell_fragment"),
            images: try make("iwez.images", vertex: "image_vertex", fragment: "image_fragment"))
    }

    /// The cell and image shaders. Every cell quad is one ``CellInstance`` and every image quad one
    /// ``ImageInstance``; both vertex shaders clip the quad to the draw's clip rectangle (the row,
    /// the cursor cell, or for images the drawn region's columns) and place it at
    /// `(row - topRow) × rowHeight` in the content, then at
    /// that point minus `origin` in the drawn region. The cell shader also hides a quad when its
    /// blink class is off, and samples the atlas in texel coordinates, so glyphs land 1:1 on
    /// device pixels when the target has the region's size. The image shader samples the draw's
    /// premultiplied image texture with normalized coordinates, linear filtering and mipmaps,
    /// carrying the clip into the texture coordinates.
    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct CellInstance {
        float4 rect;
        ushort4 atlas;
        uint color;
        uint flags;
    };

    struct FrameUniforms {
        float2 viewport;
        float2 origin;
        int topRow;
        float rowHeight;
        uint hiddenBlink;
        uint padding;
    };

    struct DrawUniforms {
        float4 clip;
        int row;
    };

    struct CellVertex {
        float4 position [[position]];
        float2 texel;
        float4 color [[flat]];
        uint kind [[flat]];
        float2 dash [[flat]];
    };

    struct ImageInstance {
        float4 rect;
        float4 texture;
    };

    struct ImageVertex {
        float4 position [[position]];
        float2 uv;
    };

    // The corner `vertexID` of `rect` (x, y, width, height in row-local device pixels) clipped to
    // the draw's clip rectangle; `hidden` when the clip leaves nothing.
    static float2 clipped_corner(float4 rect, uint vertexID, constant DrawUniforms &draw, thread bool &hidden) {
        float2 clippedLow = max(rect.xy, draw.clip.xy);
        float2 clippedHigh = min(rect.xy + rect.zw, draw.clip.zw);
        hidden = any(clippedHigh <= clippedLow);
        float2 corner = float2(float(vertexID & 1u), float(vertexID >> 1u));
        return mix(clippedLow, clippedHigh, corner);
    }

    // Where row-local point `p` of the draw's row lands in the drawn region, in clip space.
    static float4 region_position(float2 p, bool hidden, constant FrameUniforms &frame, constant DrawUniforms &draw) {
        float2 q = float2(p.x, p.y + float(draw.row - frame.topRow) * frame.rowHeight) - frame.origin;
        return hidden
            ? float4(-2.0, -2.0, 0.0, 1.0)
            : float4(q.x / frame.viewport.x * 2.0 - 1.0, 1.0 - q.y / frame.viewport.y * 2.0, 0.0, 1.0);
    }

    vertex CellVertex cell_vertex(uint vertexID [[vertex_id]], uint instanceID [[instance_id]],
                                  const device CellInstance *instances [[buffer(0)]],
                                  constant FrameUniforms &frame [[buffer(1)]],
                                  constant DrawUniforms &draw [[buffer(2)]]) {
        CellInstance cell = instances[instanceID];
        uint kind = cell.flags & 3u;
        uint blink = (cell.flags >> 2) & 3u;
        bool clipped;
        float2 p = clipped_corner(cell.rect, vertexID, draw, clipped);
        bool hidden = clipped || (blink != 0u && (frame.hiddenBlink & (1u << blink)) != 0u);
        CellVertex out;
        out.position = region_position(p, hidden, frame, draw);
        out.texel = (kind == 3u ? float2(0.0) : float2(cell.atlas.xy)) + (p - cell.rect.xy);
        out.color = unpack_unorm4x8_to_float(cell.color);
        out.kind = kind;
        out.dash = float2(cell.atlas.zw);
        return out;
    }

    fragment float4 cell_fragment(CellVertex in [[stage_in]],
                                  texture2d<float> coverage [[texture(0)]],
                                  texture2d<float> colorGlyphs [[texture(1)]]) {
        constexpr sampler texels(coord::pixel, filter::linear, address::clamp_to_edge);
        float4 color = float4(in.color.rgb * in.color.a, in.color.a);
        switch (in.kind) {
        case 1u:
            return color * coverage.sample(texels, in.texel).r;
        case 2u:
            return colorGlyphs.sample(texels, in.texel);
        case 3u:
            if (fmod(in.texel.x, in.dash.y) >= in.dash.x) {
                discard_fragment();
            }
            return color;
        default:
            return color;
        }
    }

    vertex ImageVertex image_vertex(uint vertexID [[vertex_id]],
                                    constant ImageInstance &image [[buffer(0)]],
                                    constant FrameUniforms &frame [[buffer(1)]],
                                    constant DrawUniforms &draw [[buffer(2)]]) {
        bool hidden;
        float2 p = clipped_corner(image.rect, vertexID, draw, hidden);
        float2 along = (p - image.rect.xy) / max(image.rect.zw, float2(1e-6));
        ImageVertex out;
        out.position = region_position(p, hidden, frame, draw);
        out.uv = mix(image.texture.xy, image.texture.zw, along);
        return out;
    }

    fragment float4 image_fragment(ImageVertex in [[stage_in]], texture2d<float> image [[texture(2)]]) {
        constexpr sampler pixels(coord::normalized, filter::linear, mip_filter::linear, address::clamp_to_edge);
        return image.sample(pixels, in.uv);
    }
    """
}
