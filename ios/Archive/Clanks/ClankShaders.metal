#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

// Clanks: little tin toy robots whose face is a tiny terminal screen.
// Rendered as small 3D objects in a studio: every part has a rounded profile
// (normals from its distance field), glossy enamel or chrome under one key
// light and a soft environment, contact shadows where parts meet, and a
// recessed glass screen whose pixels glow. `px` is the face, row-major from
// the top row.
//   c[0] time  c[1] head  c[2] antenna  c[3] ears  c[4] rivets  c[5] dark
//   c[6] tilt  c[7] offset x  c[8] offset y  c[9] antenna light  c[10] cols  c[11] rows
//   c[12] power (0 off … 1 on: the screen's switch-on)  c[13] silhouette (1 solid black)

// MARK: - Shapes

static float sdBox(float2 p, float2 b, float r) {
  float2 d = abs(p) - b + r;
  return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - r;
}

static float sdHex(float2 p, float r) {
  const float3 k = float3(-0.866025404, 0.5, 0.577350269);
  p = abs(p);
  p -= 2.0 * min(dot(k.xy, p), 0.0) * k.xy;
  p -= float2(clamp(p.x, -k.z * r, k.z * r), r);
  return length(p) * sign(p.y);
}

static float sdSegment(float2 p, float2 a, float2 b, thread float &h) {
  float2 pa = p - a, ba = b - a;
  h = clamp(dot(pa, ba) / dot(ba, ba), 0.0, 1.0);
  return length(pa - ba * h);
}

static float2 rot2(float2 p, float a) {
  return float2(p.x * cos(a) - p.y * sin(a), p.x * sin(a) + p.y * cos(a));
}

static float hash(float2 p) {
  p = fract(p * float2(123.34, 456.21));
  p += dot(p, p + 45.32);
  return fract(p.x * p.y);
}

static float vnoise(float2 p) {
  float2 i = floor(p), f = fract(p);
  float2 u = f * f * (3.0 - 2.0 * f);
  return mix(mix(hash(i), hash(i + float2(1, 0)), u.x), mix(hash(i + float2(0, 1)), hash(i + float2(1, 1)), u.x), u.y);
}

// MARK: - Light

constant float3 keyDir = float3(-0.42, 0.72, 0.55);

static float3 reflectView(float3 n) { return float3(2.0 * n.z * n.x, 2.0 * n.z * n.y, 2.0 * n.z * n.z - 1.0); }

// A studio: dark floor, bright ceiling, one big softbox up and to the left,
// a cooler strip light behind on the right.
static float3 studio(float3 r) {
  float sky = smoothstep(-0.35, 0.85, r.y);
  float3 c = mix(float3(0.07, 0.07, 0.08), float3(0.82, 0.84, 0.88), sky);
  c += pow(max(dot(r, normalize(keyDir)), 0.0), 16.0) * 1.4;
  c += pow(max(dot(r, normalize(float3(0.8, 0.1, -0.2))), 0.0), 10.0) * float3(0.35, 0.45, 0.6);
  return c;
}

// Glossy enamel.
static float3 enamel(float3 base, float3 n, float gloss) {
  float3 l = normalize(keyDir);
  float diffuse = max(dot(n, l), 0.0);
  float wrap = 0.5 + 0.5 * dot(n, l);
  float3 r = reflectView(n);
  float fresnel = 0.04 + 0.96 * pow(1.0 - clamp(n.z, 0.0, 1.0), 5.0);
  float3 c = base * (0.22 + 0.58 * diffuse + 0.26 * wrap);
  c = mix(c, studio(r), fresnel * 0.6 * gloss);
  c += pow(max(dot(r, l), 0.0), 90.0) * 0.7 * gloss;                             // the softbox's sharp glint
  c += pow(max(dot(r, l), 0.0), 12.0) * 0.08 * gloss;                            // and its broad sheen
  float2 side = normalize(n.xy + 1e-5);
  c += pow(1.0 - clamp(n.z, 0.0, 1.0), 2.2) * max(dot(side, normalize(float2(0.85, -0.25))), 0.0) * 0.22 * float3(0.7, 0.82, 1.0);
  return c;
}

// Polished metal, tinted.
static float3 chrome(float3 tint, float3 n) {
  float3 r = reflectView(n);
  float3 c = studio(r) * tint;
  c += pow(max(dot(r, normalize(keyDir)), 0.0), 60.0) * 0.8;
  return c * 0.9 + tint * 0.05;
}

// The normal of a rounded-edge part: flat on top, curving down over a
// quarter circle of radius `bevel` to its edge.
static float3 bevelNormal(float d, float2 grad, float bevel) {
  float u = clamp((d + bevel) / bevel, 0.0, 1.0);
  float2 g = grad / max(length(grad), 1e-5);
  return normalize(float3(g * u, sqrt(max(1.0 - u * u, 0.0)) + 1e-3));
}

static float3 sphereNormal(float2 d, float r) {
  float2 q = d / r;
  return normalize(float3(q, sqrt(max(1.0 - dot(q, q), 0.0)) + 1e-3));
}

// A rod along a → b: round across its width.
static float3 rodNormal(float2 p, float2 a, float2 b, float r) {
  float h;
  float dist = sdSegment(p, a, b, h);
  float2 axis = normalize(b - a);
  float2 across = float2(-axis.y, axis.x);
  float s = clamp(dot(p - (a + (b - a) * h), across) / r, -1.0, 1.0);
  (void)dist;
  return normalize(float3(across * s, sqrt(max(1.0 - s * s, 0.0)) + 1e-3));
}

// "over", also remembering which way the topmost surface faces.
static void overN(thread float3 &col, thread float &alpha, thread float3 &nTop, float3 c, float a, float3 n) {
  col = mix(col, c, a);
  alpha = alpha + a * (1.0 - alpha);
  nTop = normalize(mix(nTop, n, a));
}

static void over(thread float3 &col, thread float &alpha, float3 c, float a) {
  col = mix(col, c, a);
  alpha = alpha + a * (1.0 - alpha);
}

// MARK: - Heads: box, tall, CRT, dome, can

static float headSD(float2 p, int kind) {
  switch (kind) {
  case 1: return sdBox(p, float2(0.76, 0.86), 0.24);
  case 2: { float2 q = p; q.x *= 1.0 - 0.07 * p.y; return sdBox(q, float2(0.98, 0.74), 0.34); }
  case 3: {
    float dome = max(length(p - float2(0.0, -0.1)) - 0.9, -(p.y + 0.12));
    return min(dome, sdBox(p - float2(0.0, -0.44), float2(0.9, 0.34), 0.14));
  }
  case 4: return sdBox(p, float2(0.8, 0.82), 0.12);
  default: return sdBox(p, float2(0.98, 0.74), 0.28);
  }
}

static float headTop(int kind) {
  switch (kind) { case 1: return 0.86; case 3: return 0.8; case 4: return 0.82; default: return 0.74; }
}

static float headBottom(int kind) {
  switch (kind) { case 1: return -0.86; case 3: return -0.78; case 4: return -0.82; default: return -0.74; }
}

static float headHalfWidth(int kind) {
  switch (kind) { case 1: return 0.76; case 3: return 0.9; case 4: return 0.8; default: return 0.98; }
}

static float4 screenRect(int kind) {          // centre, half size
  switch (kind) {
  case 1: return float4(0.0, 0.14, 0.54, 0.42);
  case 2: return float4(0.0, 0.0, 0.74, 0.5);
  case 3: return float4(0.0, -0.14, 0.64, 0.4);
  case 4: return float4(0.0, 0.02, 0.58, 0.46);
  default: return float4(0.0, 0.0, 0.74, 0.48);
  }
}

// MARK: - Clank

[[ stitchable ]] half4 clank(float2 position, half4 color, float2 size, half4 paintIn, half4 screenIn,
                             device const float *c, int cc, device const float *px, int pc) {
  float t = c[0];
  int head = int(c[1]), antenna = int(c[2]), ears = int(c[3]);
  bool rivets = c[4] > 0.5;
  float light = c[9], power = c[12];
  int cols = int(c[10]), rows = int(c[11]);

  float scale = min(size.x, size.y) * 0.5 * 0.6;
  float aa = 0.55 / scale;
  float2 p0 = (position - size * 0.5) / scale;
  p0 = float2(p0.x, -p0.y) + float2(0.0, 0.2);
  // The clank's jolt: a tilt about its chin and a nudge.
  float2 p = rot2(p0 - float2(0.0, -0.8), -c[6]) + float2(0.0, -0.8) - float2(c[7], c[8]);

  float3 paint = float3(paintIn.rgb), glow = float3(screenIn.rgb);
  float3 steel = float3(0.78, 0.8, 0.84);
  float3 col = float3(0);
  float alpha = 0.0;
  float3 nTop = float3(0.0, 0.0, 1.0);   // which way the topmost surface faces, for the backlit silhouette
  float top = headTop(head), hw = headHalfWidth(head), bottom = headBottom(head);
  float dHead = headSD(p, head);
  // Parts behind the head darken where they meet it.
  float behind = mix(0.45, 1.0, smoothstep(0.0, 0.2, dHead));

  // Shadow on the ground.
  float2 sp0 = (p0 - float2(c[7] * 0.6, bottom - 0.1)) / float2(hw * 0.95, 0.13);
  over(col, alpha, float3(0.0), exp(-dot(sp0, sp0) * 1.6) * 0.38);

  // MARK: Antenna, behind the head.
  float halo = 0.0;
  float2 base = float2(0.0, top - 0.02);
  if (antenna == 1) {                                  // light bulb
    float2 b = float2(0.0, top + 0.4);
    float h;
    float stalk = sdSegment(p, base, b, h) - 0.035;
    overN(col, alpha, nTop, chrome(steel, rodNormal(p, base, b, 0.035)) * behind, smoothstep(aa, -aa, stalk), rodNormal(p, base, b, 0.035));
    float2 bc = float2(0.0, top + 0.5);
    float bulb = length(p - bc) - 0.13;
    float3 n = sphereNormal(p - bc, 0.13);
    float3 lit = mix(glow * 0.18 + 0.04, glow * 1.1 + 0.25, light) * (0.75 + 0.35 * n.z);
    lit += pow(max(dot(reflectView(n), normalize(keyDir)), 0.0), 50.0) * 0.8;      // glass glint
    overN(col, alpha, nTop, lit, smoothstep(aa, -aa, bulb), n);
    halo = exp(-max(bulb, 0.0) * 8.0) * light * 0.5;
  } else if (antenna == 2) {                           // coil spring and ball
    for (int i = 0; i < 6; i++) {
      float y = top + 0.03 + float(i) * 0.06;
      float2 e = (p - float2(0.02 * sin(t * 5.0 * light + float(i)), y)) / float2(0.1, 0.03);
      float ring = (abs(length(e) - 1.0) - 0.42) * 0.03;
      float3 n = normalize(float3(e.x * 0.6, e.y * 0.3 + 0.2, 0.8));
      overN(col, alpha, nTop, chrome(steel, n) * behind, smoothstep(aa, -aa, ring), n);
    }
    float2 bc = float2(0.02 * sin(t * 5.0 * light + 6.0), top + 0.46);
    float ball = length(p - bc) - 0.11;
    overN(col, alpha, nTop, enamel(paint, sphereNormal(p - bc, 0.11), 1.0), smoothstep(aa, -aa, ball), sphereNormal(p - bc, 0.11));
  } else if (antenna == 3) {                           // dish
    float2 b = float2(0.06, top + 0.24);
    float h;
    float stalk = sdSegment(p, base, b, h) - 0.035;
    overN(col, alpha, nTop, chrome(steel, rodNormal(p, base, b, 0.035)) * behind, smoothstep(aa, -aa, stalk), rodNormal(p, base, b, 0.035));
    float2 dl = rot2(p - float2(0.12, top + 0.32), -0.5 + 0.08 * sin(t * 0.8));
    float2 de = dl / float2(0.38, 0.2);
    float dish = max(length(de) - 1.0, dl.y / 0.2) * 0.2;
    float3 n = normalize(float3(-de.x * 0.4, 0.35 - de.y * 0.4, 0.8));               // concave
    overN(col, alpha, nTop, enamel(mix(steel, paint, 0.35), n, 1.0), smoothstep(aa, -aa, dish), normalize(float3(de.x * 0.7, de.y * 0.7, 0.5)));
    float rim = (abs(length(de) - 1.0) - 0.06) * 0.2;
    over(col, alpha, chrome(steel, float3(0, 0.6, 0.8)), smoothstep(aa, -aa, max(rim, dl.y / 0.2 * 0.2)));
    float2 rc = float2(0.0, top + 0.52);
    over(col, alpha, glow * (0.3 + 0.9 * light) + 0.1, smoothstep(aa, -aa, length(p - rc) - 0.05));
    halo = exp(-max(length(p - rc) - 0.05, 0.0) * 14.0) * light * 0.3;
  } else if (antenna == 4) {                           // rabbit ears
    for (int i = 0; i < 2; i++) {
      float s = i == 0 ? -1.0 : 1.0;
      float2 a = float2(s * 0.12, top - 0.02);
      float2 tip = float2(s * 0.5 + 0.02 * sin(t * 3.0 + s), top + 0.5);
      float h;
      float rod = sdSegment(p, a, tip, h) - 0.025;
      overN(col, alpha, nTop, chrome(steel, rodNormal(p, a, tip, 0.025)) * behind, smoothstep(aa, -aa, rod), rodNormal(p, a, tip, 0.025));
      float ball = length(p - tip) - 0.065;
      float3 n = sphereNormal(p - tip, 0.065);
      float3 tipColor = i == 0 ? mix(glow * 0.2, glow * 1.2 + 0.2, light) * (0.7 + 0.4 * n.z) : chrome(steel, n);
      overN(col, alpha, nTop, tipColor, smoothstep(aa, -aa, ball), n);
      if (i == 0) halo = max(halo, exp(-max(ball, 0.0) * 14.0) * light * 0.35);
    }
  } else if (antenna == 5) {                           // propeller
    float2 hub = float2(0.0, top + 0.26);
    float stem = sdBox(p - float2(0.0, top + 0.1), float2(0.035, 0.18), 0.03);
    float3 sn = normalize(float3(clamp((p.x) / 0.035, -1.0, 1.0), 0.0, 0.6));
    overN(col, alpha, nTop, chrome(steel, sn) * behind, smoothstep(aa, -aa, stem), sn);
    float speed = 3.0 + 16.0 * light;
    // Fast: a translucent blur disc. Slow: the blades themselves.
    float2 de = (p - hub) / float2(0.52, 0.08);
    float disc = (length(de) - 1.0) * 0.08;
    float blur = smoothstep(6.0, 12.0, speed);
    over(col, alpha, mix(paint, float3(1.0), 0.3), smoothstep(aa, -aa, disc) * 0.35 * blur);
    float spin = cos(t * speed);
    float2 be = (p - hub) / float2(0.52 * max(abs(spin), 0.06), 0.065);
    float blade = (length(be) - 1.0) * 0.065;
    over(col, alpha, enamel(mix(paint, float3(1), 0.25), normalize(float3(0, be.y * 0.5, 1)), 1.0), smoothstep(aa, -aa, blade) * (1.0 - blur * 0.7));
    float cap = length(p - hub) - 0.075;
    overN(col, alpha, nTop, chrome(steel, sphereNormal(p - hub, 0.075)), smoothstep(aa, -aa, cap), sphereNormal(p - hub, 0.075));
  }

  // MARK: Ears, behind the head's edge.
  for (int i = 0; i < 2; i++) {
    float s = i == 0 ? -1.0 : 1.0;
    float2 e = p - float2(s * (hw + 0.07), -0.02);
    if (ears == 1) {                                   // hex bolts
      float nut = sdHex(e, 0.15);
      float g0 = 0.005;
      float2 g = float2(sdHex(e + float2(g0, 0), 0.15) - sdHex(e - float2(g0, 0), 0.15), sdHex(e + float2(0, g0), 0.15) - sdHex(e - float2(0, g0), 0.15));
      overN(col, alpha, nTop, chrome(steel, bevelNormal(nut, g, 0.05)) * behind, smoothstep(aa, -aa, nut), bevelNormal(nut, g, 0.05));
      float hole = length(e) - 0.055;
      over(col, alpha, chrome(steel * 0.5, normalize(float3(-e / 0.055 * 0.7, 0.7))), smoothstep(aa, -aa, hole));
    } else if (ears == 2) {                            // dials with grip
      float knob = length(e) - 0.17;
      float a = atan2(e.y, e.x) - s * t * 2.0 * light;
      float3 n = bevelNormal(knob, e, 0.06);
      float grip = smoothstep(-0.05, -0.01, knob) * (0.5 + 0.5 * cos(a * 18.0));
      float3 k = enamel(mix(paint, float3(1), 0.4), normalize(n + float3(0, 0, 0) - float3(e * grip * 0.6, 0)), 1.0);
      overN(col, alpha, nTop, k * behind, smoothstep(aa, -aa, knob), n);
      float ang = s * 0.6 + s * t * 2.0 * light;
      float h;
      float notch = sdSegment(e, float2(0), float2(cos(ang), sin(ang)) * 0.11, h) - 0.022;
      over(col, alpha, float3(0.08), smoothstep(aa, -aa, notch) * 0.85);
    } else if (ears == 3) {                            // speaker grills
      float2 g = e - float2(s * 0.03, 0.0);
      float box = sdBox(g, float2(0.11, 0.3), 0.09);
      float g0 = 0.005;
      float2 gr = float2(sdBox(g + float2(g0, 0), float2(0.11, 0.3), 0.09) - sdBox(g - float2(g0, 0), float2(0.11, 0.3), 0.09),
                         sdBox(g + float2(0, g0), float2(0.11, 0.3), 0.09) - sdBox(g - float2(0, g0), float2(0.11, 0.3), 0.09));
      float3 face = enamel(paint * 0.75, bevelNormal(box, gr, 0.06), 0.9);
      float slot = abs(fract(g.y * 7.0 + 0.5) - 0.5);
      float inSlot = smoothstep(0.2, 0.12, slot) * step(abs(g.x), 0.06) * step(abs(g.y), 0.22);
      face = mix(face, face * 0.25, inSlot);
      overN(col, alpha, nTop, face * behind, smoothstep(aa, -aa, box), bevelNormal(box, gr, 0.06));
    }
  }

  // MARK: Head: glossy enamel over tin, with a rounded edge and faint brushing.
  {
    float e = 0.006;
    float2 g = float2(headSD(p + float2(e, 0), head) - headSD(p - float2(e, 0), head),
                      headSD(p + float2(0, e), head) - headSD(p - float2(0, e), head));
    float3 n = bevelNormal(dHead, g, head == 4 ? 0.1 : 0.22);
    if (head == 4) n = normalize(float3(clamp(p.x / (hw + 0.05), -0.95, 0.95), n.y, 0.5));  // a can is round across
    float3 tin = paint * (0.96 + (vnoise(float2(p.x * 3.0, p.y * 110.0)) - 0.5) * 0.08);
    float3 face = enamel(tin, n, 1.0);
    if (head == 4) {
      float rim = min(abs(p.y - 0.62), abs(p.y + 0.62)) - 0.03;
      float3 rn = normalize(float3(n.x, (p.y > 0.0 ? p.y - 0.62 : p.y + 0.62) / 0.03 * 0.7, 0.7));
      face = mix(face, enamel(paint * 0.9, rn, 1.0), smoothstep(aa, -aa, rim));
    }
    // Contact shadow under the antenna's collar.
    if (antenna > 0) face *= 1.0 - 0.35 * exp(-pow(length((p - float2(0.0, top - 0.1)) / float2(0.2, 0.08)), 2.0));
    overN(col, alpha, nTop, face, smoothstep(aa, -aa, dHead), n);
  }

  // The antenna's collar, seated on the head.
  if (antenna > 0) {
    float collar = sdBox(p - float2(0.0, top - 0.01), float2(antenna == 4 ? 0.2 : 0.1, 0.045), 0.03);
    float3 n = normalize(float3(clamp(p.x / (antenna == 4 ? 0.2 : 0.1), -0.95, 0.95), 0.25, 0.6));
    overN(col, alpha, nTop, chrome(steel, n), smoothstep(aa, -aa, collar), n);
  }

  // Rivets: little domes with a contact shadow.
  float4 sr = screenRect(head);
  if (rivets) {
    float rx = (sr.z + hw) * 0.5 + 0.05, ry = sr.w + 0.12;
    for (int i = 0; i < 4; i++) {
      float2 at = float2(i % 2 == 0 ? -rx : rx, i < 2 ? sr.y - ry : sr.y + ry);
      if (head == 3 && at.y > sr.y) continue;
      float2 d = p - at;
      float shadow = exp(-dot(d - float2(0.02, -0.025), d - float2(0.02, -0.025)) / 0.004) * 0.45;
      col *= 1.0 - shadow * step(dHead, 0.0);
      float rivet = length(d) - 0.045;
      overN(col, alpha, nTop, chrome(mix(steel, paint, 0.35), sphereNormal(d, 0.045)), smoothstep(aa, -aa, rivet), sphereNormal(d, 0.045));
    }
  }

  // MARK: Screen: a rounded rubber lip, recessed glass, lit pixels.
  float2 sp = p - sr.xy;
  float radius = head == 2 ? 0.26 : 0.17;
  float lipWidth = 0.075;
  float dGlass = sdBox(sp, sr.zw, radius);
  float dLip = sdBox(sp, sr.zw + lipWidth, radius + lipWidth);
  {
    float e = 0.006;
    float2 g = float2(sdBox(sp + float2(e, 0), sr.zw, radius) - sdBox(sp - float2(e, 0), sr.zw, radius),
                      sdBox(sp + float2(0, e), sr.zw, radius) - sdBox(sp - float2(0, e), sr.zw, radius));
    g /= max(length(g), 1e-5);
    // A ridge: facing inward at the glass, outward at its outer edge.
    float u = clamp(dGlass / lipWidth, 0.0, 1.0) * 2.0 - 1.0;
    float3 n = normalize(float3(g * u * 0.85, sqrt(max(1.0 - u * u * 0.72, 0.0))));
    float3 lip = enamel(float3(0.10, 0.10, 0.11), n, 0.8);
    // A soft shadow the lip casts onto the paint, down and to the right.
    float cast = 1.0 - 0.3 * (1.0 - smoothstep(0.0, 0.07, sdBox(sp - float2(0.025, -0.035), sr.zw + lipWidth, radius + lipWidth)));
    if (dLip > 0.0 && dHead < 0.0) col *= cast;
    overN(col, alpha, nTop, lip, smoothstep(aa, -aa, dLip), n);
  }

  float inGlass = smoothstep(aa, -aa, dGlass);
  float2 inner = sr.zw - float2(0.08, 0.07);
  float2 cell = inner * 2.0 / float2(cols, rows);
  float2 uv = float2((sp.x + inner.x) / cell.x, (inner.y - sp.y) / cell.y);
  float2 ij = floor(uv);
  float aspect = cell.x / cell.y;
  float lit = 0.0, bloom = 0.0;
  for (int dy = -1; dy <= 1; dy++) {
    for (int dx = -1; dx <= 1; dx++) {
      int2 k = int2(ij) + int2(dx, dy);
      if (k.x < 0 || k.y < 0 || k.x >= cols || k.y >= rows) continue;
      float v = px[k.y * cols + k.x];
      if (v <= 0.0) continue;
      float2 f = uv - (float2(k) + 0.5);
      if (dx == 0 && dy == 0) {
        float sq = sdBox(f * float2(aspect, 1.0), float2(0.37 * aspect, 0.37), 0.14);
        lit = max(lit, smoothstep(0.07, -0.07, sq) * v);
      }
      bloom += exp(-dot(f * float2(aspect, 1.0), f * float2(aspect, 1.0)) * 1.8) * v;
    }
  }
  bool inside = uv.x >= 0 && uv.y >= 0 && uv.x < cols && uv.y < rows;
  float2 f0 = fract(uv) - 0.5;
  float unlit = inside ? smoothstep(0.07, -0.07, sdBox(f0 * float2(aspect, 1.0), float2(0.37 * aspect, 0.37), 0.14)) : 0.0;

  // Power: the screen switches on from a bright line, like a CRT.
  float band = smoothstep(0.0, 0.5, power);
  float lineIn = 1.0 - smoothstep(0.0, max(sr.w * band, 0.012), abs(sp.y));
  float lineWide = smoothstep(sr.z * smoothstep(0.0, 0.25, power) + 0.01, 0.0, abs(sp.x));
  float on = power >= 1.0 ? 1.0 : lineIn * lineWide;
  float flash = power < 1.0 ? (1.0 - smoothstep(0.3, 0.9, power)) * lineIn * lineWide : 0.0;

  float3 screen = float3(0.012, 0.014, 0.016) + glow * 0.025;
  screen = mix(screen, glow * 0.10 + 0.02, unlit * 0.55 * on);
  screen = mix(screen, glow * 1.05 + 0.22 * (1.0 - lit * 0.5), lit * on);
  screen += glow * bloom * 0.16 * on;
  screen += (glow * 0.6 + 0.6) * flash;
  screen *= 0.94 + 0.06 * sin(position.y * 2.3);                                  // scanlines
  // Recessed: the lip shades the glass's top-left edge.
  float shade = smoothstep(-0.09, 0.0, sdBox(sp + float2(-0.035, 0.05), sr.zw, radius));
  screen *= 1.0 - shade * 0.55;
  // Curved glass: the studio reflected faintly, brighter at the top, plus a glint.
  float3 gn = normalize(float3(sp / (sr.zw * 3.2), 1.0));
  screen += studio(reflectView(gn)) * 0.05;
  screen += smoothstep(0.09, 0.0, abs(sp.x + sp.y * 0.9 + sr.z * 0.5)) * 0.06 * smoothstep(-0.2, 0.3, sp.y);
  overN(col, alpha, nTop, screen, inGlass, float3(0.0, 0.0, 1.0));

  // The screen's light spills onto the lip; a lit bulb's halo onto everything.
  float spill = (1.0 - inGlass) * smoothstep(lipWidth, 0.0, dGlass) * step(dLip, 0.0) * 0.12 * on;
  col += glow * spill;
  // "Who's that Clank?": everything but the ground shadow goes solid black.
  float silhouette = cc > 13 ? c[13] : 0.0;
  // Backlit, as if lit only from behind and above: the form barely shows,
  // and every rounded edge (head, ears, rods, bulbs, dish) catches a rim of
  // light, brighter where it faces up toward the lamp.
  float facing = 1.0 - clamp(nTop.z, 0.0, 1.0);
  // Only edges turning away from the viewer catch it; flat faces stay dark.
  float rim = smoothstep(0.35, 0.95, facing) * (0.25 + 0.75 * smoothstep(-0.5, 0.8, nTop.y));
  float3 shadowed = col * 0.05 + float3(0.006, 0.007, 0.010);
  float3 backlit = shadowed + float3(0.66, 0.77, 1.0) * rim * 1.3;
  col = mix(col, backlit, silhouette);
  halo *= 1.0 - silhouette;
  col += glow * halo;
  alpha = max(alpha, clamp(halo, 0.0, 1.0));
  return half4(half3(col * alpha), half(alpha));
}

// MARK: - Who's that Clank?

// The reveal's stage: a dark room with one soft spotlight from above aimed
// at the clank, haze drifting through the beam, dust catching the light,
// and a pool of light on the floor where the beam lands. `light` (0…1)
// carries the lamp from a dim cool wash to full warm light; `power` (0…1)
// lets the clank's screen tint the haze around it in `glow`.
[[ stitchable ]] half4 clankStage(float2 position, half4 color, float2 size, float2 center, float floorY,
                                  float time, float light, half4 glowIn, float power) {
  float scale = min(size.x, size.y);
  float2 uv = position / size;
  float3 glow = float3(glowIn.rgb);
  float3 lamp = mix(float3(0.55, 0.66, 1.0), float3(1.0, 0.91, 0.80), light);
  float strength = mix(0.7, 1.0, light);

  // The beam: a cone from above the screen, widening toward the floor, where it ends.
  float2 source = float2(center.x, -0.2 * size.y);
  float2 axis = normalize(float2(center.x, floorY) - source);
  float2 toP = position - source;
  float along = dot(toP, axis);
  float across = abs(toP.x * axis.y - toP.y * axis.x);
  float width = along * 0.24 + 16.0;
  float cone = smoothstep(width, width * 0.25, across) * step(0.0, along);
  float below = smoothstep(floorY - 6.0, floorY + 30.0, position.y);
  float beamMask = cone * (1.0 - below);

  // Haze drifting through it.
  float2 q = position / scale;
  float haze = 0.5 + 0.5 * vnoise(float2(q.x * 3.0 + time * 0.04, q.y * 2.2 - time * 0.07));
  haze *= 0.65 + 0.35 * vnoise(float2(q.x * 9.0 - time * 0.09, q.y * 7.0 + time * 0.03));
  float beam = beamMask * haze * (0.20 + 0.10 * light) * strength;
  beam *= mix(1.15, 0.75, clamp(along / size.y, 0.0, 1.0));

  float3 col = float3(0.010, 0.011, 0.015) + lamp * beam;

  // The floor: a pool of light where the beam lands, and a faint sheen beyond it.
  float2 fp = (position - float2(center.x, floorY)) / float2(scale * 0.36, scale * 0.055);
  col += lamp * exp(-dot(fp, fp) * 1.1) * 0.34 * strength;
  col += lamp * below * 0.018 * exp(-(position.y - floorY) / (scale * 0.4)) * strength;

  // The clank's screen, once on, tints the haze around it.
  float2 gp = (position - center) / scale;
  col += glow * exp(-dot(gp, gp) * 6.5) * 0.16 * power * (0.55 + 0.45 * haze);

  // Dust, only where the light catches it.
  float motes = 0.0;
  for (int i = 0; i < 42; i++) {
    float h1 = hash(float2(float(i), 2.1)), h2 = hash(float2(float(i), 5.3)), h3 = hash(float2(float(i), 9.7));
    float2 m = float2(center.x + (h1 - 0.5) * scale * 0.8 + sin(time * 0.4 + h3 * 6.0) * 6.0,
                      fract(h2 - time * (0.006 + 0.012 * h3)) * floorY);
    float d2 = dot(position - m, position - m);
    float twinkle = 0.45 + 0.55 * sin(time * (0.8 + h3 * 1.6) + h1 * 10.0);
    motes += exp(-d2 / (2.5 + h3 * 5.0)) * max(twinkle, 0.0);
  }
  col += lamp * motes * beamMask * 0.55 * strength;

  col *= 1.0 - 0.55 * pow(clamp(length((uv - float2(0.5, 0.45)) * float2(1.0, 0.8)) * 1.35, 0.0, 1.0), 2.0);
  col += (hash(position * 0.37 + fract(time) * 91.0) - 0.5) * 0.018;
  return half4(half3(max(col, 0.0)), 1.0);
}
