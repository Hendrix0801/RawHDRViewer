import Foundation
import simd

struct ViewerUniforms {
    var uvOrigin: SIMD2<Float>          // offset 0
    var uvSpan: SIMD2<Float>            // offset 8
    var texSize: SIMD2<Float>           // offset 16
    var viewportSizePx: SIMD2<Float>    // offset 24
    var screenPixelsPerTexel: Float     // offset 32
    var hdrMix: Float                   // offset 36
    var imageOpacity: Float             // offset 40
    var topEdgeGlassPx: Float           // offset 44 (0 = off, >0 = height of seamless progressive glass canopy)
}

enum MetalShaders {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct ViewerUniforms {
        float2 uvOrigin;
        float2 uvSpan;
        float2 texSize;
        float2 viewportSizePx;
        float  screenPixelsPerTexel;
        float  hdrMix;
        float  imageOpacity;
        float  topEdgeGlassPx;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut viewerVertex(uint vid [[vertex_id]],
                                  constant ViewerUniforms &u [[buffer(0)]]) {
        const float2 ndc[4] = {
            float2(-1.0,  1.0),
            float2( 1.0,  1.0),
            float2(-1.0, -1.0),
            float2( 1.0, -1.0)
        };
        const float2 s[4] = {
            float2(0.0, 0.0),
            float2(1.0, 0.0),
            float2(0.0, 1.0),
            float2(1.0, 1.0)
        };

        VertexOut out;
        out.position = float4(ndc[vid], 0.0, 1.0);
        out.uv = u.uvOrigin + s[vid] * u.uvSpan;
        return out;
    }

    inline float3 rollOffHighlights(float3 rgb, float knee, float ceiling) {
        float peak = max(rgb.r, max(rgb.g, rgb.b));
        if (peak <= knee || peak <= 1e-6) {
            return rgb;
        }
        float span = max(ceiling - knee, 0.02);
        float compressedPeak = knee + span * tanh((peak - knee) / span);
        return rgb * (compressedPeak / peak);
    }

    // Smoothly sample photo with blur-matched soft border feathering (eliminates multi-copy edge ghosting!)
    inline float3 sampleBlurredPhotoTap(texture2d<float, access::sample> photoTex,
                                        sampler linearSampler,
                                        float2 uv,
                                        float lod,
                                        float2 texSize,
                                        float screenPxPerTexel,
                                        float edgeFeatherPx,
                                        float3 bgColor) {
        float2 pixelCoord = uv * texSize;
        float2 distToEdgeTexels = min(pixelCoord, texSize - pixelCoord);
        float minEdgeScreenPx = min(distToEdgeTexels.x, distToEdgeTexels.y) * screenPxPerTexel;
        float cov = smoothstep(-edgeFeatherPx, edgeFeatherPx, minEdgeScreenPx);
        if (cov <= 0.0001) {
            return bgColor;
        }
        float2 halfTexel = 0.5 / max(texSize, float2(1.0));
        float2 clampedUV = clamp(uv, halfTexel, 1.0 - halfTexel);
        float3 col = max(photoTex.sample(linearSampler, clampedUV, level(lod)).rgb, float3(0.0));
        return mix(bgColor, col, cov);
    }

    fragment float4 viewerFragment(VertexOut in [[stage_in]],
                                   texture2d<float, access::sample> photoTex [[texture(0)]],
                                   sampler trilinearAnisoSampler [[sampler(0)]],
                                   sampler linearZeroMipSampler [[sampler(1)]],
                                   constant ViewerUniforms &u [[buffer(0)]]) {
        const float3 bgColor = float3(0.008, 0.008, 0.009);

        // 1) Sharp full-pixel photo sample
        float2 pixelCoord = in.uv * u.texSize;
        float2 distToEdgeTexels = min(pixelCoord, u.texSize - pixelCoord);
        float minEdgeScreenPx = min(distToEdgeTexels.x, distToEdgeTexels.y) * u.screenPixelsPerTexel;
        float borderCoverage = smoothstep(-0.5, 0.5, minEdgeScreenPx);

        float3 sharpHDR = bgColor;
        if (borderCoverage > 0.0001) {
            float2 halfTexel = 0.5 / max(u.texSize, float2(1.0));
            float2 clampedUV = clamp(in.uv, halfTexel, 1.0 - halfTexel);

            float4 sampled;
            if (u.screenPixelsPerTexel <= 1.0) {
                sampled = photoTex.sample(trilinearAnisoSampler, clampedUV);
            } else {
                float2 q = clampedUV * u.texSize - 0.5;
                float2 base = floor(q);
                float2 fracPart = q - base;
                float invScale = 1.0 / u.screenPixelsPerTexel;
                float2 sharpFrac = clamp((fracPart - 0.5) / invScale + 0.5, 0.0, 1.0);
                float2 sharpUV = (base + sharpFrac + 0.5) / u.texSize;
                sampled = photoTex.sample(linearZeroMipSampler, sharpUV, level(0.0));
            }
            sharpHDR = mix(bgColor, max(sampled.rgb, float3(0.0)), borderCoverage * u.imageOpacity);
        }

        // 2) Seamless creamy optical Gaussian progressive blur at top of viewport
        //    Uses a Nyquist-matched 25-tap Vogel Golden-Angle Gaussian disk + soft border feathering
        //    so high-contrast photo edges melt smoothly with ZERO stacked ghost copies!
        float3 displayHDR = sharpHDR;
        if (u.topEdgeGlassPx > 1.0 && in.position.y < u.topEdgeGlassPx) {
            float tLinear = clamp(1.0 - in.position.y / u.topEdgeGlassPx, 0.0, 1.0);
            float t = tLinear * tLinear * (3.0 - 2.0 * tLinear);

            float blurRadiusPx = t * t * 24.0;
            // Match mipmap pre-filter footprint to inter-tap distance (~0.42 * R) so taps overlap smoothly (zero ghosting!)
            float baseLod = max(0.0, -log2(max(u.screenPixelsPerTexel, 1e-4)));
            float tapFootprintPx = max(1.0, blurRadiusPx * 0.48);
            float blurLod = baseLod + log2(tapFootprintPx);
            float edgeFeatherPx = max(0.5, blurRadiusPx * 0.65);

            float2 uvPerPx = u.uvSpan / max(u.viewportSizePx, float2(1.0));
            float2 radUV = uvPerPx * blurRadiusPx;

            // 25-tap Golden-Angle Vogel Spiral with true Gaussian radial weights exp(-2.2 * r^2)
            constexpr int kTapCount = 25;
            constexpr float kGoldenAngle = 2.39996323; // pi * (3 - sqrt(5))
            float3 acc = float3(0.0);
            float wSum = 0.0;

            for (int i = 0; i < kTapCount; i++) {
                float fi = (float(i) + 0.5) / float(kTapCount);
                float r = sqrt(fi); // uniform disk density in [0, 1]
                float theta = float(i) * kGoldenAngle;
                float2 offset = float2(cos(theta), sin(theta)) * (r * radUV);
                float w = exp(-2.4 * fi); // smooth Gaussian kernel
                acc += sampleBlurredPhotoTap(
                    photoTex, trilinearAnisoSampler,
                    in.uv + offset, blurLod, u.texSize, u.screenPixelsPerTexel, edgeFeatherPx, bgColor
                ) * w;
                wSum += w;
            }
            float3 blurred = acc / max(wSum, 1e-5);

            // Keep midtones/shadows airy & bright while gently taming blinding >0.52 white skies under top text
            float3 glassTint = rollOffHighlights(blurred, 0.52, 0.78);
            glassTint *= mix(1.0, 0.90, t * t);
            glassTint += float3(0.010, 0.011, 0.013) * (t * t);

            float blend = smoothstep(0.0, 0.50, t);
            displayHDR = mix(sharpHDR, glassTint, blend);
        }

        // 3) Final HDR / SDR mix (100% unclamped linear Display P3 in HDR mode)
        float3 sdrRGB = rollOffHighlights(displayHDR, 0.78, 1.0);
        float3 finalRGB = mix(sdrRGB, displayHDR, clamp(u.hdrMix, 0.0, 1.0));
        return float4(finalRGB, 1.0);
    }
    """
}
