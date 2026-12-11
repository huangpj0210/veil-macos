#if os(macOS)
import Foundation
import Metal
import simd

struct TerminalUniforms {
    var viewportSize: SIMD2<Float>
    var atlasSize: SIMD2<Float>
    var isLightMode: UInt32
    var pad0: UInt32 = 0
    var pad1: UInt32 = 0
    var pad2: UInt32 = 0
}

/// 48-byte instanced quad shared between Swift and Metal.
/// `uvPos.x < 0` in background pass encodes curly-underline wave frequency in `uvSize.x`.
struct TerminalQuadInstance {
    var pos: SIMD2<Float>
    var size: SIMD2<Float>
    var uvPos: SIMD2<Float>
    var uvSize: SIMD2<Float>
    var color: SIMD4<Float>
}

enum TerminalMetalShaders {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float2 viewportSize;
        float2 atlasSize;
        uint isLightMode;
        uint pad0;
        uint pad1;
        uint pad2;
    };

    struct QuadInstance {
        float2 pos;
        float2 size;
        float2 uvPos;
        float2 uvSize;
        float4 color;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
        float2 localUV;
        float waveCycles;
        float isCurly;
        float4 color;
    };

    constant float2 kQuadVertices[6] = {
        float2(0.0, 0.0),
        float2(1.0, 0.0),
        float2(0.0, 1.0),
        float2(1.0, 0.0),
        float2(1.0, 1.0),
        float2(0.0, 1.0)
    };

    vertex VertexOut terminalVertex(
        uint vid [[vertex_id]],
        uint iid [[instance_id]],
        constant QuadInstance *instances [[buffer(0)]],
        constant Uniforms &u [[buffer(1)]]
    ) {
        QuadInstance inst = instances[iid];
        float2 unit = kQuadVertices[vid];
        float2 px = inst.pos + unit * inst.size;
        float2 ndc = float2(
            (px.x / max(u.viewportSize.x, 1.0)) * 2.0 - 1.0,
            1.0 - (px.y / max(u.viewportSize.y, 1.0)) * 2.0
        );

        VertexOut out;
        out.position = float4(ndc, 0.0, 1.0);
        out.localUV = unit;
        if (inst.uvPos.x < 0.0) {
            out.isCurly = 1.0;
            out.waveCycles = max(inst.uvSize.x, 1.0);
            out.uv = float2(0.0, 0.0);
        } else {
            out.isCurly = 0.0;
            out.waveCycles = 0.0;
            out.uv = (inst.uvPos + unit * inst.uvSize) / max(u.atlasSize, float2(1.0));
        }
        out.color = inst.color;
        return out;
    }

    fragment float4 terminalBackgroundFragment(VertexOut in [[stage_in]]) {
        if (in.isCurly > 0.5) {
            float wave = 0.5 + 0.34 * sin(in.localUV.x * 6.2831853 * in.waveCycles);
            float dist = abs(in.localUV.y - wave);
            float alpha = 1.0 - smoothstep(0.16, 0.42, dist);
            return float4(in.color.rgb, in.color.a * alpha);
        }
        return in.color;
    }

    fragment float4 terminalGlyphFragment(
        VertexOut in [[stage_in]],
        texture2d<float> atlas [[texture(0)]],
        constant Uniforms &u [[buffer(1)]]
    ) {
        constexpr sampler s(mag_filter::nearest, min_filter::nearest);
        float cov = atlas.sample(s, in.uv).r;
        // Subtle stem-weight tuning for light vs dark backgrounds.
        float gamma = (u.isLightMode != 0) ? 0.90 : 0.85;
        float alpha = pow(clamp(cov, 0.0, 1.0), gamma) * in.color.a;
        return float4(in.color.rgb, alpha);
    }

    fragment float4 terminalColorGlyphFragment(
        VertexOut in [[stage_in]],
        texture2d<float> atlas [[texture(0)]]
    ) {
        constexpr sampler s(mag_filter::linear, min_filter::linear);
        float4 texel = atlas.sample(s, in.uv);
        return float4(texel.rgb, texel.a * in.color.a);
    }
    """

    static func makePipelines(device: MTLDevice, pixelFormat: MTLPixelFormat) throws -> (
        bg: MTLRenderPipelineState,
        glyph: MTLRenderPipelineState,
        colorGlyph: MTLRenderPipelineState
    ) {
        let library = try device.makeLibrary(source: source, options: nil)

        func build(fragmentName: String, premultiplied: Bool) throws -> MTLRenderPipelineState {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = library.makeFunction(name: "terminalVertex")
            desc.fragmentFunction = library.makeFunction(name: fragmentName)
            let att = desc.colorAttachments[0]!
            att.pixelFormat = pixelFormat
            att.isBlendingEnabled = true
            att.rgbBlendOperation = .add
            att.alphaBlendOperation = .add
            att.sourceRGBBlendFactor = premultiplied ? .one : .sourceAlpha
            att.destinationRGBBlendFactor = .oneMinusSourceAlpha
            att.sourceAlphaBlendFactor = .one
            att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor: desc)
        }

        return (
            bg: try build(fragmentName: "terminalBackgroundFragment", premultiplied: false),
            glyph: try build(fragmentName: "terminalGlyphFragment", premultiplied: false),
            colorGlyph: try build(fragmentName: "terminalColorGlyphFragment", premultiplied: true)
        )
    }
}
#endif
