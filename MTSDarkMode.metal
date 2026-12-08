#include <metal_stdlib>
using namespace metal;

struct MTSDarkUniforms {
    uint  style;        // 0 = Graphite, 1 = OLED Black, 2 = Classic HSL Invert
    uint  isLinear;     // 1 = *_sRGB / RGBA16Float (hardware-linearized), 0 = gamma sRGB / XR
    uint  darkActive;   // 1 = dark theme active, 0 = light passthrough (used for glass-only mode)
    uint  glassMode;    // 0 = off, 1 = Liquid Glass bottom dock + subtle top status-bar frost
    float dimAccents;   // 0.0 = vibrant accents, 1.0 = softer night accents
    float scale;        // UIKit contentScaleFactor (e.g. 2.0 or 3.0)
    float safeTopPx;    // safeAreaInsets.top * scale
    float safeBottomPx; // safeAreaInsets.bottom * scale
};

struct VSOut {
    float4 position [[position]];
};

vertex VSOut mts_dark_vs(uint vid [[vertex_id]]) {
    float2 pos = float2((vid == 2u) ? 3.0f : -1.0f,
                        (vid == 1u) ? -3.0f : 1.0f);
    VSOut o;
    o.position = float4(pos, 0.0f, 1.0f);
    return o;
}

static inline float safe_pow(float x, float e) {
    return (x <= 0.0f) ? 0.0f : pow(x, e);
}

static inline float safe_cbrt(float x) {
    float ax = abs(x);
    if (ax <= 1e-12f) {
        return 0.0f;
    }
    return copysign(pow(ax, 1.0f / 3.0f), x);
}

static inline float srgb_to_lin_ch(float c) {
    float a = abs(c);
    float l = (a <= 0.04045f) ? (a / 12.92f) : pow((a + 0.055f) / 1.055f, 2.4f);
    return copysign(l, c);
}

static inline float lin_to_srgb_ch(float c) {
    float a = clamp(c, 0.0f, 1.0f);
    return (a <= 0.0031308f) ? (a * 12.92f) : (1.055f * safe_pow(a, 1.0f / 2.4f) - 0.055f);
}

static inline float3 srgb_to_lin(float3 c) {
    return float3(srgb_to_lin_ch(c.r), srgb_to_lin_ch(c.g), srgb_to_lin_ch(c.b));
}

static inline float3 lin_to_srgb(float3 c) {
    return float3(lin_to_srgb_ch(c.r), lin_to_srgb_ch(c.g), lin_to_srgb_ch(c.b));
}

// Björn Ottosson OKLab perceptual color space (preserves exact hue & saturation)
static inline float3 lin_rgb_to_oklab(float3 c) {
    float l = 0.4122214708f * c.r + 0.5363325363f * c.g + 0.0514459929f * c.b;
    float m = 0.2119034982f * c.r + 0.6806995451f * c.g + 0.1073969566f * c.b;
    float s = 0.0883024619f * c.r + 0.2817188376f * c.g + 0.6299787005f * c.b;
    float l_ = safe_cbrt(l);
    float m_ = safe_cbrt(m);
    float s_ = safe_cbrt(s);
    return float3(
        0.2104542553f * l_ + 0.7936177850f * m_ - 0.0040720468f * s_,
        1.9779984951f * l_ - 2.4285922050f * m_ + 0.4505937099f * s_,
        0.0259040371f * l_ + 0.7827717662f * m_ - 0.8086757660f * s_
    );
}

static inline float3 oklab_to_lin_rgb(float3 lab) {
    float l_ = lab.x + 0.3963377774f * lab.y + 0.2158037573f * lab.z;
    float m_ = lab.x - 0.1055613458f * lab.y - 0.0638541728f * lab.z;
    float s_ = lab.x - 0.0894841775f * lab.y - 1.2914855480f * lab.z;
    float l = l_ * l_ * l_;
    float m = m_ * m_ * m_;
    float s = s_ * s_ * s_;
    return float3(
        +4.0767416621f * l - 3.3077115913f * m + 0.2309699292f * s,
        -1.2684380046f * l + 2.6097574011f * m - 0.3413193965f * s,
        -0.0041960863f * l - 0.7034186147f * m + 1.7076147010f * s
    );
}

// Soft chroma gamut clamp keeping exact hue and perceptual lightness L
static inline float3 gamut_fit_srgb(float L, float a, float b) {
    float3 rgb = oklab_to_lin_rgb(float3(L, a, b));
    float mn = min(rgb.r, min(rgb.g, rgb.b));
    float mx = max(rgb.r, max(rgb.g, rgb.b));
    if (mn >= 0.0f && mx <= 1.0f) {
        return rgb;
    }
    float lo = 0.0f;
    float hi = 1.0f;
    for (int i = 0; i < 8; ++i) {
        float mid = 0.5f * (lo + hi);
        float3 t = oklab_to_lin_rgb(float3(L, a * mid, b * mid));
        float tmin = min(t.r, min(t.g, t.b));
        float tmax = max(t.r, max(t.g, t.b));
        if (tmin >= 0.0f && tmax <= 1.0f) {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    return clamp(oklab_to_lin_rgb(float3(L, a * lo, b * lo)), 0.0f, 1.0f);
}

static inline float3 classic_hsl_invert_srgb(float3 c) {
    c = clamp(c, 0.0f, 1.0f);
    float cmax = max(c.r, max(c.g, c.b));
    float cmin = min(c.r, min(c.g, c.b));
    float d = cmax - cmin;
    float L = 0.5f * (cmax + cmin);
    float S = (d < 1e-6f) ? 0.0f : d / max(1.0f - abs(2.0f * L - 1.0f), 1e-6f);
    float H = 0.0f;
    if (d >= 1e-6f) {
        if (cmax == c.r)      H = fmod((c.g - c.b) / d + 6.0f, 6.0f);
        else if (cmax == c.g) H = (c.b - c.r) / d + 2.0f;
        else                  H = (c.r - c.g) / d + 4.0f;
    }
    float L2 = clamp(1.0f - L, 0.0f, 0.94f);
    float C = (1.0f - abs(2.0f * L2 - 1.0f)) * S;
    float X = C * (1.0f - abs(fmod(H, 2.0f) - 1.0f));
    float m = L2 - 0.5f * C;
    float3 r;
    if (H < 1.0f)      r = float3(C, X, 0.0f);
    else if (H < 2.0f) r = float3(X, C, 0.0f);
    else if (H < 3.0f) r = float3(0.0f, C, X);
    else if (H < 4.0f) r = float3(0.0f, X, C);
    else if (H < 5.0f) r = float3(X, 0.0f, C);
    else               r = float3(C, 0.0f, X);
    return clamp(r + m, 0.0f, 1.0f);
}

// Convert unpremultiplied texture RGB to themed sRGB [0..1]
static inline float3 theme_to_srgb(float3 rgb, constant MTSDarkUniforms &u) {
    if (u.darkActive == 0u) {
        return clamp((u.isLinear != 0u) ? lin_to_srgb(rgb) : rgb, 0.0f, 1.0f);
    }
    if (u.style == 2u) {
        float3 srgb = (u.isLinear != 0u) ? lin_to_srgb(rgb) : rgb;
        return classic_hsl_invert_srgb(srgb);
    }
    float3 lin = (u.isLinear != 0u) ? rgb : srgb_to_lin(rgb);
    float3 lab = lin_rgb_to_oklab(lin);
    float L = clamp(lab.x, 0.0f, 1.0f);
    float C = length(lab.yz);
    float inv = clamp(1.0f - L, 0.0f, 1.0f);

    float L_inv;
    if (u.style == 1u) {
        // OLED Black: #FFFFFF -> #000000, #F2F3F7 -> #141417, #1D2023 -> #C7CBCF
        L_inv = 0.96f * safe_pow(inv, 0.48f);
        if (inv < 0.004f) {
            L_inv *= inv * 250.0f;
        }
    } else {
        // Graphite: #FFFFFF -> #101010, #F2F3F7 -> #252628, #1D2023 -> #C3C7CB
        const float L_lo = 0.175f;
        const float L_hi = 0.955f;
        L_inv = L_lo + (L_hi - L_lo) * safe_pow(inv, 0.64f);
    }

    float accent_w = smoothstep(0.045f, 0.155f, C);
    float L_accent = clamp(max(L, 0.635f), 0.55f, 0.87f);
    if (u.dimAccents > 0.5f) {
        L_accent *= 0.88f;
    }
    float L_out = mix(L_inv, L_accent, accent_w);
    float c_scale = mix(1.0f, (u.dimAccents > 0.5f) ? 0.82f : 0.94f, accent_w);
    return lin_to_srgb(gamut_fit_srgb(L_out, lab.y * c_scale, lab.z * c_scale));
}

static inline float3 read_srgb_clamped(texture2d<float, access::read> src, float2 p, uint2 maxCoord, uint isLinear) {
    uint2 c = uint2(clamp(p, float2(0.0f), float2(maxCoord)));
    float4 s = src.read(c);
    float3 rgb = (s.a > 0.002f && s.a < 0.999f) ? (s.rgb / s.a) : s.rgb;
    return clamp((isLinear != 0u) ? lin_to_srgb(rgb) : rgb, 0.0f, 1.0f);
}

// Signed distance to rounded box (negative inside, positive outside)
static inline float sd_rounded_box(float2 p, float2 halfSize, float r) {
    float2 q = abs(p) - halfSize + float2(r);
    return length(max(q, float2(0.0f))) + min(max(q.x, q.y), 0.0f) - r;
}

// Creamy 5x5 Gaussian backdrop blur (zero circular ring ghosts on sharp text strokes)
constant float kGaussW[5] = { 0.06136f, 0.24477f, 0.38774f, 0.24477f, 0.06136f };

static inline float3 sample_frosted_backdrop(texture2d<float, access::read> src,
                                             float2 center,
                                             float maxY,
                                             float stepPx,
                                             uint2 maxCoord,
                                             constant MTSDarkUniforms &u) {
    float3 acc = float3(0.0f);
    for (int j = -2; j <= 2; ++j) {
        float wy = kGaussW[j + 2];
        float sy = min(center.y + float(j) * stepPx, maxY);
        for (int i = -2; i <= 2; ++i) {
            float w = wy * kGaussW[i + 2];
            float sx = center.x + float(i) * stepPx * 1.15f;
            acc += read_srgb_clamped(src, float2(sx, sy), maxCoord, u.isLinear) * w;
        }
    }
    // Gentle saturation boost so colored MTS cards glow warmly through the frosted glass
    float luma = dot(acc, float3(0.2126f, 0.7152f, 0.0722f));
    acc = clamp(mix(float3(luma), acc, 1.18f), 0.0f, 1.0f);
    float3 avgIn = (u.isLinear != 0u) ? srgb_to_lin(acc) : acc;
    return theme_to_srgb(avgIn, u);
}

fragment float4 mts_dark_fs(VSOut in [[stage_in]],
                            texture2d<float, access::read> src [[texture(0)]],
                            constant MTSDarkUniforms &u [[buffer(0)]]) {
    uint w = src.get_width();
    uint h = src.get_height();
    uint2 maxCoord = uint2(w - 1u, h - 1u);
    uint2 coord = min(uint2(in.position.xy), maxCoord);
    float4 px = src.read(coord);

    float alpha = px.a;
    if (alpha <= 0.002f) {
        return px;
    }

    // Unpremultiply alpha so transparent FlutterOverlayView layers stay clean
    float invA = 1.0f / max(alpha, 0.002f);
    float3 rgb = (alpha < 0.999f) ? (px.rgb * invA) : px.rgb;
    float3 outSrgb = theme_to_srgb(rgb, u);

    // Optional Liquid Glass navigation effect (bottom floating dock + subtle top status-bar frost)
    if (u.glassMode != 0u && alpha > 0.98f && h > 400u && w > 240u) {
        float sc = max(u.scale, 1.0f);
        float fw = float(w);
        float fh = float(h);
        float2 pos = float2(coord);
        float safeBot = clamp(u.safeBottomPx, 0.0f, fh * 0.15f);
        float safeTop = clamp(u.safeTopPx, 0.0f, fh * 0.15f);

        // 1) Floating Liquid Glass capsule hugging Flutter's 56 pt BottomNavigationBar
        float pillTop = fh - safeBot - 56.0f * sc;
        float pillBot = fh - max(safeBot + 1.0f * sc, 3.0f * sc);
        float zoneTop = pillTop - 2.0f * sc;

        if (pos.y >= zoneTop && pillBot > pillTop + 28.0f * sc) {
            float barMidY = clamp(0.5f * (pillTop + pillBot), 0.0f, fh - 1.0f);
            float3 sL = read_srgb_clamped(src, float2(3.5f * sc, barMidY), maxCoord, u.isLinear);
            float3 sR = read_srgb_clamped(src, float2(fw - 3.5f * sc, barMidY), maxCoord, u.isLinear);
            float3 sB = read_srgb_clamped(src, float2(fw * 0.5f, fh - 2.0f * sc), maxCoord, u.isLinear);
            float flatErr = max(length(sL - sR), length(sL - sB));
            float barLuma = dot(sL, float3(0.2126f, 0.7152f, 0.0722f));
            float barChroma = max(sL.r, max(sL.g, sL.b)) - min(sL.r, min(sL.g, sL.b));

            // Only engage on flat neutral light surfaces (Flutter's tab bar), not cameras/maps/banners
            if (flatErr < 0.06f && barLuma > 0.78f && barChroma < 0.08f) {
                float3 rawBarBg = (sL + sR + sB) * (1.0f / 3.0f);
                float3 rawCur = clamp((u.isLinear != 0u) ? lin_to_srgb(rgb) : rgb, 0.0f, 1.0f);

                // Strictly separate bar background from crisp tab icons & Cyrillic text labels
                float distToBg = length(rawCur - rawBarBg);
                float bgMask = 1.0f - smoothstep(0.02f, 0.21f, distToBg);

                // Gently melt Flutter's pale gray top hairline divider (whether bar is 54..60 pt)
                float rawLuma = dot(rawCur, float3(0.2126f, 0.7152f, 0.0722f));
                float rawChroma = max(rawCur.r, max(rawCur.g, rawCur.b)) - min(rawCur.r, min(rawCur.g, rawCur.b));
                if (pos.y >= pillTop - 2.0f * sc && pos.y <= pillTop + 5.0f * sc && rawChroma < 0.04f && rawLuma > 0.76f) {
                    bgMask = max(bgMask, 1.0f - smoothstep(0.16f, 0.30f, distToBg));
                }

                if (bgMask > 0.005f) {
                    float marginX = 9.0f * sc;
                    float2 center = float2(fw * 0.5f, 0.5f * (pillTop + pillBot));
                    float2 halfSz = float2(max(fw * 0.5f - marginX, 40.0f * sc),
                                           0.5f * (pillBot - pillTop));
                    float radius = min(halfSz.y * 0.98f, 28.5f * sc);

                    float2 rel = pos - center;
                    float d = sd_rounded_box(rel, halfSz, radius);

                    // Mirror-continue live scrolling page content just above the tab bar
                    float contentEdgeY = max(pillTop - 1.5f * sc, 0.0f);
                    float dy = max(pos.y - pillTop, 0.0f);

                    // Subtle Liquid Glass radial edge refraction inside the capsule rim
                    float2 samplePos = float2(pos.x, contentEdgeY - dy * 0.72f);
                    if (d < 0.0f) {
                        float edgeBand = 1.0f - smoothstep(0.0f, 11.0f * sc, -d);
                        float rlen = length(rel);
                        float2 dir = (rlen > 1e-3f) ? (rel / rlen) : float2(0.0f, -1.0f);
                        samplePos -= dir * (edgeBand * 6.5f * sc);
                    }

                    float ny = clamp((pos.y - pillTop) / max(pillBot - pillTop, 1.0f), 0.0f, 1.0f);
                    float nx = clamp(rel.x / max(halfSz.x, 1.0f), -1.0f, 1.0f);
                    float blurStep = (d < 0.0f) ? ((4.0f + ny * 2.8f) * sc) : (3.8f * sc);
                    float3 backdrop = sample_frosted_backdrop(src, samplePos, contentEdgeY, blurStep, maxCoord, u);

                    float inside = 1.0f - smoothstep(-0.65f * sc, 0.65f * sc, d);
                    float outerFade = exp(-max(pos.y - pillBot, 0.0f) / (12.0f * sc)) * 0.20f;

                    float3 glassColor;
                    float3 outerColor;
                    if (u.darkActive != 0u) {
                        bool isOled = (u.style == 1u);
                        float3 tintTop = isOled ? float3(0.180f, 0.190f, 0.225f) : float3(0.232f, 0.244f, 0.282f);
                        float3 tintBot = isOled ? float3(0.072f, 0.077f, 0.095f) : float3(0.112f, 0.118f, 0.140f);
                        float3 tint = mix(tintTop, tintBot, ny);
                        glassColor = mix(backdrop * 1.12f, tint, isOled ? 0.64f : 0.62f);

                        // Top curved liquid sheen + subtle bottom refraction bounce
                        float topSheen = exp(-ny * 4.8f) * (0.110f + 0.040f * (1.0f - abs(nx)));
                        float botBounce = exp(-(1.0f - ny) * 6.5f) * 0.045f;
                        glassColor += float3(topSheen + botBounce);

                        // Crisp 1.1 pt Fresnel rim highlight around the rounded capsule
                        float rim = exp(-abs(d + 0.55f * sc) / (0.58f * sc));
                        float rimBias = mix(1.00f, 0.36f, smoothstep(0.0f, 0.80f, ny));
                        rimBias += 0.34f * smoothstep(0.62f, 1.0f, ny);
                        rimBias *= (0.86f + 0.18f * cos(nx * 2.1f));
                        glassColor += float3(0.90f, 0.93f, 1.00f) * (rim * 0.42f * rimBias);

                        // Clean serene bezel + soft drop shadow behind floating capsule
                        float3 recessBase = isOled ? float3(0.0f, 0.0f, 0.0f) : float3(0.047f, 0.048f, 0.054f);
                        float shadow = exp(-max(d, 0.0f) / (7.5f * sc)) * 0.56f;
                        outerColor = mix(recessBase, backdrop * 0.50f, outerFade) * (1.0f - shadow);
                    } else {
                        float3 tintTop = float3(0.990f, 0.993f, 1.000f);
                        float3 tintBot = float3(0.905f, 0.920f, 0.952f);
                        float3 tint = mix(tintTop, tintBot, ny);
                        glassColor = mix(backdrop, tint, 0.60f);

                        float topSheen = exp(-ny * 4.5f) * 0.12f;
                        glassColor = clamp(glassColor + float3(topSheen), 0.0f, 1.0f);

                        // Luminous white inner rim + crisp subtle dark outer border for contrast on white
                        float innerRim = exp(-abs(d + 0.85f * sc) / (0.68f * sc));
                        float outerEdge = exp(-abs(d - 0.35f * sc) / (0.52f * sc));
                        glassColor = mix(glassColor, float3(1.0f), innerRim * 0.78f);
                        glassColor -= float3(0.16f, 0.17f, 0.21f) * (outerEdge * 0.58f);

                        float shadow = exp(-max(d, 0.0f) / (9.0f * sc)) * 0.16f;
                        outerColor = mix(float3(0.942f, 0.948f, 0.964f), backdrop, outerFade) - float3(shadow);
                    }

                    // Fade out cleanly at the very top of zoneTop so there is no hard cut above the dock
                    float zoneFade = smoothstep(zoneTop, pillTop, pos.y);
                    float3 dockComposite = mix(outerColor, glassColor, inside);
                    float effMask = bgMask * ((d < 0.0f) ? 1.0f : zoneFade);
                    outSrgb = clamp(mix(outSrgb, dockComposite, effMask), 0.0f, 1.0f);
                }
            }
        }
        // 2) Subtle translucent frosted glass strip under the top status bar
        else if (safeTop >= 18.0f * sc && pos.y <= safeTop + 2.0f * sc) {
            float ny = clamp(pos.y / max(safeTop, 1.0f), 0.0f, 1.0f);
            float3 sTop = read_srgb_clamped(src, float2(fw * 0.5f, safeTop + 6.0f * sc), maxCoord, u.isLinear);
            float3 sCur = clamp((u.isLinear != 0u) ? lin_to_srgb(rgb) : rgb, 0.0f, 1.0f);
            float topBgMask = 1.0f - smoothstep(0.04f, 0.18f, length(sCur - sTop));
            if (topBgMask > 0.01f) {
                float3 frost = (u.darkActive != 0u)
                    ? float3(0.135f, 0.142f, 0.165f)
                    : float3(0.955f, 0.965f, 0.985f);
                float strength = (1.0f - smoothstep(0.45f, 1.0f, ny)) * 0.24f * topBgMask;
                outSrgb = mix(outSrgb, frost, strength);
            }
        }
    }

    float3 outRgb = (u.isLinear != 0u) ? srgb_to_lin(outSrgb) : outSrgb;
    return float4(outRgb * alpha, alpha);
}
