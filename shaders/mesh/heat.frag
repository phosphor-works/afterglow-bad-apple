// SPDX-FileCopyrightText: 2026 Phosphor Works Team
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Bad Apple Mesh, the pass heat: the heat field and the cut counter (see common.glsl).
#include <terminal_multipass.glsl>
#include <terminal_audio.glsl>
#include "common.glsl"

// The player's dots only: the padding and the pane's docks (the header of
// Agent Fleet) give no heat.
float litAt(vec2 uv)
{
    if (!insideGrid(uv))
        return 0.0;
    return smoothstep(0.08, 0.5, terminalTexel(uv).a);
}

vec4 pTerminal(vec2 uv)
{
    if (!playing())
        return vec4(0.0);
    vec4 before = texelFetch(iChannel0, ivec2(uv * iResolution.xy), 0);

    // A cut: signal 1 is set again, so its age falls below the age of the last frame.
    float age = min(signalAge(1), 60.0);
    float count = before.g;
    if (signalValue(1) > 0.5 && age < before.a - 1e-4)
        count = mod(count + 1.0, 1024.0);

    // The dot here, and the dots within half a dot pitch (a braille cell is
    // 2x4 dots), so a lit patch is solid and not a mesh of dots.
    // The flat view's heat, as the bad-apple pack makes it: the new frame
    // grows a little toward the viewer on the bass.
    float bass = clamp(getBass(), 0.0, 1.0);
    vec2 kuv = 0.5 + (uv - 0.5) * (1.0 - p_kick * bass);
    float dotLit = litAt(kuv);
    vec2 pitch = terminalUv(uCellSize * vec2(0.25, 0.125));
    float lit = litAt(uv);
    for (int y = -1; y <= 1; ++y)
        for (int x = -1; x <= 1; ++x)
            if (x != 0 || y != 0)
                lit = max(lit, litAt(uv + pitch * vec2(x, y)));

    float dt = clamp(iTimeDelta, 0.0, 0.1);
    float heat = clamp(max(lit, before.r - dt / p_decay), 0.0, 1.0);
    float dotHeat = clamp(max(dotLit, before.b - dt / p_decay2d), 0.0, 1.0);
    return vec4(heat, count, dotHeat, age);
}
