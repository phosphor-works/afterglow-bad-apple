// SPDX-FileCopyrightText: 2026 Phosphor Works Team
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Bad Apple Mesh, the mesh pass scene: the shading of the boxes and the floor.
#include <terminal_multipass.glsl>
#include <terminal_audio.glsl>
#include "common.glsl"

layout(location = 0) in vec3 worldPosition;
layout(location = 1) in vec3 worldNormal;
layout(location = 2) flat in float boxHeat;
layout(location = 3) centroid in vec2 faceUv;
layout(location = 4) flat in int kind;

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
        light += mix(kViolet, kCyan, 0.6) * field * (0.03 + p_floorGlow * 0.22 * kick);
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
            // Down a fresh side the color runs white-cyan, cyan, violet, dark.
            // Centroid interpolation plus clamping keeps MSAA sliver extrapolation
            // from blowing up y * y into HDR/FP16 overflow rings.
            float y = clamp(faceUv.y, 0.0, 1.0);
            float key = 0.55 + 0.45 * max(dot(worldNormal, normalize(vec3(-0.6, 0.0, 0.8))), 0.0);
            light = heatColor(h * mix(0.3, 0.97, y)) * h * mix(0.06, 0.8, y * y) * key;
        }
    }
    return vec4(light, 1.0);
}
