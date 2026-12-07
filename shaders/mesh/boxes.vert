// SPDX-FileCopyrightText: 2026 Phosphor Works Team
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Bad Apple Mesh, the mesh pass scene: gridSize() boxes (common.glsl) and the floor, made here with no mesh file.
// Instance 0..MaxRows-1 is a row of boxes, 30 vertices (5 faces, no bottom) for each
// box. Instance MaxRows is the floor: its first 6 vertices. The boxes past
// gridSize() draw nothing, and they stop before they read a texture.
#include <terminal_multipass.glsl>
#include <terminal_audio.glsl>
#include "common.glsl"

layout(location = 0) out vec3 worldPosition;
layout(location = 1) out vec3 worldNormal;
layout(location = 2) flat out float boxHeat;
layout(location = 3) centroid out vec2 faceUv;
layout(location = 4) flat out int kind;


const float FieldW = 4.0;
const float FieldH = 3.0;
const float Focal = 1.9;

// The camera: each cut gives a new angle and height. The first view is the
// front. The distance is the smallest that keeps the 8 corners of the field's
// bounds (with the tallest boxes) inside the frame, with a margin.
vec3 cameraPosition(out vec3 target, out mat3 basis)
{
    float cuts = cutCount(iChannel0);
    target = vec3(0.0, 0.0, 0.0);
    // The picture stays upright to the viewer: the yaw stays within about
    // 57 degrees of the front view (0.7 rad for the cut, 0.3 rad of sway).
    // Row 0 of the picture is the far edge (z < 0), column 0 the left (x < 0).
    float yaw = (cuts < 0.5 ? 0.0 : (hash11(cuts) * 2.0 - 1.0) * 0.7) + 0.3 * sin(timeAngle(p_orbit));
    float pitch = mix(0.42, 0.70, cuts < 0.5 ? 0.4 : hash11(cuts + 17.0));
    vec3 z = vec3(cos(pitch) * sin(yaw), sin(pitch), cos(pitch) * cos(yaw));
    vec3 x = normalize(cross(vec3(0.0, 1.0, 0.0), z));
    vec3 y = cross(z, x);
    basis = mat3(x, y, z);
    float aspect = iResolution.x / max(iResolution.y, 1.0);
    float top = p_height * (1.0 + p_pump);
    const float margin = 0.9;
    float dist = 0.0;
    for (int i = 0; i < 8; ++i) {
        vec3 c = vec3((i & 1) != 0 ? FieldW : -FieldW, (i & 2) != 0 ? top * 2.0 : 0.0,
                      (i & 4) != 0 ? FieldH : -FieldH) * 0.5;
        vec3 v = transpose(basis) * (c - target);
        // A corner is in the frame when |v.x| f / aspect and |v.y| f are at most
        // margin (dist - v.z).
        dist = max(dist, v.z + max(abs(v.x) * Focal / aspect, abs(v.y) * Focal) / margin);
    }
    return target + dist * z;
}

vec4 project(vec3 p)
{
    vec3 target;
    mat3 basis;
    vec3 eye = cameraPosition(target, basis);
    vec3 view = transpose(basis) * (p - eye);
    float aspect = iResolution.x / max(iResolution.y, 1.0);
    const float nearPlane = 0.05, farPlane = 30.0, focal = Focal;
    return vec4(view.x * focal / aspect, -view.y * focal,
                farPlane / (nearPlane - farPlane) * view.z + farPlane * nearPlane / (nearPlane - farPlane), -view.z);
}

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

vec4 pMesh()
{
    if (!playing() || flatView(iChannel0))
        return nothing();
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
        return project(worldPosition);
    }

    int col = v / 30;
    int face = (v % 30) / 6;
    ivec2 grid = gridSize();
    if (col >= grid.x || row >= grid.y)
        return nothing();

    // The heat of this box's patch of the picture: four taps of the
    // bilinear buffer, a mean over its area.
    vec4 rect = pictureRect();
    vec2 cell = rect.zw / vec2(grid);
    vec2 origin = rect.xy + cell * vec2(col, row);
    float h = 0.0;
    for (int i = 0; i < 4; ++i)
        h += textureLod(iChannel0, origin + cell * vec2(0.25 + 0.5 * float(i & 1), 0.25 + 0.5 * float(i >> 1)), 0.0).r;
    h *= 0.25;
    if (h < 0.004)
        return nothing();

    float bass = clamp(getBass(), 0.0, 1.0);
    float height = p_height * h * (1.0 + p_pump * bass) + 0.002;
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
    return project(worldPosition);
}
