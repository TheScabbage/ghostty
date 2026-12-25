#version 430 core

#define MAX_SCROLL_REGIONS 8

layout(binding = 1, std140) uniform Globals {
    uniform vec3  iResolution;
    uniform float iTime;
    uniform float iTimeDelta;
    uniform float iFrameRate;
    uniform int   iFrame;
    uniform float iChannelTime[4];
    uniform vec3  iChannelResolution[4];
    uniform vec4  iMouse;
    uniform vec4  iDate;
    uniform float iSampleRate;
    uniform vec4  iCurrentCursor;
    uniform vec4  iPreviousCursor;
    uniform vec4  iCurrentCursorColor;
    uniform vec4  iPreviousCursorColor;
    uniform int   iCurrentCursorStyle;
    uniform int   iPreviousCursorStyle;
    uniform int   iCursorVisible;
    uniform float iTimeCursorChange;
    uniform float iTimeFocus;
    uniform int iFocus;
    uniform vec3  iPalette[256];
    uniform vec3  iBackgroundColor;
    uniform vec3  iForegroundColor;
    uniform vec3  iCursorColor;
    uniform vec3  iCursorText;
    uniform vec3  iSelectionForegroundColor;
    uniform vec3  iSelectionBackgroundColor;
    uniform vec4  iScrollRegion[MAX_SCROLL_REGIONS];
    uniform vec4  iScrollOffset[MAX_SCROLL_REGIONS];
    uniform int   iScrollRegionCount;
    uniform vec4  iGrid;
};

#define CURSORSTYLE_BLOCK        0
#define CURSORSTYLE_BLOCK_HOLLOW 1
#define CURSORSTYLE_BAR          2
#define CURSORSTYLE_UNDERLINE    3
#define CURSORSTYLE_LOCK         4

layout(binding = 0) uniform sampler2D iChannel0;

// The frame's background alone: the background color or image and the
// cell backgrounds, without text.
layout(binding = 1) uniform sampler2D iChannel1;

// One texel per cell. r is how far text that appeared in the cell has
// faded in. Its size is iChannelResolution[2].
layout(binding = 2) uniform sampler2D iChannel2;

// The page of content that scrolled out of each scroll region, stored at
// the region's own position. iScrollOffset[i].y says how much of it is
// known and which edge it's past.
layout(binding = 3) uniform sampler2D iChannel3;

layout(location = 0) in vec4 gl_FragCoord;
layout(location = 0) out vec4 _fragColor;

#define texture2D texture

// The column and row of the cell at p (in fragCoord space), counting from
// the top left of the grid. Outside the grid it's out of range.
ivec2 gridCell(vec2 p) {
    return ivec2(floor((p - iGrid.xy) / iGrid.zw));
}

// How far the text in the cell at p has faded in since it appeared: 0
// when it just appeared, 1 once settled. 1 outside the grid.
float cellFadeIn(vec2 p) {
    ivec2 cell = gridCell(p);
    ivec2 size = ivec2(iChannelResolution[2].xy);
    if (any(lessThan(cell, ivec2(0))) || any(greaterThanEqual(cell, size))) return 1.0;
    return texelFetch(iChannel2, cell, 0).r;
}

void mainImage( out vec4 fragColor, in vec2 fragCoord );
void main() { mainImage (_fragColor, gl_FragCoord.xy); }
