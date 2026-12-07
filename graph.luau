-- SPDX-FileCopyrightText: 2026 Phosphor Works Team
-- SPDX-License-Identifier: GPL-3.0-or-later

-- Bad Apple as a render graph: the frames of the video live in a storage
-- buffer, and the GPU picks the frame of the audio clock (signal 0).
--
-- specFor(view, options) gives the graph spec of one view:
--   "2d"        the braille picture with the phosphor decay and sparks
--   "mesh"      the field of boxes that bounce, with sparks over it
--   "crossfade" both views, mixed by the view of each cut (flip mode), or by
--               the uniform mix that the script raises (--flip-at)
--
-- All three specs have the same buffers and uniforms, so a graph_update from
-- one view to another keeps the video ring, the boxes, the sparks and the
-- state. The targets of a view that both specs have (heat2d, field) keep their
-- contents too.
--
-- The passes, in order:
--   tick      1 invocation: the frame of signal 0, its slot in the ring, the
--             scene cuts (signal 1), the flip (signal 2), the view, the bass
--   field     a box for each patch of the picture: its heat, and a damped
--             spring for its height, pumped by its band of the spectrum
--   spawn     a spark at some lit dots on an edge of the picture
--   move      the sparks rise, drift and fade, and add their light to the
--             glow buffer of each view that the graph shows
--   boxes     (mesh, crossfade) the field of boxes in 3D
--   heat2d    (2d, crossfade) the phosphor heat of the braille text
--   look2d    (2d, crossfade) the colors of the flat view
--   look3d    (mesh, crossfade) the colors of the field view
--   crossfade (crossfade) the mix of the two views
local graph = {}

-- The ring of frames: each slot holds one frame, after a header of 16 bytes
-- whose first word is the frame number plus 1 (0 is an empty slot).
graph.SLOTS = 128
graph.HEADER = 16
-- The most boxes: the mesh pass has MaxCols * 30 vertices and MaxRows + 1
-- instances (the last instance is the floor).
local MAX_COLS = 320
local MAX_ROWS = 240
local SPARKS = 16384
-- The glow buffers: one uint for each cell of this grid over the canvas.
local GLOW_W = 480
local GLOW_H = 360

-- The state buffer. The first 32 bytes come back to the script in
-- on_graph_frame (want, shown, slot, cuts, flipped, misses, head, view).
graph.STATE_LAYOUT = "uint want; uint shown; uint slot; uint cuts; uint flipped; uint misses; uint head; "
    .. "uint view; float cut_age; float fade; float bass_mean; float kick; uint fresh; uint missed; "
    .. "uint pad0; uint pad1;"
graph.READBACK = 32

-- The bytes of one packed frame (np.packbits of width x height dots), and
-- of its slot, rounded up to 16 bytes.
function graph.frameBytes(width: number, height: number): number
    return (width * height + 7) // 8
end

function graph.slotBytes(width: number, height: number): number
    local packed = graph.frameBytes(width, height)
    return graph.HEADER + ((packed + 15) // 16) * 16
end

-- The uniforms: name, default, minimum, maximum. The script replaces the
-- defaults with the values of the configuration.
graph.UNIFORMS = {
    { "trail", 0.9, 0.1, 4.0 }, -- the trail time of the flat view
    { "sink", 1.6, 0.1, 6.0 }, -- the time a box takes to cool
    { "bloom", 0.6, 0.0, 2.0 },
    { "bloom_radius", 7.0, 1.0, 24.0 },
    { "kick", 0.012, 0.0, 0.05 },
    { "flash", 0.35, 0.0, 1.0 },
    { "grid", 240.0, 16.0, 320.0 },
    { "height", 0.24, 0.0, 1.5 },
    { "pump", 0.22, 0.0, 1.0 },
    { "floor_glow", 0.5, 0.0, 2.0 },
    { "orbit", 0.25, 0.0, 1.0 },
    { "flip", 0.0, 0.0, 2.0 }, -- 1: the view changes at each cut. 2: at signal 2
    { "sparks", 0.5, 0.0, 1.0 }, -- how many edge dots start a spark
    { "spark_life", 1.2, 0.2, 4.0 }, -- seconds
    { "spark_glow", 1.0, 0.0, 3.0 },
    { "bounce", 0.5, 0.0, 1.0 }, -- how much the boxes overshoot
    { "fade_time", 0.35, 0.05, 3.0 }, -- seconds of the crossfade at a cut
    { "mix", -1.0, -1.0, 1.0 }, -- -1: the GPU mixes by the view of the cut. 0 to 1: this mix
}

local COMMON = [[
const float TAU = 6.28318530718;
const vec3 kHot = vec3(0.86, 0.98, 1.0);
const vec3 kCyan = vec3(34.0, 211.0, 238.0) / 255.0;
const vec3 kViolet = vec3(168.0, 85.0, 247.0) / 255.0;
const vec3 kBack = vec3(0.008, 0.010, 0.022);
const float FieldW = 4.0;
const float FieldH = 3.0;
const float Focal = 1.9;

vec3 heatColor(float h)
{
    vec3 c = mix(kViolet, kCyan, smoothstep(0.30, 0.70, h));
    return mix(c, kHot, smoothstep(0.88, 1.0, h));
}

float hash11(float n)
{
    return fract(sin(n * 12.9898 + 78.233) * 43758.5453);
}

// A hash of three numbers to [0, 1). Unsigned arithmetic wraps.
float hash13(uvec3 p)
{
    uint h = p.x * 0x8da6b343u ^ p.y * 0xd8163841u ^ p.z * 0xcb1ab31fu;
    h ^= h >> 16u;
    h *= 0x7feb352du;
    h ^= h >> 15u;
    h *= 0x846ca68bu;
    h ^= h >> 16u;
    return float(h >> 8u) * (1.0 / 16777216.0);
}

// The player draws while signal 3 is 1. Before its first frame the pane
// shows as it is.
bool playing()
{
    return signalValue(3) > 0.5;
}

// The mix of the two views: 0 is flat, 1 is the field. u_mix from 0 to 1 is
// the script's value (--flip-at). Below 0 the GPU mixes by the view of the cut.
float viewMix(float gpu)
{
    return u_mix >= 0.0 ? u_mix : gpu;
}

// The 4:3 picture of the player, in the middle of the pane's grid: origin and size in uv.
vec4 pictureRect()
{
    vec4 grid = gridUvRect();
    vec2 gridSize = grid.zw - grid.xy;
    float aspect = gridSize.x * iResolution.x / max(gridSize.y * iResolution.y, 1.0);
    vec2 size = aspect > 4.0 / 3.0 ? vec2((4.0 / 3.0) / aspect, 1.0) : vec2(1.0, aspect * 0.75);
    return vec4(grid.xy + (1.0 - size) * 0.5 * gridSize, size * gridSize);
}

// The boxes in use: the columns of u_grid, and the rows that keep the boxes
// square on the 4:3 picture.
ivec2 gridSize()
{
    int cols = clamp(int(round(u_grid)), 16, MaxCols);
    return ivec2(cols, clamp(int(round(float(cols) * 0.75)), 12, MaxRows));
}

// The camera: each cut gives a new angle and height. The first view is the
// front. The distance is the smallest that keeps the 8 corners of the field's
// bounds (with the tallest boxes) inside the frame, with a margin.
vec3 cameraPosition(float cuts, out mat3 basis)
{
    float yaw = (cuts < 0.5 ? 0.0 : (hash11(cuts) * 2.0 - 1.0) * 0.7) + 0.3 * sin(timeAngle(u_orbit));
    float pitch = mix(0.42, 0.70, cuts < 0.5 ? 0.4 : hash11(cuts + 17.0));
    vec3 z = vec3(cos(pitch) * sin(yaw), sin(pitch), cos(pitch) * cos(yaw));
    vec3 x = normalize(cross(vec3(0.0, 1.0, 0.0), z));
    vec3 y = cross(z, x);
    basis = mat3(x, y, z);
    float aspect = iResolution.x / max(iResolution.y, 1.0);
    float top = u_height * (1.0 + u_pump);
    const float margin = 0.9;
    float dist = 0.0;
    for (int i = 0; i < 8; ++i) {
        vec3 c = vec3((i & 1) != 0 ? FieldW : -FieldW, (i & 2) != 0 ? top * 2.0 : 0.0,
                      (i & 4) != 0 ? FieldH : -FieldH) * 0.5;
        vec3 v = transpose(basis) * c;
        dist = max(dist, v.z + max(abs(v.x) * Focal / aspect, abs(v.y) * Focal) / margin);
    }
    return dist * z;
}

// Vulkan clip coordinates of a world position: Y down, Z from 0 to W.
vec4 projectPoint(vec3 p, float cuts)
{
    mat3 basis;
    vec3 eye = cameraPosition(cuts, basis);
    vec3 view = transpose(basis) * (p - eye);
    float aspect = iResolution.x / max(iResolution.y, 1.0);
    const float nearPlane = 0.05, farPlane = 30.0;
    return vec4(view.x * Focal / aspect, -view.y * Focal,
                farPlane / (nearPlane - farPlane) * view.z + farPlane * nearPlane / (nearPlane - farPlane), -view.z);
}

// The light of the sparks, from the sum in a glow buffer.
vec3 sparkLight(float g)
{
    float a = 1.0 - exp(-g * 1.6);
    return mix(kViolet, mix(kCyan, kHot, smoothstep(0.6, 1.0, a)), smoothstep(0.0, 0.5, a)) * a * u_spark_glow;
}
]]

-- Dot i of a frame is byte i >> 3, bit 7 - (i & 7) of np.packbits. In the
-- little-endian words of the slot, that is word i >> 5, bit
-- ((i >> 3) & 3) * 8 + 7 - (i & 7). The frame starts after the header.
local DOTS = [[
bool dotLit(uint slot, uint x, uint y)
{
    uint i = y * FrameW + x;
    uint word = video.words[slot * SlotWords + 4u + (i >> 5u)];
    return ((word >> (((i >> 3u) & 3u) * 8u + 7u - (i & 7u))) & 1u) != 0u;
}
]]

-- A blur of 6 x 6 cells of a glow buffer, in units of full sparks.
local function glowAt(buffer: string): string
    return ([[
float glowAt(vec2 uv)
{
    vec2 g = uv * vec2(GlowW, GlowH) - 0.5;
    ivec2 c = ivec2(floor(g));
    float sum = 0.0;
    for (int y = -2; y <= 3; ++y) {
        for (int x = -2; x <= 3; ++x) {
            ivec2 p = c + ivec2(x, y);
            if (p.x < 0 || p.y < 0 || p.x >= int(GlowW) || p.y >= int(GlowH))
                continue;
            vec2 d = vec2(p) - g;
            sum += float(BUF.cell[p.y * int(GlowW) + p.x]) * exp(-dot(d, d) * 0.45);
        }
    }
    return sum / 256.0;
}
]]):gsub("BUF", buffer)
end

local TICK = [[
#include "consts"
#include "common"
#include <terminal_audio.glsl>

void pCompute(uvec3 id)
{
    float dt = clamp(iTimeDelta, 0.0, 0.1);
    // A signal counts only when it was set after the first step of the
    // graph: an earlier run leaves its signals on the pane.
    float made = uGraphTime.y;
    state.fresh = 0u;
    if (signalAge(0) < made && signalValue(0) >= 0.0)
        state.want = uint(signalValue(0)) + 1u;
    if (state.want != 0u && state.want != state.shown) {
        uint slot = (state.want - 1u) % Slots;
        if (video.words[slot * SlotWords] == state.want) {
            state.shown = state.want;
            state.slot = slot;
            state.fresh = 1u;
        } else if (state.missed != state.want) {
            // The script has not written this frame yet: keep the last one.
            state.missed = state.want;
            state.misses += 1u;
        }
    }

    // A cut: signal 1 is set again, so its age falls below the age of the last frame.
    float age = min(signalAge(1), 60.0);
    if (signalValue(1) > 0.5 && signalAge(1) < made && age < state.cut_age - 1e-4)
        state.cuts += 1u;
    state.cut_age = age;
    if (signalValue(2) > 0.5 && signalAge(2) < made)
        state.flipped = 1u;

    // The view: 1 the field, 0 flat. Flip 1 shows the flat picture on every
    // second scene, flip 2 until signal 2.
    uint view = 1u;
    if (u_flip > 1.5)
        view = state.flipped;
    else if (u_flip > 0.5)
        view = (state.cuts & 1u) == 1u ? 0u : 1u;
    state.view = view;
    float goal = float(view);
    if (!playing() || state.shown == 0u) {
        state.fade = goal;
    } else {
        float stepSize = dt / max(u_fade_time, 0.01);
        state.fade = clamp(goal, state.fade - stepSize, state.fade + stepSize);
    }

    // A kick: the bass rises above its running mean.
    float bass = clamp(getBass(), 0.0, 1.0);
    state.kick = max(bass - state.bass_mean - 0.06, 0.0);
    state.bass_mean = mix(state.bass_mean, bass, clamp(dt * 3.0, 0.0, 1.0));
}
]]

local FIELD = [[
#include "consts"
#include "common"
#include <terminal_audio.glsl>
]] .. DOTS .. [[

// One invocation for each box: the dots of its patch of the frame give its
// heat. A damped spring moves its height toward heat x height, pumped by
// the band of the spectrum under its column, and kicked by the bass.
void pCompute(uvec3 id)
{
    ivec2 grid = gridSize();
    if (int(id.x) >= grid.x || int(id.y) >= grid.y)
        return;
    uint index = id.y * uint(MaxCols) + id.x;
    vec4 box = boxes.box[index];
    float dt = clamp(iTimeDelta, 0.0, 0.1);

    float cover = 0.0;
    if (playing() && state.shown != 0u) {
        uint x0 = id.x * FrameW / uint(grid.x);
        uint x1 = max((id.x + 1u) * FrameW / uint(grid.x), x0 + 1u);
        uint y0 = id.y * FrameH / uint(grid.y);
        uint y1 = max((id.y + 1u) * FrameH / uint(grid.y), y0 + 1u);
        float count = 0.0;
        for (uint y = y0; y < y1; ++y)
            for (uint x = x0; x < x1; ++x)
                count += dotLit(state.slot, x, y) ? 1.0 : 0.0;
        cover = count / float((x1 - x0) * (y1 - y0));
    }
    float lit = smoothstep(0.05, 0.5, cover);
    float heat = clamp(max(lit, box.x - dt / u_sink), 0.0, 1.0);

    int bands = max(iAudioSpectrumSize, 1);
    float band = audioBar(min(int(float(id.x) / float(grid.x) * float(bands)), bands - 1));
    float goal = u_height * heat * (1.0 + u_pump * band);
    // Stiffness 160 (2 Hz), damping from 0.2 to 1 of the critical value.
    const float stiffness = 160.0;
    float damping = mix(2.0, 0.4, u_bounce) * sqrt(stiffness);
    float velocity = box.z + ((goal - box.y) * stiffness - box.z * damping) * dt;
    velocity += state.kick * u_pump * heat * 6.0 * u_bounce;
    float height = clamp(box.y + velocity * dt, 0.0, u_height * (1.0 + u_pump) * 1.5);
    if (height <= 0.0 && velocity < 0.0)
        velocity = 0.0;
    boxes.box[index] = vec4(heat, height, velocity, lit);
}
]]

local SPAWN = [[
#include "consts"
#include "common"
]] .. DOTS .. [[

// One invocation for each dot of a new frame. A lit dot with an unlit
// neighbor is an edge. Some edges start a spark: a hash of the dot and the
// frame decides.
void pCompute(uvec3 id)
{
    if (state.fresh == 0u || u_sparks <= 0.0 || !playing())
        return;
    uint slot = state.slot;
    uint x = id.x, y = id.y;
    if (!dotLit(slot, x, y))
        return;
    // The border of the frame is no edge.
    bool edge = (x > 0u && !dotLit(slot, x - 1u, y)) || (x + 1u < FrameW && !dotLit(slot, x + 1u, y))
        || (y > 0u && !dotLit(slot, x, y - 1u)) || (y + 1u < FrameH && !dotLit(slot, x, y + 1u));
    if (!edge || hash13(uvec3(x, y, state.shown)) >= u_sparks * 0.06)
        return;
    uint i = atomicAdd(state.head, 1u) % MaxSparks;
    vec2 at = (vec2(x, y) + 0.5) / vec2(FrameW, FrameH);
    ivec2 grid = gridSize();
    ivec2 cell = min(ivec2(at * vec2(grid)), grid - 1);
    float top = boxes.box[cell.y * MaxCols + cell.x].y;
    float a = hash13(uvec3(x, y, state.shown + 101u));
    float b = hash13(uvec3(x, y, state.shown + 202u));
    // u, v, the height of the box under it, life. Then the drift (picture
    // widths each second), the rise in the picture and in the world, and a seed.
    sparks.spark[2u * i] = vec4(at, top, 1.0);
    sparks.spark[2u * i + 1u] = vec4((a - 0.5) * 0.05, 0.04 + 0.06 * b, 0.25 + 0.45 * a, b);
}
]]

local function moveCode(flat: boolean, field: boolean): string
    return (flat and "#define GLOW_FLAT 1\n" or "") .. (field and "#define GLOW_FIELD 1\n" or "") .. [[
#include "consts"
#include "common"

void deposit(uint which, vec2 uv, uint amount)
{
    if (amount == 0u || any(lessThan(uv, vec2(0.0))) || any(greaterThanEqual(uv, vec2(1.0))))
        return;
    uvec2 c = uvec2(uv * vec2(GlowW, GlowH));
    uint index = c.y * GlowW + c.x;
#ifdef GLOW_FLAT
    if (which == 0u)
        atomicAdd(glow_flat.cell[index], amount);
#endif
#ifdef GLOW_FIELD
    if (which == 1u)
        atomicAdd(glow_field.cell[index], amount);
#endif
}

// One invocation for each spark: it rises, drifts and fades, and adds its
// light to the glow buffer of each view, as fixed point (256 is one spark).
void pCompute(uvec3 id)
{
    vec4 a = sparks.spark[2u * id.x];
    if (a.w <= 0.0)
        return;
    vec4 b = sparks.spark[2u * id.x + 1u];
    float dt = clamp(iTimeDelta, 0.0, 0.1);
    a.w -= dt / u_spark_life;
    if (a.w <= 0.0 || !playing()) {
        sparks.spark[2u * id.x] = vec4(a.xyz, 0.0);
        return;
    }
    a.x += (b.x + 0.015 * sin(timeAngle(2.0 + 3.0 * b.w) + a.y * 40.0)) * dt;
    sparks.spark[2u * id.x] = a;
    float age = (1.0 - a.w) * u_spark_life;
    uint amount = uint(a.w * a.w * 256.0);
#ifdef GLOW_FLAT
    vec4 rect = pictureRect();
    deposit(0u, rect.xy + vec2(a.x, a.y - age * b.y) * rect.zw, amount);
#endif
#ifdef GLOW_FIELD
    vec3 world = vec3((a.x - 0.5) * FieldW, a.z + age * b.z, (a.y - 0.5) * FieldH);
    vec4 clip = projectPoint(world, float(state.cuts));
    if (clip.w > 0.0)
        deposit(1u, clip.xy / clip.w * 0.5 + 0.5, amount);
#endif
}
]]
end

local HEAT2D = [[
#include "consts"
#include "common"
#include <terminal_audio.glsl>

// The phosphor heat of the flat view, as the bad-apple.flat pack makes it:
// heat = max(lit now, heat before - dt / trail). The new frame grows a little
// toward the viewer on the bass.
vec4 pTerminal(vec2 uv)
{
    if (!playing() || !insideGrid(uv))
        return vec4(0.0);
    float bass = clamp(getBass(), 0.0, 1.0);
    vec2 kuv = 0.5 + (uv - 0.5) * (1.0 - u_kick * bass);
    float lit = smoothstep(0.08, 0.5, insideGrid(kuv) ? terminalTexel(kuv).a : 0.0);
    float dt = clamp(iTimeDelta, 0.0, 0.1);
    float heat = clamp(max(lit, texture(in_last, uv).r - dt / u_trail), 0.0, 1.0);
    return vec4(heat, 0.0, 0.0, 1.0);
}
]]

local function look2dCode(opaque: boolean): string
    return (opaque and "#define OPAQUE 1\n" or "") .. [[
#include "consts"
#include "common"
#include <terminal_audio.glsl>
]] .. glowAt("glow_flat") .. [[

// The flat view: the heat as color, the bloom of the braille text, the cut
// flash and the sparks. Alone it keeps the text layer's alpha (the heat). In
// the crossfade it is opaque over a dark back, as the field view is.
vec4 pTerminal(vec2 uv)
{
    vec4 base = terminalTexel(uv);
    if (!playing() || !insideGrid(uv))
        return base;
#ifdef OPAQUE
    if (viewMix(state.fade) >= 1.0)
        return vec4(0.0);
#endif
    float bass = clamp(getBass(), 0.0, 1.0);
    vec2 kuv = 0.5 + (uv - 0.5) * (1.0 - u_kick * bass);
    float heat = texture(in_heat, uv).r;
    const int Taps = 12;
    float glow = 0.0;
    for (int i = 0; i < Taps; ++i) {
        float a = TAU * float(i) / float(Taps);
        float r = u_bloom_radius * (i % 2 == 0 ? 0.5 : 1.0);
        vec2 tap = kuv + terminalUv(vec2(cos(a), sin(a)) * r);
        glow += insideGrid(tap) ? terminalTexel(tap).a : 0.0;
    }
    glow = glow / float(Taps) * u_bloom * (0.25 + 0.75 * bass);
    float flash = signalValue(1) > 0.5 ? u_flash * exp(-signalAge(1) * 7.0) : 0.0;
    vec3 rgb = heatColor(heat) * heat + kCyan * glow + kHot * flash + sparkLight(glowAt(uv));
#ifdef OPAQUE
    vec2 q = uv - 0.5;
    return vec4(rgb + kBack * (1.0 - dot(q, q)) * (1.0 - heat), 1.0);
#else
    return vec4(rgb, heat);
#endif
}
]]
end

local function look3dCode(behind: boolean): string
    return (behind and "#define BEHIND 1\n" or "") .. [[
#include "consts"
#include "common"
]] .. glowAt("glow_field") .. [[

// The field view: the boxes over a dark back, a small glow, the cut flash
// and the sparks.
vec4 pTerminal(vec2 uv)
{
    if (!playing())
        return terminalTexel(uv);
#ifdef BEHIND
    if (viewMix(state.fade) <= 0.0)
        return vec4(0.0);
#endif
    float flash = signalValue(1) > 0.5 ? u_flash * exp(-signalAge(1) * 7.0) : 0.0;
    vec2 q = uv - 0.5;
    vec3 back = kBack * (1.0 - dot(q, q));
    vec4 scene = texture(in_scene, uv);
    vec3 glow = vec3(0.0);
    vec2 texel = 1.0 / vec2(textureSize(in_scene, 0));
    for (int i = 0; i < 8; ++i) {
        float a = 0.7853982 * float(i);
        glow += max(texture(in_scene, uv + vec2(cos(a), sin(a)) * texel * 5.0).rgb - 0.45, 0.0);
    }
    vec3 rgb = scene.rgb + back * (1.0 - scene.a) + glow * 0.06 + kHot * flash * 0.6 + sparkLight(glowAt(uv));
    return vec4(rgb, 1.0);
}
]]
end

local BOXES_VERTEX = [[
#include "consts"
#include "common"
#include <terminal_audio.glsl>

layout(location = 0) out vec3 worldPosition;
layout(location = 1) out vec3 worldNormal;
layout(location = 2) flat out float boxHeat;
layout(location = 3) centroid out vec2 faceUv;
layout(location = 4) flat out int kind;

vec4 nothing()
{
    // Every vertex of the triangle at one point: no area, nothing drawn.
    kind = 2;
    worldPosition = vec3(0.0);
    worldNormal = vec3(0.0, 1.0, 0.0);
    boxHeat = 0.0;
    faceUv = vec2(0.0);
    return vec4(2.0, 2.0, 2.0, 1.0);
}

// Instance 0 to MaxRows - 1 is a row of boxes, 30 vertices (5 faces, no
// bottom) for each box. Instance MaxRows is the floor: its first 6 vertices.
// The height of each box comes from the buffer boxes (the pass field).
vec4 pMesh()
{
    if (!playing() || viewMix(state.fade) <= 0.0)
        return nothing();
    float cuts = float(state.cuts);
    int row = gl_InstanceIndex;
    int v = gl_VertexIndex;
    const ivec2 corners[6] = ivec2[6](ivec2(0, 0), ivec2(1, 0), ivec2(0, 1), ivec2(0, 1), ivec2(1, 0), ivec2(1, 1));
    ivec2 corner = corners[v % 6];

    if (row >= MaxRows) {
        if (v >= 6)
            return nothing();
        kind = 1;
        boxHeat = 0.0;
        faceUv = vec2(corner);
        worldNormal = vec3(0.0, 1.0, 0.0);
        worldPosition = vec3((vec2(corner) - 0.5) * 24.0, 0.0).xzy;
        return projectPoint(worldPosition, cuts);
    }

    int col = v / 30;
    int face = (v % 30) / 6;
    ivec2 grid = gridSize();
    if (col >= grid.x || row >= grid.y)
        return nothing();
    vec4 box = boxes.box[row * MaxCols + col];
    float h = box.x;
    if (h < 0.004 && box.y < 0.002)
        return nothing();
    float height = box.y + 0.002;
    vec2 center = (vec2(col, row) + 0.5) / vec2(grid) * vec2(FieldW, FieldH) - vec2(FieldW, FieldH) * 0.5;
    // Each box fills its cell, so no gap shows between two rows.
    float halfSize = 0.5 * FieldW / float(grid.x);

    float s = float(corner.x) * 2.0 - 1.0;
    float t = float(corner.y);
    vec3 p;
    vec3 n;
    if (face == 0) {
        p = vec3(s, 1.0, t * 2.0 - 1.0);
        n = vec3(0.0, 1.0, 0.0);
    } else if (face <= 2) {
        float side = face == 1 ? 1.0 : -1.0;
        p = vec3(side, t, s);
        n = vec3(side, 0.0, 0.0);
    } else {
        float side = face == 3 ? 1.0 : -1.0;
        p = vec3(s, t, side);
        n = vec3(0.0, 0.0, side);
    }
    kind = 0;
    boxHeat = h;
    faceUv = face == 0 ? vec2(corner) : vec2(corner.x, t);
    worldNormal = n;
    worldPosition = vec3(center.x + p.x * halfSize, p.y * height, center.y + p.z * halfSize);
    return projectPoint(worldPosition, cuts);
}
]]

local BOXES_FRAGMENT = [[
#include "consts"
#include "common"
#include <terminal_audio.glsl>

layout(location = 0) in vec3 worldPosition;
layout(location = 1) in vec3 worldNormal;
layout(location = 2) flat in float boxHeat;
layout(location = 3) centroid in vec2 faceUv;
layout(location = 4) flat in int kind;

// The shading of the boxes and the floor.
vec4 pTerminal(vec2 uv)
{
    if (kind == 2 || !playing())
        discard;
    float bass = clamp(getBass(), 0.0, 1.0);
    float kick = smoothstep(0.25, 0.85, bass);
    vec3 light;
    if (kind == 1) {
        // The floor: dark, a faint grid at the box pitch, a pool of light
        // under the field that the kicks brighten.
        vec2 p = worldPosition.xz;
        float pitch = float(gridSize().x) / 4.0;
        vec2 g = abs(fract(p * pitch + 0.5) - 0.5) / max(fwidth(p * pitch), vec2(1e-4));
        float grid = (1.0 - smoothstep(0.3, 1.3, min(g.x, g.y))) * (1.0 - smoothstep(0.3, 0.8, fwidth(p.x * pitch)));
        vec2 f = p / vec2(2.0, 1.5);
        float field = exp(-dot(f, f) * 0.9);
        light = vec3(0.010, 0.012, 0.026) + kCyan * grid * 0.022 * field;
        light += mix(kViolet, kCyan, 0.6) * field * (0.03 + u_floor_glow * 0.22 * kick);
        light *= exp(-dot(p, p) * 0.015);
    } else {
        float h = boxHeat;
        vec3 c = heatColor(h);
        if (worldNormal.y > 0.5) {
            // The top: white-cyan on a fresh box, a thin dark seam at its edge.
            vec2 fuv = clamp(faceUv, 0.0, 1.0);
            vec2 e = min(fuv, 1.0 - fuv);
            float seam = smoothstep(0.0, 0.12, min(e.x, e.y));
            light = c * (0.25 + 0.95 * h) * (0.55 + 0.45 * seam) + kHot * smoothstep(0.9, 1.0, h) * 0.35;
        } else {
            // The sides: dark at the floor, brighter to the top, lit from one side.
            // Centroid interpolation plus clamping keeps MSAA sliver extrapolation
            // from blowing up y * y into HDR/FP16 overflow rings.
            float y = clamp(faceUv.y, 0.0, 1.0);
            float key = 0.55 + 0.45 * max(dot(worldNormal, normalize(vec3(-0.6, 0.0, 0.8))), 0.0);
            light = heatColor(h * mix(0.3, 0.97, y)) * h * mix(0.06, 0.8, y * y) * key;
        }
    }
    return vec4(light, 1.0);
}
]]

local CROSSFADE = [[
#include "consts"
#include "common"

// The mix of the flat view and the field view.
vec4 pTerminal(vec2 uv)
{
    if (!playing())
        return terminalTexel(uv);
    float m = smoothstep(0.0, 1.0, viewMix(state.fade));
    return mix(texture(in_flat, uv), texture(in_mesh, uv), m);
}
]]

local function consts(width: number, height: number): string
    local slotBytes = graph.slotBytes(width, height)
    return table.concat({
        `const uint FrameW = {width}u;`,
        `const uint FrameH = {height}u;`,
        `const uint Slots = {graph.SLOTS}u;`,
        `const uint SlotWords = {slotBytes // 4}u;`,
        `const uint MaxSparks = {SPARKS}u;`,
        `const uint GlowW = {GLOW_W}u;`,
        `const uint GlowH = {GLOW_H}u;`,
        `const int MaxCols = {MAX_COLS};`,
        `const int MaxRows = {MAX_ROWS};`,
        "",
    }, "\n")
end

-- options:
--   width, height  the dots of a frame (the frame_size of the frames file)
--   values         uniform values by name, over the defaults of UNIFORMS
--   mix            the default of the uniform mix: -1 lets the GPU mix
function graph.specFor(view: string, options: { [string]: any })
    local width, height = options.width, options.height
    local values = options.values or {}
    local uniforms = {}
    for _, u in graph.UNIFORMS do
        local name, default, lo, hi = u[1], u[2], u[3], u[4]
        local v = tonumber(values[name])
        if name == "mix" and options.mix ~= nil then
            v = options.mix
        end
        if v == nil or v ~= v then
            v = default
        end
        uniforms[name] = { type = "float", default = math.clamp(v, lo, hi), min = lo, max = hi }
    end

    local glowBytes = GLOW_W * GLOW_H * 4
    local buffers = {
        video = { bytes = graph.SLOTS * graph.slotBytes(width, height), layout = "uint words[];" },
        state = { bytes = 64, layout = graph.STATE_LAYOUT, readback = graph.READBACK },
        boxes = { bytes = MAX_COLS * MAX_ROWS * 16, layout = "vec4 box[];" },
        sparks = { bytes = SPARKS * 32, layout = "vec4 spark[];" },
        glow_flat = { bytes = glowBytes, layout = "uint cell[];", clear = "frame" },
        glow_field = { bytes = glowBytes, layout = "uint cell[];", clear = "frame" },
    }

    local flat, field = view ~= "mesh", view ~= "2d"
    local glows = {}
    if flat then table.insert(glows, "glow_flat") end
    if field then table.insert(glows, "glow_field") end
    local moveWrites = { "sparks" }
    for _, g in glows do table.insert(moveWrites, g) end

    local passes = {
        { name = "tick", kind = "compute", code = TICK, invocations = { 1, 1, 1 }, local_size = { 1, 1, 1 },
          reads = { "video" }, writes = { "state" } },
        { name = "field", kind = "compute", code = FIELD, invocations = { MAX_COLS, MAX_ROWS, 1 },
          local_size = { 8, 8, 1 }, reads = { "video", "state" }, writes = { "boxes" } },
        { name = "spawn", kind = "compute", code = SPAWN, invocations = { width, height, 1 },
          local_size = { 16, 16, 1 }, reads = { "video", "boxes" }, writes = { "sparks", "state" } },
        { name = "move", kind = "compute", code = moveCode(flat, field), invocations = { SPARKS, 1, 1 },
          local_size = { 64, 1, 1 }, reads = { "state" }, writes = moveWrites },
    }
    local targets = {}
    if field then
        targets.field = { samples = 4 }
        table.insert(passes, { name = "boxes", kind = "mesh", vertex = BOXES_VERTEX, code = BOXES_FRAGMENT,
            vertex_count = MAX_COLS * 30, instances = MAX_ROWS + 1, reads = { "boxes", "state" },
            output = "field" })
    end
    if flat then
        targets.heat2d = { feedback = true }
        table.insert(passes, { name = "heat2d", kind = "fragment", code = HEAT2D,
            inputs = { last = afterglow.graph_input.previous("heat2d") }, output = "heat2d" })
    end
    local both = view == "crossfade"
    if flat then
        table.insert(passes, { name = "look2d", kind = "fragment", code = look2dCode(both),
            inputs = { heat = afterglow.graph_input.target("heat2d") }, reads = { "glow_flat", "state" },
            output = both and "flat" or "out" })
    end
    if field then
        table.insert(passes, { name = "look3d", kind = "fragment", code = look3dCode(both),
            inputs = { scene = afterglow.graph_input.target("field") }, reads = { "glow_field", "state" },
            output = both and "mesh" or "out" })
    end
    if both then
        targets.flat = {}
        targets.mesh = {}
        table.insert(passes, { name = "crossfade", kind = "fragment", code = CROSSFADE,
            inputs = { flat = afterglow.graph_input.target("flat"), mesh = afterglow.graph_input.target("mesh") },
            reads = { "state" }, output = "out" })
    end

    return {
        chain = "text",
        includes = { consts = consts(width, height), common = COMMON },
        uniforms = uniforms,
        targets = targets,
        buffers = buffers,
        passes = passes,
        frame_rate = both and 60 or 30,
    }
end

return graph
