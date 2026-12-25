// Smooth scrolling, and fading in text that appears.
//
// Ghostty records which regions of the screen scrolled and springs a pixel
// offset per region back to zero. This draws each region's content displaced
// by its offset, with the content that scrolled out of the region following
// it. Text that pops in without scrolling dissolves in over its
// cell's background (see `text-fade-in-duration`).
//
// List it before any other custom shader so they run on the shifted image,
// and let a later shader draw the cursor so the moving text doesn't carry it:
//
//   custom-shader = smooth_scroll.glsl
//   custom-shader = <cursor shader>.glsl
//   custom-shader-hide-cursor = true

// Text that pops in dissolves in: each pixel turns on once the fade passes
// a noise value, sweeping roughly left to right through the cell like a
// pen, and glyph pixels glow as they turn on.
const float FADE_GRAIN    = 1.5;  // size of a noise speck, in px
const float FADE_SWEEP    = 0.4;  // 0 = pure noise, 1 = a clean left-to-right wipe
const float FADE_SOFTNESS = 0.2;  // width of the dissolving edge, in fade progress
const float FADE_GLOW     = 1.5;  // brightening of glyph pixels on the edge

float fadeHash(vec2 p) {
    return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453);
}

// Smooth noise from 0 to 1.
float fadeNoise(vec2 p) {
    vec2 i = floor(p);
    vec2 f = p - i;
    f = f * f * (3.0 - 2.0 * f);
    return mix(
        mix(fadeHash(i), fadeHash(i + vec2(1.0, 0.0)), f.x),
        mix(fadeHash(i + vec2(0.0, 1.0)), fadeHash(i + vec2(1.0, 1.0)), f.x),
        f.y);
}

// The frame at p, with any text there that's fading in drawn part of the
// way in.
vec4 frameAt(vec2 p) {
    vec4 color = texture(iChannel0, p / iResolution.xy);
    float t = cellFadeIn(p);
    if (t >= 1.0) return color;

    vec4 bg = texture(iChannel1, p / iResolution.xy);

    // Where in its cell p is, from 0 at the left edge to 1 at the right.
    float across = fract((p.x - iGrid.x) / iGrid.z);
    float threshold = mix(fadeNoise(p / FADE_GRAIN), across, FADE_SWEEP);

    // 0 until the fade reaches this pixel's threshold, then 1 a little
    // after. Stretched so every pixel is on by the end.
    float on = smoothstep(threshold, threshold + FADE_SOFTNESS, t * (1.0 + FADE_SOFTNESS));
    float edge = 4.0 * on * (1.0 - on);

    vec4 text = color + (color - bg) * FADE_GLOW * edge;
    return mix(bg, text, on);
}

void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    vec2 src = fragCoord;

    for (int i = 0; i < MAX_SCROLL_REGIONS; i++) {
        if (i >= iScrollRegionCount) break;

        // xy is the minimum corner, zw the size, in fragCoord space.
        vec4 r = iScrollRegion[i];
        vec2 lo = r.xy;
        vec2 hi = r.xy + r.zw;
        if (any(lessThan(fragCoord, lo)) || any(greaterThanEqual(fragCoord, hi))) continue;

        // The offset is already signed for this backend's y direction.
        src.y = fragCoord.y + iScrollOffset[i].x;

        // Past the region's edge is the content that scrolled out.
        float known = iScrollOffset[i].y;
        bool below = src.y < lo.y && src.y > lo.y + known;
        bool above = src.y >= hi.y && src.y < hi.y + known;
        if (below || above) {
            src.y += below ? r.w : -r.w;
            fragColor = texture(iChannel3, src / iResolution.xy);
            return;
        }

        // Where that isn't known, the sample is clamped to the region's
        // edge row, which stretches that row's background (with its
        // transparency) over the gap. Clamping also keeps the sample off a
        // status line or a neighbouring split.
        src.y = clamp(src.y, lo.y + 0.5, hi.y - 0.5);
        break;
    }

    fragColor = frameAt(src);
}
