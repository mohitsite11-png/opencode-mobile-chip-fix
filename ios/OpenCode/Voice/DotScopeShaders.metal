#include <metal_stdlib>
using namespace metal;

// The dot scope's LEDs. `dotScopeBeam` (below) lights each grid dot from the
// traces `DotScopeSimulation` builds; this draws them: round dots with a soft bloom, faint unlit ones fading toward
// the top and bottom, coloured by which voice lights them, afterglow dots
// smaller and cooler than the fresh beam. Under them, each voice's soft glow
// sits behind its button and swells with it.

struct DotScopeUniforms {
  float4 grid;    // pitch (px), columns, rows, scale (px per pt)
  float4 origin;  // first cell (px), bar size (pt)
  float4 state;   // live, dark, unlit grid (0…1), presence (0…1): the scanner's arrival and exit
  float4 window;  // inset from each end and fade length (pt): the scope's room between the buttons
  float4 glow;    // your glow, the agent's, the quiet breath (0…1), live
  float4 you, youCore, agent, agentCore;
  float4 bar;     // visible bar offset (pt), visible bar width (pt), left fade override (pt), leading edge curve (0…1)
  float4 shape;   // current glass corner radius (pt)
};

constant float glowStrength = 0.55;
constant float glowCentre = 28.0;                // pt from the bar's end: behind the button
constant float glowReachIn = 34.0, glowReachLoud = 36.0, glowReachOut = 26.0;
constant float glowHeight = 0.42;                // vertical spread, in half bar heights
constant float glowSaturation = 1.5;
constant float glowRest = 0.05;

static float3 saturate3(float3 c, float k) {
  float l = dot(c, float3(0.299, 0.587, 0.114));
  return clamp(float3(l) + (c - float3(l)) * k, 0.0, 1.0);
}

// Distance past the capsule's rounded end; none where the scope runs edge to
// edge to square ends (window.w), as in the floating call's panel.
static float capEnd(float x, float W, float r, float4 window) {
  return window.w > 0.5 ? 0.0 : max(abs(x - W * 0.5) - (W * 0.5 - r), 0.0);
}

// The leading edge follows the capsule's rounded end by `curve` (0…1): each
// row's fade starts as far in as the rim is at that height, so the dots stop
// on the curve rather than a straight line.
static float scopeWindow(float x, float y, float r, float H, float W, float4 window, float leftFadeOverride, float curve) {
  float dy = max(abs(y - H * 0.5) - (H * 0.5 - r), 0.0);
  float rim = r - sqrt(max(r * r - dy * dy, 0.0));
  float leftInset = window.x + curve * rim;
  float rightInset = window.z > 0.0 ? window.z : window.x;
  float rightFade = max(window.y, 1.0);
  float leftFade = leftFadeOverride > 0.0 ? leftFadeOverride : rightFade;
  float tL = clamp((x - leftInset) / leftFade, 0.0, 1.0);
  float tR = clamp(((W - x) - rightInset) / rightFade, 0.0, 1.0);
  float t = min(tL, tR);
  return t * t * (3.0 - 2.0 * t);
}

// One voice's glow at p (pt): a soft ellipse centred behind its button,
// reaching further toward the middle as it swells. Yours is on the left.
static float glowLobe(float2 p, float W, float r, float g, bool left) {
  float x = left ? p.x : W - p.x;
  float dx = x - glowCentre;
  float s = dx > 0.0 ? glowReachIn + glowReachLoud * g : glowReachOut;
  float yn = (p.y - r) / r;
  float sy = glowHeight * (0.85 + 0.15 * g);
  return g * exp(-dx * dx / (2.0 * s * s)) * exp(-yn * yn / (2.0 * sy * sy));
}

static float4 glowAt(float2 p, float2 frag, constant DotScopeUniforms &u, bool dark) {
  float W = u.bar.y > 0.0 ? u.bar.y : u.origin.z, r = u.origin.w * 0.5;
  float rest = glowRest * (0.6 + 0.4 * u.glow.z) * u.glow.w;
  float peak = (dark ? 0.3 : 0.19) * glowStrength;
  float au = min(1.0, glowLobe(p, W, r, u.glow.x + rest, true)) * peak;
  float aa = min(1.0, glowLobe(p, W, r, u.glow.y + rest, false)) * peak;
  float cap = r - length(float2(capEnd(p.x, W, r, u.window), p.y - r));
  float noise = fract(sin(dot(frag, float2(12.9898, 78.233))) * 43758.5453) - 0.5;   // dither against banding
  float a = clamp((1.0 - (1.0 - au) * (1.0 - aa)) * scopeWindow(p.x, p.y, u.shape.x, u.origin.w, W, u.window, u.bar.z, u.bar.w) * smoothstep(0.5, 4.0, cap) + noise / 255.0, 0.0, 1.0);
  float3 cy, ca;
  if (dark) {
    cy = saturate3(mix(u.you.rgb, u.youCore.rgb, 0.5), glowSaturation);
    ca = saturate3(mix(u.agent.rgb, u.agentCore.rgb, 0.5), glowSaturation);
  } else {                                        // a pale, cleaner tint of the ink
    cy = mix(saturate3(u.you.rgb, glowSaturation * 1.3), float3(1.0), 0.15);
    ca = mix(saturate3(u.agent.rgb, glowSaturation * 1.3), float3(1.0), 0.15);
  }
  float3 col = mix(ca, cy, au / max(au + aa, 1e-4));
  return float4(col * a, a);
}

vertex float4 dotScopeVertex(uint id [[vertex_id]]) {
  const float2 p[3] = {float2(-1, -1), float2(3, -1), float2(-1, 3)};
  return float4(p[id], 0, 1);
}

fragment float4 dotScopeFragment(float4 position [[position]],
                                 constant DotScopeUniforms &u [[buffer(0)]],
                                 const device float4 *field [[buffer(1)]]) {
  float pitch = u.grid.x, cols = u.grid.y, rows = u.grid.z, sc = u.grid.w;
  float2 o = u.origin.xy;
  float W = u.bar.y > 0.0 ? u.bar.y : u.origin.z, H = u.origin.w, r = H * 0.5;
  float live = u.state.x;
  bool dark = u.state.y > 0.5;
  float2 shift = float2(u.bar.x, 0.0);

  float presence = u.state.w;
  float4 glow = glowAt(position.xy / sc - shift, position.xy, u, dark) * presence;
  float2 g = (position.xy - o) / pitch;
  float2 cell = floor(g);
  if (cell.x < 0.0 || cell.y < 0.0 || cell.x >= cols || cell.y >= rows) return glow;
  float2 ctr = o + (cell + 0.5) * pitch;
  float d = length(position.xy - ctr);
  float4 f = field[uint(cell.y) * uint(cols) + uint(cell.x)];

  // Fade out toward the capsule's rim, so the glass stays the only edge.
  float2 pt = ctr / sc - shift;
  float cap = r - length(float2(capEnd(pt.x, W, r, u.window), pt.y - r));
  float mask = smoothstep(2.0, 6.5, cap);
  // Window between the leading end and the trailing controls: dots fade out
  // toward the buttons and soften as they go, like a progressive blur into the glass.
  float win = scopeWindow(pt.x, pt.y, u.shape.x, H, W, u.window, u.bar.z, u.bar.w);
  float blur = 1.0 - win;
  float yn = abs(pt.y - r) / r;

  float iu = f.x, ia = f.y;
  float tot = iu + ia;
  float P = clamp(1.0 - (1.0 - min(iu, 1.0)) * (1.0 - min(ia, 1.0)), 0.0, 1.0);
  float ratio = iu / max(tot, 1e-4);
  float fresh = f.z;                              // 1 on the beam, toward 0 in its afterglow

  // Unlit LEDs: a faint grid, fading toward the top and bottom.
  float a0 = (dark ? 0.06 : 0.075) * (1.0 - 0.7 * smoothstep(0.35, 0.95, yn)) * (0.5 + 0.5 * live) * u.state.z;
  float top = dark ? 0.96 : 1.0;
  float alpha = a0 + (top - a0) * pow(max(P, 1e-5), (dark ? 0.9 : 0.75) * mix(1.4, 1.0, fresh));   // afterglow fades softer
  float rad = (0.25 + 0.17 * pow(max(P, 1e-5), 0.6)) * mix(1.0, mix(0.82, 1.0, fresh), smoothstep(0.03, 0.2, P)) * pitch * (1.0 + 0.35 * blur);
  float soft = 1.0 + 2.6 * blur * sc;                                   // edge softness (px) grows as dots fade
  float cov = clamp((rad - d) / soft + 0.5, 0.0, 1.0);
  float halo = 0.22 * P * P * exp(-max(d - rad, 0.0) / ((0.12 + 0.2 * blur) * pitch)) * (1.0 - cov);   // LED bloom
  alpha = (alpha * cov + halo) * mask * win * presence;

  float core = clamp(P * P * 1.1, 0.0, 0.9) * mix(0.3, 1.0, fresh);
  float3 cy = mix(u.you.rgb, u.youCore.rgb, core);
  float3 ca = mix(u.agent.rgb, u.agentCore.rgb, core);
  float side = 1.0 - smoothstep(0.42, 0.58, pt.x / W);   // unlit dots lean to their side's colour
  float own = mix(side, ratio, smoothstep(0.02, 0.12, tot));
  float3 col = clamp(mix(ca, cy, own) + (cy - ca) * (own - 0.5) * 0.4, 0.0, 1.0);
  return float4(col * alpha, alpha) + glow * (1.0 - alpha);   // crisp dots over the glow
}

// One beam sample lighting the grid, one thread per dot: the same arithmetic
// as `DotScopeSimulation.raster` and the phosphor loop in its `beam`. Each
// dot's nearest point on each trace (segments between subsamples, three
// columns either side) lights it, the afterglow decays, and only the beam's
// core is max-blended into it, so trails stay thin.

struct DotScopeBeamUniforms {
  uint columns, rows, samples, subsamples;
  uint offset;      // this sample's first float in `trace`
  uint reset;       // start the phosphor over
  float headKeep, tailKeep, tailBrightness;
};

kernel void dotScopeBeam(device float2 *head [[buffer(0)]],
                         device float2 *tail [[buffer(1)]],
                         device float4 *lit [[buffer(2)]],
                         const device float *trace [[buffer(3)]],
                         constant DotScopeBeamUniforms &u [[buffer(4)]],
                         uint n [[thread_position_in_grid]]) {
  if (n >= u.columns * u.rows) return;
  int i = int(n % u.columns), j = int(n / u.columns);
  int sub = int(u.subsamples), samples = int(u.samples);
  float dx = 1.0 / float(sub);
  int s0 = max(0, (i - 3) * sub), s1 = min(samples - 1, (i + 3) * sub);
  float2 h = u.reset ? float2(0.0) : head[n], t = u.reset ? float2(0.0) : tail[n];
  float4 value = float4(0.0);
  float now = 0.0, total = 0.0;
  for (int k = 0; k < 2; k++) {
    const device float *ys = trace + u.offset + uint(k * samples);
    const device float *br = trace + u.offset + uint((2 + k) * samples);
    float best = 1e9;
    int nearest = i * sub;
    float py0 = float(j);
    for (int s = s0; s < s1; s++) {
      float ay = ys[s], dy = ys[s + 1] - ay;
      float px = float(i) - float(s) * dx, py = py0 - ay;
      float along = clamp((px * dx + py * dy) / (dx * dx + dy * dy), 0.0, 1.0);
      float ex = px - along * dx, ey = py - along * dy, d2 = ex * ex + ey * ey;
      if (d2 < best) { best = d2; nearest = s; }
    }
    float onBeam = precise::exp(-best / 0.25);
    float instant = min(1.2, onBeam + 0.5 * precise::exp(-precise::sqrt(best) / 0.8)) * br[nearest];
    float core = onBeam * br[nearest];
    h[k] = max(h[k] * u.headKeep, core);
    t[k] = max(t[k] * u.tailKeep, core);
    float light = max(instant, max(h[k], u.tailBrightness * t[k]));
    value[k] = light;
    now += instant;
    total += light;
  }
  value.z = min(1.0, now / max(total, 1e-4));
  head[n] = h;
  tail[n] = t;
  lit[n] = value;
}

// ───────────────────────── Catch Up Drift Field ─────────────────────────
// The ambient dot-matrix backdrop behind the Catch Up stack and its fast
// "All Caught Up" finish (D-33 option 3: Drift field). Drawn on the same
// 3.5 pt LED grid and warm/cool pearl palette as DotScopeView.

struct CatchUpDriftUniforms {
  float4 grid;    // pitch (px), columns, rows, scale (px per pt)
  float4 origin;  // first cell (px), view height (px), dark (0 or 1)
  float4 look;    // time (s), level (0…1), swell (0…1), clearStrength (0…1)
  float4 centre;  // stage centre (pt.x, pt.y), title half-size (pt.w, pt.h)
  float4 you, youCore, agent, agentCore;
};

static float driftHash(float2 p) {
  return fract(sin(dot(p, float2(127.1, 311.7))) * 43758.5453);
}

static float driftNoise(float2 p) {
  float2 i = floor(p), f = fract(p), u = f * f * (3.0 - 2.0 * f);
  float a = driftHash(i), b = driftHash(i + float2(1.0, 0.0));
  float c = driftHash(i + float2(0.0, 1.0)), d = driftHash(i + float2(1.0, 1.0));
  return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

static float driftFbm(float2 p) {
  return 0.62 * driftNoise(p) + 0.38 * driftNoise(p * 2.03 + 7.1);
}

fragment float4 catchUpDriftFragment(float4 position [[position]],
                                     constant CatchUpDriftUniforms &u [[buffer(0)]]) {
  float pitch = u.grid.x, cols = u.grid.y, rows = u.grid.z, sc = u.grid.w;
  float2 g = (position.xy - u.origin.xy) / pitch;
  float2 cell = floor(g);
  if (cell.x < 0.0 || cell.y < 0.0 || cell.x >= cols || cell.y >= rows) return float4(0.0);
  float2 ctr = u.origin.xy + (cell + 0.5) * pitch;
  float d = length(position.xy - ctr);
  bool dark = u.origin.w > 0.5;

  float2 pt = ctr / sc - u.centre.xy;
  float dist = length(pt);
  float t = u.look.x, level = u.look.y, swell = u.look.z, tf = u.look.w;
  float breath = 0.5 + 0.5 * sin(6.2831853 * t / 3.8);

  // Offset from (0, 0) so the stage centre never sits in sin(0) = 0's trough.
  float2 q = pt / 105.0 + float2(3.7, 1.9);
  float2 w = float2(driftFbm(q + float2(0.0, t * 0.04)), driftFbm(q + float2(5.2, -t * 0.035)));
  float n = driftFbm(q + 1.4 * w + float2(t * 0.045, -t * 0.025));
  float I = 0.05 + 0.28 * pow(max(n, 0.0), 2.0) * (0.85 + 0.15 * breath);

  // A calm, gently pulsating radial aura on the All Caught Up screen.
  float pulse = swell * (0.55 + 0.45 * breath) * exp(-dist * dist / (2.0 * 195.0 * 195.0));
  I += 0.24 * pulse;

  float clearStrength = tf < 0.0 ? 0.0 : clamp(tf / 0.3, 0.0, 1.0);
  float e = length(pt / (u.centre.zw + float2(32.0, 24.0)));
  float clear = mix(1.0, mix(0.55, 1.0, smoothstep(0.45, 1.15, e)), clearStrength);
  float P = clamp(I * level * clear, 0.0, 1.0);
  float ratio = clamp(mix(w.x, 0.68, clamp(pulse * 0.8, 0.0, 0.55)), 0.0, 1.0);

  float a0 = dark ? 0.022 : 0.032;
  float top = dark ? 0.36 : 0.40;
  float alpha = a0 + (top - a0) * pow(max(P, 1e-5), dark ? 1.05 : 0.95);
  float rad = (0.24 + 0.13 * pow(max(P, 1e-5), 0.65)) * pitch;
  float cov = clamp((rad - d) + 0.5, 0.0, 1.0);
  float halo = 0.10 * P * P * exp(-max(d - rad, 0.0) / (0.12 * pitch)) * (1.0 - cov);
  alpha = alpha * cov + halo;

  float core = clamp(P * P * 1.1, 0.0, 0.9) * 0.5;
  float3 cy = mix(u.you.rgb, u.youCore.rgb, core);
  float3 ca = mix(u.agent.rgb, u.agentCore.rgb, core);
  float3 col = clamp(mix(ca, cy, ratio), 0.0, 1.0);
  return float4(col * alpha, alpha);
}
