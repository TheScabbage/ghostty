// Keeps the page of content that scrolled out of each scroll region, for
// custom shaders to draw in the gap a smooth scroll leaves (iChannel3).
//
// Ghostty runs this itself, before the custom shaders, on frames where the
// content of a region moved. Here iChannel0 is the last frame, before any
// custom shader, and iChannel3 is the page from before the move.
//
// The page is the region-sized block of content right past one edge of the
// region, stored at the region's own position. The sign of iScrollOffset.y
// says which edge.

void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    fragColor = vec4(0.0);

    for (int i = 0; i < MAX_SCROLL_REGIONS; i++) {
        if (i >= iScrollRegionCount) break;

        vec4 r = iScrollRegion[i];
        vec2 lo = r.xy;
        vec2 hi = r.xy + r.zw;
        if (any(lessThan(fragCoord, lo)) || any(greaterThanEqual(fragCoord, hi))) continue;

        float known = iScrollOffset[i].y;
        if (known == 0.0) break;

        // Where this pixel of the page is relative to the region, and
        // where its content was in the last frame.
        float y = fragCoord.y + (known > 0.0 ? r.w : -r.w);
        y += iScrollOffset[i].z;

        // It was in the region, or already past the edge.
        vec2 size = iResolution.xy;
        if (y >= lo.y && y < hi.y) {
            fragColor = texture(iChannel0, vec2(fragCoord.x, y) / size);
        } else {
            y += y < lo.y ? r.w : -r.w;
            y = clamp(y, lo.y + 0.5, hi.y - 0.5);
            fragColor = texture(iChannel3, vec2(fragCoord.x, y) / size);
        }
        break;
    }
}
