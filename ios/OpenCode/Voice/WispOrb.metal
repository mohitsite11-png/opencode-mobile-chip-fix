#include <metal_stdlib>
using namespace metal;

// Wisp's orb (`wisp-orb/src`, render.rs and raster.rs) on the GPU: one
// compute thread per LED cell (`wispOrbCells`, `evaluate_duplex_cells`), then
// one fragment per pixel (`wispOrbFragment`, `rasterize_pixels`' round path).
// Constants and curves are Wisp's; field names follow `WispOrbUniforms`
// (WispOrbSim.swift, same layout).

struct WispOrbUniforms {
  float4 grid, clock, levels, mixA, mixB, tintBase, tintCore, phosphor, tuneA, tuneB, power, rim;
  float4 gazeA, gazeB, gazeAxis, gazeE1, gazeE2, gazeDir;
  float4 couplingA, couplingB, couplingC, couplingTilt, couplingBand, toolPulse0, toolPulse1, toolPulseEnv;
  float4 choreoA, choreoB, choreoC, choreoD;
  float4 circles[21];
  float4 attentiveA, attentiveB, attentiveC, fidgetA, fidgetB, fidgetC, idleA, idleB;
  float4 view, glow, clipRect, clipShape;
};

/// One cell for the rasteriser: (dot radius, halo radius, dot alpha, halo alpha), colour.
struct WispOrbCell {
  float4 geo;
  float4 colour;
};

constant float WISP_TAU = 6.28318530718;
constant float WISP_PI = 3.14159265359;
constant float WISP_STEP = 1.0 / 240.0;
constant float WISP_BLEED = 10.0;

constant float3 USER_BASE = float3(0.60, 0.90, 0.98);
constant float3 USER_CORE = float3(0.96, 0.99, 1.00);
constant float3 AGENT_BASE = float3(0.44, 0.91, 0.68);
constant float3 AGENT_CORE = float3(0.99, 0.93, 0.72);
constant float3 FRINGE_RGB = float3(1.00, 0.95, 0.78);
constant float3 RUNNING_ACCENT = float3(0.52, 0.75, 1.00);
constant float3 PHOSPHOR_TEAL = float3(0.30, 0.86, 0.78);
constant float3 PHOSPHOR_PEARL = float3(0.93, 1.00, 0.99);
constant float3 MUTED_DOT = float3(0.50, 0.25, 0.27);
constant float3 MUTED_PLATE = float3(26.0, 14.0, 16.0) / 255.0;
constant float3 MUTED_RIM = float3(248.0, 113.0, 113.0) / 255.0;

constant float3 KIT_POLE = float3(-0.62, -0.20, 0.758);
constant float3 WISP_POLE = float3(0.62, 0.16, 0.768);
constant float3 RELAY_ORIGIN = float3(-0.8321, 0.0832, 0.5484);
constant float3 SPIRAL_AXIS = float3(-0.2592, 0.8674, 0.4249);
constant float3 SPIRAL_E1 = float3(0.9585, 0.1798, 0.2214);
constant float3 SPIRAL_AXIS_B = float3(0.3124, 0.8486, 0.4269);
constant float3 SPIRAL_E1_B = float3(0.9410, -0.2215, -0.2558);

// Wisp's smoothstep accepts reversed edges, which Metal's leaves undefined.
static inline float ws(float a, float b, float x) {
  float t = clamp((x - a) / (b - a), 0.0, 1.0);
  return t * t * (3.0 - 2.0 * t);
}

static inline float bump(float d, float w) {
  float q = d / w;
  return exp(-q * q);
}

static inline float3 mix3(float3 a, float3 b, float t) { return mix(a, b, clamp(t, 0.0, 1.0)); }

/// `fast_pow01`: 0 at or below 1e-6, 1 at or above 1.
static inline float pow01(float x, float y) {
  if (x <= 1e-6) return 0.0;
  if (x >= 1.0) return 1.0;
  return pow(x, y);
}

static inline float spow(float x, float y) { return x <= 0.0 ? 0.0 : pow(x, y); }

static inline float geodesic(float3 n, float3 pole) { return acos(clamp(dot(n, pole), -1.0, 1.0)); }

static inline float euclid(float x, float m) { return x - m * floor(x / m); }

// MARK: Per-cell light

struct GazeCell {
  float3 n;
  float gain, light, tint;
};

/// `gaze_cell`, Refractive Lens.
static GazeCell gazeCell(constant WispOrbUniforms &u, float3 n, float r) {
  GazeCell out = {n, 1.0, 0.0, 0.0};
  float mixG = u.gazeA.x;
  if (mixG <= 1e-4) return out;
  float warp = u.gazeA.y, blend = u.gazeA.z, pupilR = u.gazeA.w;
  float irisW = u.gazeB.x, pupilWell = u.gazeB.y, bright = u.gazeB.z, limbK = u.gazeB.w;
  float3 axis = u.gazeAxis.xyz, e1 = u.gazeE1.xyz, e2 = u.gazeE2.xyz;
  float2 toward = u.gazeDir.xy, limbDir = u.gazeDir.zw;

  float c = clamp(dot(n, axis), -1.0, 1.0);
  float ang = acos(c);
  float x = dot(n, e1), y = dot(n, e2);
  float s = sqrt(x * x + y * y);
  float cp = s > 1e-5 ? x / s : 1.0, sp = s > 1e-5 ? y / s : 0.0;
  float face = cp * toward.x + sp * toward.y;
  float rhoI = pupilR + irisW;
  float skirt = clamp(rhoI * 2.6, 0.6, 1.7);
  float uu = min(ang / skirt, 1.0);
  float env = 0.5 + 0.5 * cos(WISP_PI * uu);
  float gather = sin(WISP_PI * uu);

  float crescentK = 0.3 + 0.7 * spow(0.5 + 0.5 * face, 2.5);
  float caustic = 1.3 * bump(ang - rhoI, 0.05 + 0.2 * irisW) * crescentK;
  float lip = 0.3 * bump(ang - pupilR * 1.2, 0.055);
  float dang = warp * 0.7 * rhoI * gather;
  float dphi = warp * 0.22 * env;
  float shRing = caustic + lip;

  float hemi = ws(-0.35, 0.55, c);
  float advect = warp * 0.20 * sin(ang) * hemi;
  float ang2 = clamp(ang + dang + advect, 0.0, WISP_PI);
  float sd = sin(dphi), cd = cos(dphi);
  float cp2 = cp * cd - sp * sd, sp2 = sp * cd + cp * sd;
  float sa = sin(ang2), ca = cos(ang2);
  out.n = sa * (cp2 * e1 + sp2 * e2) + ca * axis;

  float well = 1.0 - ws(pupilR * 0.35, pupilR * 1.35, ang);
  float ring = shRing * (1.0 - 0.85 * well);
  float facing = r > 1e-3 ? max((n.x * limbDir.x + n.y * limbDir.y) / r, 0.0) : 0.0;
  float limb = spow(1.0 - n.z, 1.4) * facing * facing * limbK;
  float deep = 0.88 * pupilWell * well * mixG;
  float gathered = blend * mixG;
  float periphery = (1.0 - env) * hemi;
  float crescent = ring * (0.35 + 0.65 * (0.5 + 0.5 * face));
  out.gain = (1.0 - deep) * (1.0 - 0.6 * gathered * env) * (1.0 - 0.26 * gathered * periphery)
    * (1.0 + 2.2 * gathered * ring + 4.0 * 0.26 * gathered * crescent);
  float add = 0.22 + 0.6 * (1.0 - blend);
  out.light = mixG * bright * (add * ring + 0.5 * 0.26 * crescent) + 0.8 * limb;
  out.tint = min(mixG * (0.4 * env + 0.9 * ring) + 0.8 * limb, 1.0);
  return out;
}

struct CouplingCell {
  float3 nu, na;
  float kU, kA, argU, argA, liftU, liftA, crisp, thinkU, thinkA;
};

static float3 wispTilt(float3 n, float2 t) {
  float a = sqrt(t.x * t.x + t.y * t.y);
  if (a < 1e-5) return n;
  float kx = t.y / a, ky = -t.x / a;
  float s = sin(a), c = cos(a);
  float kv = kx * n.x + ky * n.y;
  float3 cr = float3(ky * n.z, -kx * n.z, kx * n.y - ky * n.x);
  return float3(n.x * c + cr.x * s + kx * kv * (1.0 - c), n.y * c + cr.y * s + ky * kv * (1.0 - c), n.z * c + cr.z * s);
}

static float toolPulseLight(constant WispOrbUniforms &u, float3 n) {
  float sum = 0.0;
  float4 pulses[2] = {u.toolPulse0, u.toolPulse1};
  float envs[2] = {u.toolPulseEnv.x, u.toolPulseEnv.y};
  for (int i = 0; i < 2; i++) {
    if (envs[i] <= 1e-3) continue;
    float d = geodesic(n, pulses[i].xyz);
    float front = pulses[i].w;
    float crest = bump(d - front, 0.30);
    float fill = 0.32 * (1.0 - ws(0.0, max(front + 0.25, 0.25), d));
    sum += envs[i] * (crest + fill);
  }
  return min(sum, 1.1);
}

/// `coupling_cell`, Harmonic Twist (mode 0) or Voice Carry (mode 1).
static CouplingCell couplingCell(constant WispOrbUniforms &u, float3 n) {
  CouplingCell c = {n, n, 1.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0};
  if (u.couplingA.x < 0.5) return c;
  float twist = u.couplingA.z, spin = u.couplingA.w;
  float run = u.couplingC.z;
  c.liftU = u.couplingC.x;
  c.liftA = u.couplingC.y;
  c.crisp = 1.0;
  float crown = 0.76 + 0.24 * max(n.z, 0.0);
  float pulse = toolPulseLight(u, n);
  c.thinkU = (0.72 - 0.16 * run) * crown + 0.42 * pulse;
  c.thinkA = (0.14 + 0.46 * run) * crown + 0.38 * pulse;
  if (u.couplingA.y > 0.5) {
    float a = spin + 1.2 * twist * n.y;
    float s = sin(a), co = cos(a);
    float3 rotU = float3(n.x * co + n.z * s, n.y, n.z * co - n.x * s);
    float sa = sin(-0.65 * a), ca = cos(-0.65 * a);
    float3 rotA = float3(n.x * ca + n.z * sa, n.y, n.z * ca - n.x * sa);
    float3 m = mix(rotU, rotA, clamp(run, 0.0, 1.0));
    c.nu = rotU;
    c.na = m * rsqrt(max(dot(m, m), 1e-6));
    c.argU = u.couplingB.x * sin(4.2 * geodesic(n, KIT_POLE) - u.couplingB.z) + 0.55 * pulse;
    c.argA = u.couplingB.y * sin(4.2 * geodesic(n, WISP_POLE) - u.couplingB.w) - 0.45 * pulse;
  } else {
    float3 m = n;
    if (abs(twist) > 1e-4) {
      float a = spin + 1.1 * twist * n.y;
      float s = sin(a), co = cos(a);
      m = float3(n.x * co + n.z * s, n.y, n.z * co - n.x * s);
    }
    c.nu = wispTilt(m, u.couplingTilt.xy);
    c.na = wispTilt(n, u.couplingTilt.zw);
    float open = u.couplingC.w;
    c.kU = open;
    c.kA = open * (1.0 - 0.06 * run);
    float lu = asin(clamp(c.nu.y, -1.0, 1.0)), la = asin(clamp(c.na.y, -1.0, 1.0));
    c.argU = u.couplingBand.x * sin(5.0 * lu + u.couplingBand.z) + 0.60 * pulse;
    c.argA = u.couplingBand.y * sin(5.0 * la - u.couplingBand.w) - 0.52 * pulse;
  }
  return c;
}

/// `PowerFrame::sample`: (phase shift, flat light, wave light).
static float3 powerSample(constant WispOrbUniforms &u, float nz) {
  float wakeAge = u.power.y, sleepAge = u.power.z, cool = u.power.w;
  if (!(wakeAge >= 0.0 || sleepAge >= 0.0 || cool > 1e-3)) return float3(0.0);
  float rho = acos(clamp(nz, 0.0, 1.0));
  float arg = 0.0, flat = 0.0, wave = 0.0;
  const float anticipate = 0.035, wakeSpring = 0.36, wakeWave = 0.52, sleepWave = 0.68;
  if (wakeAge >= 0.0) {
    if (wakeAge < anticipate) {
      float g = clamp(wakeAge / anticipate, 0.0, 1.0);
      arg -= 0.55 * g * rho;
      float k = 0.48 * g * bump(rho, 0.38);
      flat += 0.38 * k;
      wave += 0.62 * k;
    } else {
      float t = wakeAge - anticipate;
      float uu = clamp(t / wakeSpring, 0.0, 1.35);
      float front = 1.65 * (1.0 - exp(-2.15 * uu));
      float rise = ws(0.0, 0.04, t);
      float env = rise * (1.0 - ws(0.24, wakeWave - anticipate, t));
      arg += 1.05 * env * sin(3.6 * rho - 8.8 * t);
      float crest = bump(rho - front, 0.30);
      float coreFill = 1.0 - ws(0.0, max(front + 0.24, 0.25), rho);
      float k = env * (0.64 * crest + 0.26 * coreFill);
      flat += 0.22 * k;
      wave += 0.78 * k;
    }
  }
  if (sleepAge >= 0.0 || cool > 1e-3) {
    float age = max(sleepAge, 0.0);
    float rise = sleepAge >= 0.0 ? ws(0.0, 0.075, age) : 1.0;
    float pull = rise * (1.0 - ws(0.12, sleepWave, age)) * cool;
    arg += 0.95 * pull * sin(3.4 * rho + 6.8 * age);
    float coreFocus = 0.24 + 0.76 * nz * nz;
    float k = rise * cool * coreFocus * 1.15;
    flat += 0.20 * k;
    wave += 0.80 * k;
  }
  return float3(arg, flat, wave);
}

static float ignitionSpiral(constant WispOrbUniforms &u, bool rm, float3 n, float theta, float phi) {
  float ignite = clamp(u.clock.w, 0.0, 1.0);
  float depth = 0.24 + 0.76 * ws(-0.55, 0.55, n.z);
  if (rm) {
    float band = WISP_PI * 0.5 - 0.12 * (1.0 - ignite);
    return 0.56 * bump(theta - band, 0.22) * depth;
  }
  float spin = u.clock.z;
  float centre = 1.28 + 0.29 * ignite;
  float delta = spin - phi;
  float skewed = delta - 0.30 * sin(delta);
  float swell = 0.22 + 0.78 * spow(0.5 + 0.5 * cos(skewed), 1.45);
  float width = 0.19 + 0.05 * (1.0 - max(n.z, 0.0));
  float wave = 0.045 * sin(delta - 0.6 * u.clock.x);
  float mainRibbon = bump(theta - (centre + wave), width) * swell * depth;
  float3 e2b = cross(SPIRAL_AXIS_B, SPIRAL_E1_B);
  float thetaB = acos(clamp(dot(n, SPIRAL_AXIS_B), -1.0, 1.0));
  float phiB = atan2(dot(n, e2b), dot(n, SPIRAL_E1_B));
  float deltaB = 0.78 * spin + 2.1 - phiB;
  float swellB = 0.20 + 0.80 * spow(0.5 + 0.5 * cos(deltaB), 1.5);
  float subRibbon = bump(thetaB - 1.54, 0.21) * swellB * (0.24 + 0.16 * ignite) * depth;
  return 1.08 * mainRibbon + subRibbon;
}

/// `IdleFrame::light`, Breathing Ember.
static float idleLight(constant WispOrbUniforms &u, float3 n) {
  float weight = u.idleA.x;
  if (weight <= 1e-3) return 0.0;
  float sy = u.idleB.x, cy = u.idleB.y, sp = u.idleB.z, cp = u.idleB.w;
  float x1 = n.x * cy - n.z * sy;
  float z1 = n.x * sy + n.z * cy;
  float3 q = float3(x1, n.y * cp - z1 * sp, n.y * sp + z1 * cp);
  if (q.z <= 0.0) return 0.0;
  float t = u.idleA.y, perk = u.idleA.z;
  float breath = 0.5 + 0.5 * sin(t * WISP_TAU / 5.4);
  float ex = 0.22 * sin(0.41 * t) - 0.14 * perk;
  float ey = 0.18 + 0.14 * cos(0.31 * t + 1.1) - 0.10 * perk;
  float coreD = length(q.xy - float2(ex, ey));
  float core = bump(coreD, 0.34 + 0.08 * breath) * (0.28 + 0.18 * breath + 0.18 * perk);
  float lon = atan2(q.x, q.z);
  float lat = asin(clamp(q.y, -1.0, 1.0));
  float waveA = 0.22 * sin(1.5 * lon - 0.58 * t) + 0.14;
  float waveB = -0.18 * sin(2.0 * lon + 0.43 * t + 1.7) - 0.06;
  float tideA = bump(lat - waveA, 0.19) * (0.45 + 0.55 * cos(lon - 0.62 * t));
  float tideB = bump(lat - waveB, 0.22) * (0.45 + 0.55 * cos(lon + 0.48 * t + 2.1));
  float light = core + 0.24 * tideA + 0.17 * tideB;
  return weight * light * ws(0.0, 0.25, q.z);
}

/// `AttentiveFrame::light`: blinking eyes and their meniscus.
static float attentiveLight(constant WispOrbUniforms &u, float3 n) {
  float weight = u.attentiveA.x;
  if (weight <= 1e-3) return 0.0;
  float sy = u.attentiveC.x, cy = u.attentiveC.y, sp = u.attentiveC.z, cp = u.attentiveC.w;
  float x1 = n.x * cy - n.z * sy;
  float z1 = n.x * sy + n.z * cy;
  float3 q = float3(x1, n.y * cp - z1 * sp, n.y * sp + z1 * cp);
  if (q.z <= 0.0) return 0.0;
  float t = u.attentiveA.y, blink = u.attentiveA.z, perk = u.attentiveA.w;
  float breath = 0.5 + 0.5 * sin(t * WISP_TAU / 4.6);
  float aura = (0.04 + 0.04 * breath) * spow(q.z, 0.6);
  float open = (1.0 - 0.90 * blink) * (1.0 + 0.25 * perk);
  float ex = u.attentiveB.x, ey = -0.06 + u.attentiveB.y - 0.03 * perk;
  float halfH = max(0.118 * open, 0.014);
  float eyeL = 1.0 - ws(0.62, 1.24, length(float2((q.x - (ex - 0.25)) / 0.082, (q.y - ey) / halfH)));
  float eyeR = 1.0 - ws(0.62, 1.24, length(float2((q.x - (ex + 0.25)) / 0.082, (q.y - ey) / halfH)));
  float eyes = max(eyeL, eyeR) * (0.86 + 0.14 * perk);
  float lid = 0.42 * blink * bump(q.y - ey, 0.032) * (1.0 - ws(0.32, 0.48, abs(q.x - ex)));
  float arcR = length(float2(q.x - ex, q.y - (ey + 0.07)));
  float meniscus = bump(arcR - 0.16, 0.036) * ws(ey + 0.13, ey + 0.21, q.y) * (0.18 + 0.52 * perk);
  return weight * (max(max(eyes, lid), meniscus) + aura) * ws(0.0, 0.25, q.z);
}

/// `FidgetFrame::light`: Thinking's pole bounce or aurora.
static float fidgetLight(constant WispOrbUniforms &u, float3 n) {
  if (n.z <= 0.0) return 0.0;
  float kind = u.fidgetA.x, env = u.fidgetA.y;
  float front = ws(0.0, 0.22, n.z);
  if (kind > 0.5 && kind < 1.5) {
    float2 pos = u.fidgetB.xy;
    float dx = (n.x - pos.x) * u.fidgetB.z, dy = (n.y - pos.y) * u.fidgetB.w;
    float head = 1.15 * exp(-0.5 * (dx * dx + dy * dy));
    float velY = u.fidgetC.x;
    float behindY = (pos.y - n.y) * (velY >= 0.0 ? 1.0 : -1.0);
    float wakeEnv = ws(-0.04, 0.05, behindY) * exp(-4.2 * max(behindY, 0.0)) * abs(velY);
    float wake = 0.62 * wakeEnv * bump(n.x - pos.x, 0.085);
    float cap = u.fidgetC.z * bump(n.y - u.fidgetC.y, 0.14) * bump(n.x, 0.24);
    return env * (head + wake + cap) * front;
  }
  if (kind > 1.5) {
    float phase = u.fidgetB.w;
    float lon = atan2(n.x, n.z);
    float crest1 = 0.14 * sin(2.0 * lon - phase);
    float crest2 = -0.12 * sin(2.0 * lon + phase + 1.1);
    float band1 = bump(dot(n, u.fidgetB.xyz) - crest1, 0.18) * (0.55 + 0.45 * cos(lon - phase));
    float band2 = bump(dot(n, u.fidgetC.xyz) - crest2, 0.20) * (0.55 + 0.45 * cos(lon + phase + 0.8));
    return env * (0.62 * band1 + 0.48 * band2) * front;
  }
  return 0.0;
}

/// `special_field_light`: ignition spiral and pour, confirm, and the
/// personalities.
static float specialLight(constant WispOrbUniforms &u, bool rm, float3 n, float r, float breath, float bodyWave) {
  float light = 0.0;
  float cometMix = u.mixA.y;
  float pour = u.tintCore.w;
  bool pourActive = pour >= 0.0;
  if (cometMix > 0.005 || pourActive) {
    float theta = acos(clamp(dot(n, SPIRAL_AXIS), -1.0, 1.0));
    float3 e2 = cross(SPIRAL_AXIS, SPIRAL_E1);
    float phi = atan2(dot(n, e2), dot(n, SPIRAL_E1));
    if (cometMix > 0.005) light += cometMix * ignitionSpiral(u, rm, n, theta, phi);
    if (pourActive) {
      float spread = 0.18 + 0.85 * pour;
      float fade = ws(0.0, 0.24, pour) * (1.0 - ws(0.46, 1.0, pour));
      float depth = 0.38 + 0.62 * ws(-0.35, 0.55, n.z);
      light += fade * bump(theta - 1.48, spread) * 0.54 * depth;
    }
  }
  float swirlMix = u.mixA.w;
  if (swirlMix > 0.005) {
    float swirl;
    if (rm) {
      swirl = 0.42 * (1.0 - 0.35 * r);
    } else {
      float theta = atan2(n.y, n.x);
      float arms = 0.5 + 0.5 * cos(3.0 * theta + u.clock.y * 1.85 - 3.1 * r);
      swirl = arms * r * (1.15 - 0.35 * r) * 0.75;
    }
    light += swirlMix * swirl * (1.0 - u.phosphor.w);
  }
  float confirm = u.mixB.x;
  if (confirm > 0.005) {
    float pulse = rm ? 0.5 : 0.5 + 0.5 * sin(u.clock.x * WISP_TAU * 0.75);
    float alert = 0.48 * bump(r - 0.76, 0.16) + (0.20 + 0.18 * pulse) * (0.4 + 0.6 * bodyWave);
    light += confirm * alert;
  }
  return light + idleLight(u, n) + attentiveLight(u, n) + fidgetLight(u, n);
}

/// `ChoreoFrame::excite`: Thinking's tool choreography on both lattices.
static float2 choreoExcite(constant WispOrbUniforms &u, float3 n, float baseU, float baseA, float bodyU, float bodyA) {
  if (u.choreoA.x < 0.5) return float2(baseU * (0.05 + 0.95 * bodyU), baseA * (0.05 + 0.95 * bodyA));
  float crown = 0.70 + 0.30 * max(n.z, 0.0);
  float2 out = float2(0.0);
  float wDelegate = u.choreoA.y, wReason = u.choreoA.z, wScan = u.choreoA.w, wSpark = u.choreoB.x;
  if (wDelegate > 1e-4) {
    float depth = 0.34 + 0.66 * ws(-0.35, 0.55, n.z);
    float theta = acos(clamp(dot(n, RELAY_ORIGIN), -1.0, 1.0));
    float travel = 2.15 * theta - u.choreoB.y;
    float c = 0.5 + 0.5 * cos(travel);
    float crest = c * c * c;
    float arcEnv = spow(sin(theta), 0.65) * depth;
    float progress = clamp(theta / WISP_PI, 0.0, 1.0);
    float uRelay = (0.76 * (1.0 - 0.55 * progress) * crest + 0.12 * (1.0 - progress)) * arcEnv;
    float aRelay = (0.72 * (0.35 + 0.65 * progress) * crest + 0.10 * progress) * arcEnv;
    out += wDelegate * float2(0.28 * baseU * (0.08 + 0.92 * bodyU) + uRelay, 0.28 * baseA * (0.08 + 0.92 * bodyA) + aRelay);
  }
  if (wReason > 1e-4) {
    float3 n0 = u.circles[0].xyz, e10 = u.circles[1].xyz, e20 = u.circles[2].xyz;
    float3 n1 = u.circles[3].xyz, e11 = u.circles[4].xyz, e21 = u.circles[5].xyz;
    float az0 = atan2(dot(n, e20), dot(n, e10));
    float ring0 = bump(dot(n, n0) + 0.045 * sin(2.0 * az0 + u.choreoD.y), 0.165);
    float az1 = atan2(dot(n, e21), dot(n, e11));
    float ring1 = bump(dot(n, n1) + 0.045 * sin(2.0 * az1 - u.choreoD.x), 0.165);
    float node = 0.28 * ring0 * ring1;
    out += wReason * float2(0.48 * baseU * (0.06 + 0.94 * bodyU) + (0.50 * ring0 + node) * crown,
                            0.48 * baseA * (0.06 + 0.94 * bodyA) + (0.48 * ring1 + node) * crown);
  }
  if (wScan > 1e-4) {
    float depth = 0.30 + 0.70 * ws(-0.42, 0.52, n.z);
    float streams[2];
    for (int k = 0; k < 2; k++) {
      float3 sn = u.circles[6 + 3 * k].xyz, se1 = u.circles[7 + 3 * k].xyz, se2 = u.circles[8 + 3 * k].xyz;
      float az = atan2(dot(n, se2), dot(n, se1));
      float behind = euclid((k == 0 ? u.choreoB.z : u.choreoB.w) - az, WISP_TAU);
      float env = ws(0.0, 0.72, behind) * exp(-0.44 * behind) * (1.0 - ws(WISP_TAU - 0.65, WISP_TAU, behind));
      streams[k] = bump(dot(n, sn), 0.185) * (0.22 + 0.92 * env);
    }
    float scanU = (0.64 * streams[0] + 0.34 * streams[1]) * depth;
    float scanA = (0.34 * streams[0] + 0.62 * streams[1]) * depth;
    out += wScan * float2(0.34 * baseU * (0.10 + 0.90 * bodyU) + scanU, 0.34 * baseA * (0.10 + 0.90 * bodyA) + scanA);
  }
  if (wSpark > 1e-4) {
    float depth = 0.34 + 0.66 * ws(-0.40, 0.55, n.z);
    float surges = 0.0, wakes = 0.0;
    float heads[3] = {u.choreoC.x, u.choreoC.y, u.choreoC.z};
    for (int k = 0; k < 3; k++) {
      float3 mn = u.circles[12 + 3 * k].xyz, me1 = u.circles[13 + 3 * k].xyz, me2 = u.circles[14 + 3 * k].xyz;
      float crossD = dot(n, mn);
      float band = bump(crossD, 0.135);
      if (band < 1e-3) continue;
      float psi = atan2(dot(n, me2), dot(n, me1));
      float behind = euclid(heads[k] - psi, WISP_TAU);
      float dHead = behind < WISP_PI ? behind : behind - WISP_TAU;
      surges += bump(dHead, 0.36) * bump(crossD, 0.155);
      float wakeEnv = ws(0.0, 0.55, behind) * exp(-0.82 * behind) * (1.0 - ws(WISP_TAU - 0.65, WISP_TAU, behind));
      wakes += wakeEnv * band;
    }
    float poles = 0.12 * (bump(n.y + 0.78, 0.22) + bump(n.y - 0.78, 0.22));
    float sparkU = (0.78 * min(surges, 1.2) + 0.44 * min(wakes, 1.2) + poles) * depth * crown;
    float sparkA = (0.58 * min(surges, 1.2) + 0.34 * min(wakes, 1.2)) * depth * crown;
    out += wSpark * float2(0.34 * baseU * (0.10 + 0.90 * bodyU) + sparkU, 0.34 * baseA * (0.10 + 0.90 * bodyA) + sparkA);
  }
  return out;
}

/// The newest `WISP_TRACE` steps of both voices' wave history, newest first:
/// (user amplitude, user first harmonic, agent amplitude, agent harmonic).
/// The lens reads at most 0.24 s (58 steps) back.
constant uint WISP_TRACE = 64;

/// `WaveTrace::past`: lerp between steps `delay / STEP` and the one before.
static float4 tracePast(constant float4 *traces, float delay) {
  float d = clamp(delay / WISP_STEP, 0.0, float(WISP_TRACE - 2));
  uint i = uint(d);
  float k = d - float(i);
  return traces[i] * (1.0 - k) + traces[i + 1] * k;
}

// MARK: Cells

kernel void wispOrbCells(constant WispOrbUniforms &u [[buffer(0)]],
                         device float4 *phosphor [[buffer(1)]],
                         constant float4 *traces [[buffer(2)]],
                         device WispOrbCell *cells [[buffer(3)]],
                         uint2 gid [[thread_position_in_grid]]) {
  uint cols = uint(u.grid.x);
  if (gid.x >= cols || gid.y >= cols) return;
  uint idx = gid.y * cols + gid.x;
  float pitch = u.grid.y, radius = u.grid.z;
  float off = (float(cols) - 1.0) * 0.5;
  float cx = (float(gid.x) - off) * pitch, cy = (float(gid.y) - off) * pitch;
  float invRadius = 1.0 / radius;
  float nx = cx * invRadius, ny = cy * invRadius;
  float ny2 = ny * ny;
  float r2 = nx * nx + ny2;
  float fastFall = u.phosphor.x, slowFall = u.phosphor.y, trail = u.phosphor.z, duck = u.phosphor.w;
  float4 ph = phosphor[idx];
  if (r2 >= u.grid.w) {
    phosphor[idx] = ph * float4(fastFall, slowFall, fastFall, slowFall);
    cells[idx] = WispOrbCell{float4(0.0), float4(0.0)};
    return;
  }

  bool rm = u.tintBase.w > 0.5;
  float time = u.clock.x, phase = u.clock.y;
  float userLevel = u.levels.x, agentLevel = u.levels.y;
  float sleepMix = u.mixA.x, cometMix = u.mixA.y, thinkMix = u.mixA.z;
  float mutedMix = u.mixB.y;
  float contrast = u.tuneA.x, brightness = u.tuneA.y, response = u.tuneA.z, interference = u.tuneA.w;
  float dotSize = u.tuneB.x, glowKnob = u.tuneB.y, phaseDiff = u.tuneB.z;
  bool coupled = u.couplingA.x > 0.5;

  float breath = rm ? 0.5 : 0.5 + 0.5 * sin(time * WISP_TAU / 5.5);
  float sleepPresence = clamp(0.34 + 0.40 * userLevel, 0.34, 0.58);
  float presence = clamp(sleepPresence * sleepMix + 0.92 * (1.0 - sleepMix), 0.24, 1.0);
  float duo = ws(0.03, 0.14, min(userLevel, agentLevel));
  float toneThink = (coupled ? ws(0.08, 0.36, thinkMix) : 0.0) * (1.0 - duo);
  float toneTalk = ws(0.28, 0.72, thinkMix) * ws(0.02, 0.14, userLevel) * (1.0 - duo);
  float bandGain = 1.0 - 0.72 * duck;
  float sleepFloor = sleepMix;
  float uKickGain = clamp(u.levels.z, -0.4, 1.2) * 0.24;
  float aKickGain = clamp(u.levels.w, -0.4, 1.2) * 0.24;
  float sinUx = sin(phase * 0.41), cosUx = cos(phase * 0.41);
  float sinUy = sin(phase * 0.31), cosUy = cos(phase * 0.31);
  float aPhase = -phase + 2.15;
  float sinAx = sin(aPhase * 0.39), cosAx = cos(aPhase * 0.39);
  float sinAy = sin(aPhase * 0.29), cosAy = cos(aPhase * 0.29);

  float r = sqrt(r2);
  float mask = ws(0.85, 4.2, radius * (1.0 - r));
  float z = sqrt(max(1.0 - r2, 0.0));
  float3 n = float3(nx, ny, z);
  float3 pwr = powerSample(u, z);
  GazeCell gc = gazeCell(u, n, r);
  float wx = gc.n.x, wy = gc.n.y;
  CouplingCell cc = couplingCell(u, gc.n);

  // Kit's ribbon enters from the left.
  float delayU = ((nx + 1.0) * 0.5) * 0.24;
  float2 uTrace = tracePast(traces, delayU).xy;
  float uAmp = uTrace.x, uH1 = uTrace.y;
  float onsetU = (rm || abs(uKickGain) < 1e-4) ? 0.0
    : sin(sqrt((nx + 0.42) * (nx + 0.42) + ny2) * 9.5 - phase * 2.3) * uKickGain;
  float uu = cc.nu.x * cosUx + cc.nu.z * sinUx;
  float uv = cc.nu.y * cosUy - cc.nu.z * sinUy;
  float kU = 5.1 * cc.kU;
  float waveU = sin(kU * (uu + uv * 0.46) + phase * 1.12 + onsetU + 1.15 * uH1 + cc.argU + pwr.x)
    * cos(kU * (uv - uu * 0.34) - phase * 0.82);
  float bodyU = pow01(max(0.5 + 0.5 * waveU, 0.0), contrast);
  float waveK = waveU, bodyV = bodyU;
  if (toneTalk > 1e-3) {
    float3 m = gc.n;
    float ku = m.x * cosUx + m.z * sinUx;
    float kv = m.y * cosUy - m.z * sinUy;
    waveK = sin(5.1 * (ku + kv * 0.46) + phase * 1.12 + onsetU + 1.15 * uH1) * cos(5.1 * (kv - ku * 0.34) - phase * 0.82);
    float bk = pow01(max(0.5 + 0.5 * waveK, 0.0), contrast);
    bodyV = bodyU + (bk - bodyU) * toneTalk;
  }
  float reachU = 1.0 - 0.34 * ws(-0.25, 0.95, nx) * (1.0 - min(uAmp, 1.0));

  // The agent's counter-rotating ribbon enters from the right.
  float delayA = ((1.0 - nx) * 0.5) * 0.24;
  float2 aTrace = tracePast(traces, delayA).zw;
  float aAmp = aTrace.x, aH1 = aTrace.y;
  float onsetA = (rm || abs(aKickGain) < 1e-4) ? 0.0
    : sin(sqrt((nx - 0.42) * (nx - 0.42) + ny2) * 9.5 - phase * 2.1) * aKickGain;
  float au = cc.na.x * cosAx + cc.na.z * sinAx;
  float av = cc.na.y * cosAy - cc.na.z * sinAy;
  float kA = 4.9 * cc.kA;
  float waveA = sin(kA * (au - av * 0.44) - phase * 1.08 + onsetA + 1.15 * aH1 + cc.argA - 0.72 * pwr.x)
    * cos(kA * (av + au * 0.36) + phase * 0.78);
  float bodyA = pow01(max(0.5 + 0.5 * waveA, 0.0), contrast);
  float reachA = 1.0 - 0.34 * ws(-0.25, 0.95, -nx) * (1.0 - min(aAmp, 1.0));

  float special = specialLight(u, rm, n, r, breath, bodyU);
  float pwrLight = pwr.y + pwr.z * bodyU;
  float awakeQuiet = 1.0 - 0.28 * u.attentiveA.x * (1.0 - 0.70 * u.attentiveA.w);
  float idleFloor = 0.032 * (1.0 - 0.48 * sleepMix)
    + (0.055 + 0.055 * breath) * sleepFloor * (0.18 + 0.82 * bodyU)
    + 0.11 * (1.0 - sleepMix) * awakeQuiet * bodyU * (1.0 - 0.65 * cometMix);

  float2 thinkExc = choreoExcite(u, gc.n, cc.thinkU, cc.thinkA, bodyU, bodyA);
  float voiceU = bodyV * uAmp * response * 0.92 * reachU;
  float uExc = clamp((idleFloor + voiceU + special + pwrLight + cc.liftU * (0.06 + 0.94 * bodyU)
    + thinkMix * bandGain * thinkExc.x) * brightness, 0.0, 1.15);
  float aExc = clamp((bodyA * aAmp * response * 0.92 * reachA + cc.liftA * (0.08 + 0.92 * bodyA)
    + thinkMix * bandGain * thinkExc.y) * brightness, 0.0, 1.15);

  // `crisp_overlap`: crossing crests meet softly under a shared ceiling.
  if (cc.crisp > 0.0) {
    float voiceDuo = ws(0.04, 0.30, sqrt(max(uAmp, 0.0) * max(aAmp, 0.0)));
    float thinkDuo = thinkMix * bandGain * ws(0.24, 0.50, cc.thinkA);
    float duoK = cc.crisp * max(voiceDuo, 0.75 * thinkDuo);
    if (duoK > 0.0) {
      float crest = 0.26 * duoK * sqrt(bodyU * bodyA) * brightness;
      float ceiling = 1.15 - 0.27 * duoK;
      float nu = clamp(uExc * (1.0 - 0.34 * duoK * (1.0 - sqrt(bodyA))) + crest, 0.0, ceiling);
      float na = clamp(aExc * (1.0 - 0.34 * duoK * (1.0 - sqrt(bodyU))) + crest, 0.0, ceiling);
      uExc = nu;
      aExc = na;
    }
  }

  // Standing full-duplex interference fringes where the voices meet.
  float overlap = sqrt(max(uAmp, 0.0) * max(aAmp, 0.0) * reachU * reachA);
  float standing = max(0.5 + 0.5 * cos(13.0 * wx + phaseDiff) * cos(6.5 * wy), 0.0);
  float fringe = clamp(overlap * interference * (standing * sqrt(standing)) * 0.85 * brightness, 0.0, 1.0);
  float thinkBand = thinkMix * bandGain * (cc.thinkU + cc.thinkA);
  float band = (waveU * cc.thinkU + waveA * cc.thinkA) / (cc.thinkU + cc.thinkA + 1e-3);
  float weave = 0.0;
  if (toneTalk > 1e-3) {
    float meet = sqrt(max(uAmp, 0.0) * reachU * max(thinkBand, 0.0));
    float st = 0.5 * (waveK + band);
    weave = toneTalk * meet * st * st;
  }
  weave = clamp(weave * (0.6 + 0.4 * interference) * brightness, 0.0, 1.0);
  float kitShare = voiceU * brightness / (uExc + aExc + 0.03);

  float inU = min((uExc + 0.55 * fringe + 0.70 * weave) * gc.gain + gc.light, 1.15);
  float inA = min((aExc + 0.55 * fringe + 0.25 * weave) * gc.gain, 1.15);
  if (rm) {
    ph = float4(inU, inU, inA, inA);
  } else {
    ph = max(float4(inU, inU, inA, inA), ph * float4(fastFall, slowFall, fastFall, slowFall));
  }
  phosphor[idx] = ph;

  float eu = ph.x * (1.0 - trail) + ph.y * trail;
  float ea = ph.z * (1.0 - trail) + ph.w * trail;
  float power = clamp(1.0 - (1.0 - min(eu, 1.0)) * (1.0 - min(ea, 1.0)), 0.0, 1.0);
  float fresh = clamp((inU + inA + 0.012) / (eu + ea + 0.024), 0.0, 1.0);

  // `Tone::cell`.
  float3 base = u.tintBase.rgb, core = u.tintCore.rgb;
  float total = eu + ea;
  float energyGate = ws(0.004, 0.055, total);
  float agentShare = clamp(0.5 + 0.5 * ((ea - eu) / (total + 0.025)) * energyGate, 0.0, 1.0);
  if (toneThink > 1e-3) base = mix3(base, RUNNING_ACCENT, agentShare * energyGate * thinkMix * 0.34 * toneThink);
  if (toneTalk > 1e-3) {
    float kit = 0.88 * toneTalk * ws(0.02, 0.10, eu) * clamp(kitShare, 0.0, 1.0);
    base = mix3(base, USER_BASE, kit);
    core = mix3(core, USER_CORE, kit);
    float f = clamp(weave * 1.3, 0.0, 0.7) * toneTalk;
    base = mix3(base, FRINGE_RGB, f * 0.45);
    core = mix3(core, FRINGE_RGB, f);
  }
  if (duo > 1e-3) {
    float3 b = mix3(USER_BASE, AGENT_BASE, agentShare);
    float3 c = mix3(USER_CORE, AGENT_CORE, agentShare);
    float fMix = clamp(fringe * 1.15, 0.0, 0.85);
    float d = duo * energyGate;
    base = mix3(base, mix3(b, FRINGE_RGB, fMix * 0.65), d);
    core = mix3(core, mix3(c, FRINGE_RGB, fMix), d);
  }
  if (gc.tint > 1e-3) {
    base = mix3(base, PHOSPHOR_TEAL, gc.tint * 0.85);
    core = mix3(core, PHOSPHOR_PEARL, gc.tint);
  }

  // `build_cell_render`.
  float p = clamp(power, 1e-5, 1.0);
  float floorAlpha = 0.068 * (1.0 - 0.70 * ws(0.35, 0.95, r)) * presence;
  float dotA = (floorAlpha + (0.96 - floorAlpha) * pow01(p, 0.88 * (1.4 - 0.4 * fresh))) * mask;
  float shrink = 1.0 + ((0.82 + 0.18 * fresh) - 1.0) * ws(0.03, 0.20, p);
  float dotR = (0.25 + 0.17 * pow01(p, 0.6)) * shrink * pitch * (dotSize / 0.78);
  float haloA = p > 0.04 ? clamp(0.132 * p * p * mask * clamp(glowKnob / 0.42, 0.0, 3.0), 0.0, 0.85) : 0.0;
  float coreT = clamp(p * p * 1.1, 0.0, 0.90) * (0.30 + 0.70 * fresh);
  float3 rgb = mix3(base, core, coreT);
  float haloR = haloA > 0.0 ? dotR * 2.0 : dotR;

  // `dim_cells_for_mute`.
  if (mutedMix > 1e-3 && dotA > 0.0) {
    float rr = length(float2(cx, cy)) / max(radius, 1.0);
    dotA *= 1.0 - mutedMix * (0.42 + 0.45 * bump(rr, 0.42));
    haloA *= 1.0 - 0.9 * mutedMix;
    dotR *= 1.0 - 0.12 * mutedMix;
    rgb = mix3(rgb, MUTED_DOT, 0.85 * mutedMix);
  }
  cells[idx] = WispOrbCell{float4(dotR, haloR, dotA, haloA), float4(rgb, 0.0)};
}

// MARK: Raster

static inline void composite(thread float4 &dst, float3 rgb, float alpha) {
  float a = clamp(alpha, 0.0, 1.0);
  dst = float4(dst.rgb * (1.0 - a) + rgb * a, dst.a * (1.0 - a) + a);
}

static inline float coverage(float d, float aa) { return clamp(0.5 - d / max(aa, 1e-4), 0.0, 1.0); }

static inline float fastTanh(float x) {
  float c = clamp(x, -3.0, 3.0);
  float c2 = c * c;
  return c * (27.0 + c2) / (27.0 + 9.0 * c2);
}

static float wispBox(float2 p, float4 box, float corner) {
  float2 hs = 0.5 * (box.zw - box.xy);
  float r = min(corner, min(hs.x, hs.y));
  float2 q = abs(p - 0.5 * (box.xy + box.zw)) - hs + r;
  return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

/// `RimLight::shade`: the Fresnel band inside the limb and the specular hairline.
static void rimShade(constant WispOrbUniforms &u, const device WispOrbCell *cells, thread float4 &res,
                     float2 pt, float rPt, float dist, float aa) {
  float live = 1.0 - u.mixB.y;
  if (live <= 1e-3 || dist < -2.6 - aa || dist > 0.45 + aa) return;
  float radius = u.grid.z, pitch = u.grid.y;
  uint cols = uint(u.grid.x);
  float off = (float(cols) - 1.0) * 0.5;
  float2 un = pt / max(rPt, 1e-3);
  float3 left = mix3(u.tintBase.rgb, USER_BASE, 0.75 * clamp(u.rim.x, 0.0, 1.0));
  float3 right = mix3(u.tintBase.rgb, AGENT_BASE, 0.75 * clamp(u.rim.y, 0.0, 1.0));
  float3 side = mix3(left, right, ws(-0.55, 0.55, un.x));
  float probe = max(radius - 3.2, 0.0);
  float col = clamp(round(un.x * probe / pitch + off), 0.0, float(cols - 1));
  float row = clamp(round(un.y * probe / pitch + off), 0.0, float(cols - 1));
  WispOrbCell cell = cells[uint(row) * cols + uint(col)];
  float power = clamp(cell.geo.z / 0.96, 0.0, 1.0);
  float3 wave = mix3(side, cell.colour.rgb, 0.30 + 0.45 * power);

  float along = -(0.55 * un.x + 0.83 * un.y);
  float key = ws(-0.2, 1.0, along);
  key *= key;
  float bounce = 0.38 * ws(0.35, 1.0, -along);
  float inside = coverage(dist, aa);
  if (inside > 0.0) {
    float depth = clamp(-dist / 2.6, 0.0, 1.0);
    float fres = (1.0 - depth) * (1.0 - depth);
    float a = fres * (0.06 + 0.26 * power + 0.10 * key + 0.08 * bounce);
    composite(res, mix3(wave, float3(1.0), 0.16 + 0.22 * key), min(a, 0.92) * inside * live);
  }
  float hair = coverage(abs(dist) - 0.45, aa);
  if (hair > 0.0) {
    float a = 0.08 + 0.42 * key + 0.20 * bounce + 0.10 * power;
    composite(res, mix3(wave, float3(1.0), 0.25 + 0.60 * key), a * hair * live);
  }
}

fragment float4 wispOrbFragment(float4 position [[position]],
                                constant WispOrbUniforms &u [[buffer(0)]],
                                const device WispOrbCell *cells [[buffer(1)]]) {
  float ppp = u.view.z, aa = u.view.w;
  float2 pt = (position.xy - u.view.xy) / ppp;
  float radius = u.grid.z, pitch = u.grid.y;
  uint cols = uint(u.grid.x);
  float off = (float(cols) - 1.0) * 0.5;

  float orbOuter = radius + WISP_BLEED;
  float shadowOuter = radius + WISP_BLEED - 0.2;
  float shadowInner = max(radius - 14.4, 0.0);
  float r2 = dot(pt, pt);
  float shDy = pt.y - u.glow.w;
  float shR2 = pt.x * pt.x + shDy * shDy;
  if (r2 > orbOuter * orbOuter && shR2 > shadowOuter * shadowOuter) return float4(0.0);

  float lensInner = max(radius - 2.6 - aa, 0.0);
  bool deepInside = r2 <= lensInner * lensInner;
  float4 res = float4(0.0);
  if (shR2 < shadowInner * shadowInner) {
    res.a = 0.42;
  } else if (shR2 < shadowOuter * shadowOuter) {
    float shadowD = sqrt(shR2) - radius;
    float edgeFade = ws(WISP_BLEED - 0.2, WISP_BLEED - 4.2, shadowD);
    res.a = 0.42 * (0.5 - 0.5 * fastTanh(shadowD / 4.8)) * edgeFade;
  }
  float rPt = sqrt(r2);
  float dist = deepInside ? -3.0 : rPt - radius;
  float shape = deepInside ? 1.0 : coverage(dist, aa);
  float3 plate = mix3(mix3(float3(15.0, 16.0, 20.0) / 255.0, float3(44.0, 16.0, 18.0) / 255.0, u.mixB.x * 0.65), MUTED_PLATE, u.mixB.y);
  if (shape > 0.0) composite(res, plate, 0.94 * shape);

  if (shape > 0.0) {
    float glowStrength = u.glow.x, glowReach = u.glow.y;
    if (glowStrength > 0.004 && r2 < glowReach * glowReach) {
      float gt = min(rPt / glowReach, 1.0);
      float3 glowMid = mix3(u.tintBase.rgb, u.tintCore.rgb, 0.5);
      composite(res, mix3(glowMid, u.tintBase.rgb, gt), glowStrength * (1.0 - gt) * (1.0 - gt) * shape);
    }
    float reach = u.glow.z;
    float2 f = pt / pitch + off;
    int iLo = max(int(ceil(f.x - reach)), 0), iHi = min(int(floor(f.x + reach)), int(cols) - 1);
    int jLo = max(int(ceil(f.y - reach)), 0), jHi = min(int(floor(f.y + reach)), int(cols) - 1);
    for (int j = jLo; j <= jHi; j++) {
      float dy = pt.y - (float(j) - off) * pitch;
      for (int i = iLo; i <= iHi; i++) {
        WispOrbCell cell = cells[uint(j) * cols + uint(i)];
        float dotR = cell.geo.x, haloR = cell.geo.y, dotA = cell.geo.z, haloA = cell.geo.w;
        if (dotA <= 0.0) continue;
        float dx = pt.x - (float(i) - off) * pitch;
        float maxR = haloR + aa;
        float d2 = dx * dx + dy * dy;
        if (d2 >= maxR * maxR) continue;
        float fromCenter = sqrt(d2);
        if (haloA > 0.0) {
          float hc = coverage(fromCenter - haloR, aa);
          if (hc > 0.0) composite(res, cell.colour.rgb, haloA * shape * hc);
        }
        float dc = coverage(fromCenter - dotR, aa);
        if (dc > 0.0) composite(res, cell.colour.rgb, dotA * shape * dc);
      }
    }
  }

  if (!deepInside && dist <= 0.45 + aa) rimShade(u, cells, res, pt, rPt, dist, aa);
  if (!deepInside && u.mixB.y > 1e-3) {
    float muteCov = coverage(abs(dist) - 0.75, aa);
    if (muteCov > 0.0) composite(res, MUTED_RIM, 0.55 * u.mixB.y * muteCov);
  }

  // A grown orb feathers into the glass around it and fades above its bottom.
  if (u.clipShape.x >= 0.0) {
    float inside = -wispBox(position.xy, u.clipRect, u.clipShape.x);
    res *= ws(0.0, max(u.clipShape.y, 1e-3), inside);
  }
  res *= clamp((u.clipShape.z - position.y) / max(u.clipShape.w, 1e-3), 0.0, 1.0);

  float alpha = clamp(res.a, 0.0, 1.0);
  if (alpha <= 1e-4) return float4(0.0);
  // `ign_dither`, in premultiplied space.
  float2 px = floor(position.xy);
  float n1 = fract(52.982918 * fract(px.x * 0.06711056 + px.y * 0.00583715));
  float n2 = fract(52.982918 * fract((px.x + 17.0) * 0.06711056 + (px.y + 31.0) * 0.00583715));
  float3 rgb = clamp(res.rgb + (n1 - n2) / 255.0 * alpha, 0.0, alpha);
  return float4(rgb, alpha);
}
