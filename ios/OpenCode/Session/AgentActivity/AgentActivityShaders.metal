#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

/// Single-pass analytical Metal fragment shader for `AgentActivityOrb` (`AgentActivityGlyph` and `ShellGlyph`).
/// Evaluates the central Gaussian glow, pixel-snapped 7×7 grid, analytical exponential per-dot halo
/// (`0.22 * P^2 * exp(-d / (0.12 * pitch))`), and anti-aliased disc SDF in one GPU draw call,
/// replacing ~110 CPU CoreGraphics `Path` + `Gradient.Stop` draws per frame.
///
/// `packed` layout (268 floats):
///   [0..3]   originX, originY, pitch, scale
///   [4..7]   glowAmount, glowPeak, dark (0/1), unlitAlpha
///   [8..10]  glowRGB
///   [11..13] neutralRGB
///   [14..16] neutralCoreRGB
///   [17..19] accentRGB
///   [20..22] accentCoreRGB
///   [23..]   49 cells × 5 floats: (light, fresh, accent, dotSize, inMask)
[[ stitchable ]] half4 activityOrbField(
  float2 position,
  half4 currentColor,
  device const float *packed,
  int count
) {
  if (count < 23 + 49 * 5) {
    return half4(0.0);
  }
  float2 origin = float2(packed[0], packed[1]);
  float pitch = packed[2];
  float scale = max(1.0, packed[3]);
  float glowAmount = packed[4];
  float glowPeak = packed[5];
  float isDark = packed[6];
  float a0 = packed[7];
  float3 glowRGB = float3(packed[8], packed[9], packed[10]);
  float3 neutral = float3(packed[11], packed[12], packed[13]);
  float3 neutralCore = float3(packed[14], packed[15], packed[16]);
  float3 accent = float3(packed[17], packed[18], packed[19]);
  float3 accentCore = float3(packed[20], packed[21], packed[22]);

  float gridSide = 7.0 * pitch;
  float2 centre = origin + float2(gridSide * 0.5);

  // Premultiplied accumulation matching CoreGraphics source-over blending.
  float3 premul = float3(0.0);
  float alphaAcc = 0.0;

  // 1. Central Gaussian glow.
  if (glowAmount > 1e-3) {
    float sigma = 2.2;
    float reach = 3.6 * sigma;
    float distCells = length(position - centre) / pitch;
    if (distCells < reach) {
      float g = min(1.0, glowAmount * exp(-distCells * distCells / (2.0 * sigma * sigma))) * glowPeak;
      premul = glowRGB * g;
      alphaAcc = g;
    }
  }

  // 2. Nearest 3×3 neighborhood in the 7×7 grid for dot cores + halos.
  float2 rel = (position - origin) / pitch;
  if (rel.x < -0.6 || rel.y < -0.6 || rel.x > 7.6 || rel.y > 7.6) {
    return half4(half3(premul), half(alphaAcc));
  }
  int colCenter = clamp(int(floor(rel.x)), 0, 6);
  int rowCenter = clamp(int(floor(rel.y)), 0, 6);
  float halfPx = 0.5 / scale;
  float top = isDark > 0.5 ? 0.96 : 1.0;

  for (int dr = -1; dr <= 1; dr++) {
    int r = rowCenter + dr;
    if (r < 0 || r > 6) continue;
    for (int dc = -1; dc <= 1; dc++) {
      int c = colCenter + dc;
      if (c < 0 || c > 6) continue;
      int base = 23 + (r * 7 + c) * 5;
      if (packed[base + 4] < 0.5) continue;

      float2 dotCenter = origin + float2((float(c) + 0.5) * pitch, (float(r) + 0.5) * pitch);
      float dist = length(position - dotCenter);
      if (dist > pitch + halfPx) continue;

      float P = clamp(packed[base], 0.0, 1.0);
      float haloPeak = 0.22 * P * P;
      if (haloPeak <= 0.008 && dist > 0.48 * pitch + halfPx) continue;

      float fresh = clamp(packed[base + 1], 0.0, 1.0);
      float dotAccent = clamp(packed[base + 2], 0.0, 1.0);
      float dotSize = packed[base + 3];

      float sstep = smoothstep(0.03, 0.2, P);
      float shrink = 1.0 + ((0.82 + 0.18 * fresh) - 1.0) * sstep;
      float radius = (0.25 + 0.17 * pow(max(P, 1e-5), 0.6)) * shrink * pitch * dotSize;
      float outer = radius + 0.5 * pitch;
      if (dist > (haloPeak > 0.008 ? outer : radius) + halfPx) continue;

      float expPow = (isDark > 0.5 ? 0.9 : 0.75) * (1.4 + (1.0 - 1.4) * fresh);
      float dotAlpha = a0 + (top - a0) * pow(max(P, 1e-5), expPow);
      float core = clamp(P * P * 1.1, 0.0, 0.9) * (0.3 + 0.7 * fresh);
      float3 rgb = mix(mix(neutral, neutralCore, core), mix(accent, accentCore, core), dotAccent);

      // Analytical exponential halo outside the dot radius.
      if (haloPeak > 0.008) {
        float inner = max(0.0, radius - 0.01 * outer);
        if (dist >= inner && dist <= outer + halfPx) {
          float innerRamp = dist < radius ? clamp((dist - inner) / max(1e-4, radius - inner), 0.0, 1.0) : 1.0;
          float d = max(0.0, dist - radius);
          float outerCov = clamp((outer - dist) * scale + 0.5, 0.0, 1.0);
          float hAlpha = haloPeak * exp(-d / (0.12 * pitch)) * innerRamp * outerCov;
          premul = premul * (1.0 - hAlpha) + rgb * hAlpha;
          alphaAcc = alphaAcc * (1.0 - hAlpha) + hAlpha;
        }
      }

      // Anti-aliased dot disc.
      if (dist <= radius + halfPx) {
        float cov = clamp((radius - dist) * scale + 0.5, 0.0, 1.0);
        float a = dotAlpha * cov;
        premul = premul * (1.0 - a) + rgb * a;
        alphaAcc = alphaAcc * (1.0 - a) + a;
      }
    }
  }

  return half4(half3(premul), half(alphaAcc));
}

/// Analytical rounded-rect SDF inner glow for `AgentMessageRevealLight` (K4 Inner glow).
/// Evaluates the uniform fill lift and inward exponential edge glow (`exp(-depth / 7.0)`)
/// in a single pass without offscreen blur passes or a compositing group.
///
/// `radii`: `(topLeading, bottomLeading, topTrailing, bottomTrailing)` corner radii in points.
[[ stitchable ]] half4 agentMessageRevealGlow(
  float2 position,
  half4 currentColor,
  float2 size,
  float4 radii,
  half4 liftIn,
  half4 glowIn,
  float fillLift,
  float innerGlow
) {
  if ((fillLift <= 1e-4 && innerGlow <= 1e-4) || size.x <= 0.0 || size.y <= 0.0) {
    return half4(0.0);
  }
  float2 halfSize = size * 0.5;
  float2 p = position - halfSize;
  float r = p.x > 0.0 ? (p.y > 0.0 ? radii.w : radii.z) : (p.y > 0.0 ? radii.y : radii.x);
  r = min(r, min(halfSize.x, halfSize.y));
  float2 q = abs(p) - halfSize + r;
  float2 qPos = max(q, 0.0);
  float cornerDist = r > 1e-3
    ? pow(pow(qPos.x / r, 2.4) + pow(qPos.y / r, 2.4), 1.0 / 2.4) * r
    : length(qPos);
  float sd = min(max(q.x, q.y), 0.0) + cornerDist - r;
  if (sd >= 0.5) {
    return half4(0.0);
  }
  float edgeMask = clamp(0.5 - sd, 0.0, 1.0);
  float depth = max(0.0, -sd);

  float aLift = clamp(fillLift, 0.0, 1.0);
  float3 premul = float3(liftIn.rgb) * aLift;
  float alpha = aLift;

  float shoulder = 1.0 - 0.24 * exp(-depth * depth / 5.5);
  float aGlow = clamp(innerGlow * shoulder * exp(-depth / 7.0), 0.0, 1.0);
  premul = premul * (1.0 - aGlow) + float3(glowIn.rgb) * aGlow;
  alpha = alpha * (1.0 - aGlow) + aGlow;

  return half4(half3(premul * edgeMask), half(alpha * edgeMask));
}
