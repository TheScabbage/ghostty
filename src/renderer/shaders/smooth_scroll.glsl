// Smooth scrolling.
//
// Ghostty records which regions of the screen scrolled and springs a pixel
// offset per region back to zero. This draws each region's content displaced
// by its offset.
//
// List it before any other custom shader so they run on the shifted image,
// and let a later shader draw the cursor so the moving text doesn't carry it:
//
//   custom-shader = smooth_scroll.glsl
//   custom-shader = <cursor shader>.glsl
//   custom-shader-hide-cursor = true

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
        // Where the content hasn't arrived yet, the sample is clamped to
        // the region's edge row, which stretches that row's background
        // (with its transparency) over the gap. Clamping also keeps the
        // sample off a status line or a neighbouring split.
        src.y = clamp(fragCoord.y + iScrollOffset[i].x, lo.y + 0.5, hi.y - 0.5);
        break;
    }

    fragColor = texture(iChannel0, src / iResolution.xy);
}
