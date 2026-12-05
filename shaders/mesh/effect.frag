// SPDX-FileCopyrightText: 2026 Phosphor Works Team
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Bad Apple Mesh: the final pass. It shows the field (target scene) over a dark
// back, with a small glow and the cut flash. With flip at 1, every second
// scene shows the flat picture instead, with the colors of the 2D pack.
#include <terminal_multipass.glsl>
#include <terminal_audio.glsl>
#include "common.glsl"

vec4 pTerminal(vec2 uv)
{
    // Until the player draws its first frame, the pane shows as it is.
    if (!playing())
        return terminalTexel(uv);
    float flash = signalValue(1) > 0.5 ? p_flash * exp(-signalAge(1) * 7.0) : 0.0;
    vec2 q = uv - 0.5;
    vec3 back = kBack * (1.0 - 0.5 * dot(q, q) * 2.0);

    if (flatView(iChannel0)) {
        // The bad-apple pack's look: the same heat, bloom, kick and flash.
        float heat = texture(iChannel0, uv).b;
        float bass = clamp(getBass(), 0.0, 1.0);
        vec2 kuv = 0.5 + (uv - 0.5) * (1.0 - p_kick * bass);
        const int Taps = 12;
        float glow = 0.0;
        for (int i = 0; i < Taps; ++i) {
            float a = 6.2831853 * float(i) / float(Taps);
            float r = p_bloomRadius * (i % 2 == 0 ? 0.5 : 1.0);
            vec2 tap = kuv + terminalUv(vec2(cos(a), sin(a)) * r);
            glow += insideGrid(tap) ? terminalTexel(tap).a : 0.0;
        }
        glow = glow / float(Taps) * p_bloom * (0.25 + 0.75 * bass);
        vec3 rgb = heatColor(heat) * heat + kCyan * glow + kHot * flash;
        return vec4(rgb + back * (1.0 - heat), 1.0);
    }

    vec4 scene = texture(iChannel1, uv);
    vec3 glow = vec3(0.0);
    vec2 texel = 1.0 / vec2(textureSize(iChannel1, 0));
    for (int i = 0; i < 8; ++i) {
        float a = 0.7853982 * float(i);
        glow += max(texture(iChannel1, uv + vec2(cos(a), sin(a)) * texel * 5.0).rgb - 0.45, 0.0);
    }
    vec3 rgb = scene.rgb + back * (1.0 - scene.a) + glow * 0.06 + kHot * flash * 0.6;
    return vec4(rgb, 1.0);
}
