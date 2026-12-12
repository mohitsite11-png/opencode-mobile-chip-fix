#include <metal_stdlib>
using namespace metal;

// The Settings connection card's scope: the call scope's LEDs
// (`DotScopeShaders.metal`) in a rounded box instead of a capsule, with one
// trace colour (pearl on dark, ink on light) and an alert colour for Offline.
// The CPU lights each dot (`ConnectionTraceRaster`); this draws them.

struct ConnectionScopeUniforms {
  float4 grid;    // pitch (px), columns, rows, scale (px per pt)
  float4 origin;  // first cell (px), box size (pt)
  float4 state;   // dark, unlit grid (0…1), unused, unused
  float4 window;  // leading inset, fade length, trailing inset, corner radius (pt)
  float4 main, mainCore, alert, alertCore;
};

static float connectionWindow(float x, float W, float4 window) {
  float t = clamp(min(x - window.x, (W - x) - window.z) / max(window.y, 1.0), 0.0, 1.0);
  return t * t * (3.0 - 2.0 * t);
}

fragment float4 connectionScopeFragment(float4 position [[position]],
                                        constant ConnectionScopeUniforms &u [[buffer(0)]],
                                        const device float4 *field [[buffer(1)]]) {
  float pitch = u.grid.x, cols = u.grid.y, rows = u.grid.z, sc = u.grid.w;
  float2 o = u.origin.xy;
  float2 S = u.origin.zw;
  bool dark = u.state.x > 0.5;

  float2 g = (position.xy - o) / pitch;
  float2 cell = floor(g);
  if (cell.x < 0.0 || cell.y < 0.0 || cell.x >= cols || cell.y >= rows) return float4(0.0);
  float2 ctr = o + (cell + 0.5) * pitch;
  float d = length(position.xy - ctr);
  float4 f = field[uint(cell.y) * uint(cols) + uint(cell.x)];

  // Fade out toward the box's rounded rim, so the box stays the only edge.
  float2 pt = ctr / sc;
  float rr = min(u.window.w, min(S.x, S.y) * 0.5);
  float2 q = abs(pt - S * 0.5) - (S * 0.5 - float2(rr));
  float cap = rr - length(max(q, float2(0.0))) - min(max(q.x, q.y), 0.0);
  float mask = smoothstep(2.0, 6.5, cap);
  float win = connectionWindow(pt.x, S.x, u.window);
  float yn = abs(pt.y - S.y * 0.5) / (S.y * 0.5);

  float ia = f.x, im = f.y;              // alert light, main light
  float tot = ia + im;
  float P = clamp(1.0 - (1.0 - min(ia, 1.0)) * (1.0 - min(im, 1.0)), 0.0, 1.0);
  float fresh = f.z;                     // 1 on the pen, toward 0 in its afterglow

  // Unlit LEDs: a faint grid, fading toward the top and bottom.
  float a0 = (dark ? 0.06 : 0.075) * (1.0 - 0.7 * smoothstep(0.35, 0.95, yn)) * u.state.y;
  float top = dark ? 0.96 : 1.0;
  float alpha = a0 + (top - a0) * pow(max(P, 1e-5), (dark ? 0.9 : 0.75) * mix(1.4, 1.0, fresh));
  float rad = (0.25 + 0.17 * pow(max(P, 1e-5), 0.6)) * mix(1.0, mix(0.82, 1.0, fresh), smoothstep(0.03, 0.2, P)) * pitch;
  float cov = clamp(rad - d + 0.5, 0.0, 1.0);
  float halo = 0.22 * P * P * exp(-max(d - rad, 0.0) / (0.12 * pitch)) * (1.0 - cov);   // LED bloom
  alpha = (alpha * cov + halo) * mask * win;

  float core = clamp(P * P * 1.1, 0.0, 0.9) * mix(0.3, 1.0, fresh);
  float3 cm = mix(u.main.rgb, u.mainCore.rgb, core);
  float3 ca = mix(u.alert.rgb, u.alertCore.rgb, core);
  float own = tot > 0.02 ? ia / tot : 0.0;
  float3 col = mix(cm, ca, own);
  return float4(col * alpha, alpha);
}
