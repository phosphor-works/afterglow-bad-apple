// SPDX-FileCopyrightText: 2026 Phosphor Works Team
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Bad Apple: phosphor decay for the braille player (text chain).
//
// The heat of each pixel lives in the alpha of this pass's output. The next
// frame reads it back from uPreviousText (the processed text layer), so the
// trail is a feedback loop: heat = max(lit now, heat before - dt / decay).
// Color follows heat: white-cyan when lit, then cyan (#22D3EE), violet
// (#A855F7) and dark. Bloom, the cut flash and the kick are added light in rgb
// only, so they never feed back into the heat.
//
// Inputs: getBass() for the bloom and the kick. Signal 1 (set to 1 by the
// player at each scene cut) for the flash, through signalAge(1).
// With active < 0.5 (the default) the pass gives the text back unchanged.

#include <terminal_history.glsl>
#include <terminal_audio.glsl>

const vec3 kHot = vec3(0.86, 0.98, 1.0);
const vec3 kCyan = vec3(34.0, 211.0, 238.0) / 255.0;
const vec3 kViolet = vec3(168.0, 85.0, 247.0) / 255.0;

vec3 heatColor(float h)
{
    vec3 c = mix(kViolet, kCyan, smoothstep(0.30, 0.70, h));
    return mix(c, kHot, smoothstep(0.88, 1.0, h));
}

// The cover of the player's dots at uv. The padding and the pane's docks (the
// header of Agent Fleet) are not part of the picture and give no heat or glow.
float dotCover(vec2 uv)
{
    return insideGrid(uv) ? terminalTexel(uv).a : 0.0;
}

vec4 pTerminal(vec2 uv)
{
    vec4 base = terminalTexel(uv);
    // A dock keeps its own look. Until the player draws its first frame
    // (signal 3), the pane shows as it is, with no effect and no heat.
    if (p_active < 0.5 || signalValue(3) < 0.5 || !insideGrid(uv))
        return base;

    float bass = clamp(getBass(), 0.0, 1.0);
    // The kick: the new frame grows a little toward the viewer on the bass.
    vec2 kuv = 0.5 + (uv - 0.5) * (1.0 - p_kick * bass);
    // A dot is lit when its glyph covers part of the pixel: full heat at half cover.
    float lit = smoothstep(0.08, 0.5, dotCover(kuv));

    float dt = clamp(iTimeDelta, 0.0, 0.1);
    float before = texture(uPreviousText, uv).a;
    float heat = max(lit, before - dt / p_decay);
    heat = clamp(heat, 0.0, 1.0);

    // Bloom: the lit text around this pixel, more with bass.
    const int Taps = 12;
    float glow = 0.0;
    for (int i = 0; i < Taps; ++i) {
        float a = 6.2831853 * float(i) / float(Taps);
        float r = p_bloomRadius * (i % 2 == 0 ? 0.5 : 1.0);
        glow += dotCover(kuv + terminalUv(vec2(cos(a), sin(a)) * r));
    }
    glow = glow / float(Taps) * p_bloom * (0.25 + 0.75 * bass);

    // The cut flash: bright at the cut, gone in about half a second.
    float flash = signalValue(1) > 0.5 ? p_flash * exp(-signalAge(1) * 7.0) : 0.0;

    vec3 rgb = heatColor(heat) * heat + kCyan * glow + kHot * flash;
    return vec4(rgb, heat);
}
