// SPDX-FileCopyrightText: 2026 Phosphor Works Team
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Bad Apple Mesh: what the passes share.
//
// The target heat (heat.frag, iChannel0) holds the state, one texel per pixel:
//   r = the heat of the boxes: the lit dots, spread over the dot pitch, with decay
//   g = the count of scene cuts (the same in each texel)
//   b = the heat of each dot, as the 2D pack has it, for the flat view
//   a = signalAge(1) of the frame, to see the next cut
// The target scene (boxes.vert, boxes.frag, iChannel1) holds the field. effect.frag shows it.

const float TAU = 6.28318530718;
// The most boxes: the mesh pass of metadata.json has MaxCols * 30
// vertices and MaxRows + 1 instances. Change them together.
const int MaxCols = 320;
const int MaxRows = 240;
const vec3 kHot = vec3(0.86, 0.98, 1.0);
const vec3 kCyan = vec3(34.0, 211.0, 238.0) / 255.0;
const vec3 kViolet = vec3(168.0, 85.0, 247.0) / 255.0;
const vec3 kBack = vec3(0.008, 0.010, 0.022);

vec3 heatColor(float h)
{
    vec3 c = mix(kViolet, kCyan, smoothstep(0.30, 0.70, h));
    return mix(c, kHot, smoothstep(0.88, 1.0, h));
}

float hash11(float n)
{
    return fract(sin(n * 12.9898 + 78.233) * 43758.5453);
}

// The 4:3 picture of the player, in the middle of the pane's grid: origin and size in uv.
// The grid leaves out the padding and the pane's docks, such as the header of
// Agent Fleet, so the picture matches what the player draws.
vec4 pictureRect()
{
    vec4 grid = gridUvRect();
    vec2 gridSize = grid.zw - grid.xy;
    float aspect = gridSize.x * iResolution.x / max(gridSize.y * iResolution.y, 1.0);
    vec2 size = aspect > 4.0 / 3.0 ? vec2((4.0 / 3.0) / aspect, 1.0) : vec2(1.0, aspect * 0.75);
    return vec4(grid.xy + (1.0 - size) * 0.5 * gridSize, size * gridSize);
}

// The boxes in use: grid columns (the parameter grid), and the rows that
// keep the boxes square on the 4:3 picture.
ivec2 gridSize()
{
    int cols = clamp(int(round(p_grid)), 16, MaxCols);
    return ivec2(cols, clamp(int(round(float(cols) * 0.75)), 12, MaxRows));
}

// The pack acts on the pane: active is 1, and the player draws (signal 3 is 1).
// Before the first frame the pane still shows what it held before.
bool playing()
{
    return p_active > 0.5 && signalValue(3) > 0.5;
}

float cutCount(sampler2D state)
{
    return texelFetch(state, ivec2(0), 0).g;
}

// The flat view in place of the field: flip 1 on every second scene, flip 2
// until signal 2 (the player's flip point) is 1.
bool flatView(sampler2D state)
{
    if (p_flip > 1.5)
        return signalValue(2) < 0.5;
    return p_flip > 0.5 && mod(cutCount(state), 2.0) > 0.5;
}
