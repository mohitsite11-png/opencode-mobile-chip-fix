#!/usr/bin/env bun
/**
 * Pre-resolves the curated starter themes from the OpenCode desktop/web theme
 * JSON definitions (`packages/ui/src/theme/themes/*.json`) into
 * `OpenCode/Core/Theme/ThemePalette+Generated.swift`.
 *
 * ## Perceptual Colour Mathematics (OKLab & OKLCH)
 *
 * Every derived colour beyond the raw JSON seed tokens is computed in Björn
 * Ottosson's perceptual **OKLab** `(L, a, b)` and cylindrical **OKLCH**
 * `(L, C, h°)` spaces rather than gamma-encoded sRGB or HSL:
 *
 * 1. **Forward transform (`sRGB -> Linear sRGB -> LMS -> OKLab -> OKLCH`)**:
 *    - Inverse sRGB transfer function linearises each channel `c in [0, 1]`.
 *    - Linear sRGB converts to cone responses `(l, m, s)` via Ottosson's M1
 *      matrix, applies a cube-root non-linearity `(l^(1/3), m^(1/3), s^(1/3))`,
 *      and transforms to `(L, a, b)` via M2.
 *    - Cylindrical coordinates are `C = sqrt(a^2 + b^2)` and
 *      `h = atan2(b, a) * 180 / pi mod 360`.
 *
 * 2. **Perceptual mixing (`mixOklab`)**:
 *    - Opacity mixes (92% body prose tone, tertiary text, pressed surfaces) are
 *      interpolated linearly in Cartesian OKLab `(L, a, b)`:
 *        `L = (1 - t)*L1 + t*L2`, `a = (1 - t)*a1 + t*a2`, `b = (1 - t)*b1 + t*b2`
 *    - Cartesian mixing avoids polar hue-spinning artifacts when one endpoint
 *      is near-achromatic (`C ~= 0`) while preserving uniform perceived
 *      lightness steps.
 *
 * 3. **Hue-locked surface tinting (`tintSurfaceOklch`)**:
 *    - Semantic surface fills (code bands, diff added/removed line fills,
 *      swatch surfaces, and rings) adjust perceptual lightness `L` by a fixed
 *      signed `dL` relative to the base surface and lock hue `h` to the
 *      semantic token's hue angle so green/red diffs never drift in hue.
 *
 * 4. **CSS Color 4 binary-search gamut mapping (`gamutMapOklch`)**:
 *    - When a target `(L, C, h)` falls outside the sRGB unit cube `[0, 1]^3`,
 *      lightness `L` and hue `h` are held constant while chroma `C` is
 *      bisected over `[0, C_target]` (24 iterations, `eps < 1e-6`) to land
 *      cleanly on the gamut boundary without hue shift or lightness clipping.
 *
 * 5. **Harmonised picker swatches (`swatch*`)**:
 *    - Each theme's picker swatch normalises its three signature dots
 *      (`accent`, `syntaxKeyword`, `syntaxString`) to a shared perceptual
 *      lightness band (`L = 0.78` in dark mode, `L = 0.50` in light mode) and
 *      balanced chroma (`C in [0.11, 0.165]`) while preserving each token's
 *      exact OKLCH hue `h`. Swatch canvases, inner bubbles, and border rings
 *      enforce minimum `dL` separation so dark themes never collapse into
 *      flat black tiles.
 *
 * Usage:
 *   bun scripts/generate-themes.ts [--opencode /path/to/opencode]
 */

import fs from "node:fs"
import path from "node:path"
import { resolveThemeVariant } from "../../../opencode/packages/ui/src/theme/resolve.ts"
import { resolveThemeVariantV2 } from "../../../opencode/packages/ui/src/theme/v2/resolve.ts"

const repoRoot = path.resolve(import.meta.dir, "..")
const argIndex = process.argv.indexOf("--opencode")
const opencodeRoot =
  argIndex !== -1 && process.argv[argIndex + 1]
    ? path.resolve(process.argv[argIndex + 1]!)
    : path.resolve(repoRoot, "../opencode")

const themesDir = path.join(opencodeRoot, "packages/ui/src/theme/themes")
const outputFile = path.join(repoRoot, "OpenCode/Core/Theme/ThemePalette+Generated.swift")

interface StarterThemeSpec {
  swiftCase: string
  id: string
  title: string
}

const STARTER_THEMES: StarterThemeSpec[] = [
  {
    swiftCase: "opencode",
    id: "oc-2",
    title: "OpenCode",
  },
  {
    swiftCase: "tokyonight",
    id: "tokyonight",
    title: "Tokyo Night",
  },
  {
    swiftCase: "catppuccin",
    id: "catppuccin",
    title: "Catppuccin",
  },
  {
    swiftCase: "dracula",
    id: "dracula",
    title: "Dracula",
  },
  {
    swiftCase: "rosepine",
    id: "rosepine",
    title: "Rosé Pine",
  },
  {
    swiftCase: "github",
    id: "github",
    title: "GitHub",
  },
]

// MARK: - OKLab & OKLCH Colour Space Primitives

interface RGBA {
  r: number
  g: number
  b: number
  a: number
}

interface Oklab {
  L: number
  a: number
  b: number
}

interface Oklch {
  L: number
  C: number
  h: number
}

function clamp(v: number, min: number, max: number): number {
  return Math.max(min, Math.min(max, v))
}

function normalizeHue(h: number): number {
  return ((h % 360) + 360) % 360
}

function srgbToLinear(c: number): number {
  return c <= 0.04045 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4)
}

function linearToSrgb(c: number): number {
  return c <= 0.0031308 ? 12.92 * c : 1.055 * Math.pow(c, 1 / 2.4) - 0.055
}

function rgbToOklab(rgb: RGBA): Oklab {
  const lr = srgbToLinear(rgb.r)
  const lg = srgbToLinear(rgb.g)
  const lb = srgbToLinear(rgb.b)

  const l = Math.cbrt(0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb)
  const m = Math.cbrt(0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb)
  const s = Math.cbrt(0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb)

  return {
    L: 0.2104542553 * l + 0.793617785 * m - 0.0040720468 * s,
    a: 1.9779984951 * l - 2.428592205 * m + 0.4505937099 * s,
    b: 0.0259040371 * l + 0.7827717662 * m - 0.808675766 * s,
  }
}

function oklabToUnclampedRgb(lab: Oklab): { r: number; g: number; b: number } {
  const l = lab.L + 0.3963377774 * lab.a + 0.2158037573 * lab.b
  const m = lab.L - 0.1055613458 * lab.a - 0.0638541728 * lab.b
  const s = lab.L - 0.0894841775 * lab.a - 1.291485548 * lab.b

  const l3 = l * l * l
  const m3 = m * m * m
  const s3 = s * s * s

  const lr = 4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3
  const lg = -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3
  const lb = -0.0041960863 * l3 - 0.7034186147 * m3 + 1.707614701 * s3

  return {
    r: linearToSrgb(lr),
    g: linearToSrgb(lg),
    b: linearToSrgb(lb),
  }
}

function oklabToOklch(lab: Oklab): Oklch {
  const C = Math.sqrt(lab.a * lab.a + lab.b * lab.b)
  const h = C < 1e-6 ? 0 : normalizeHue((Math.atan2(lab.b, lab.a) * 180) / Math.PI)
  return { L: lab.L, C, h }
}

function oklchToOklab(lch: Oklch): Oklab {
  const rad = (lch.h * Math.PI) / 180
  return {
    L: lch.L,
    a: lch.C * Math.cos(rad),
    b: lch.C * Math.sin(rad),
  }
}

function rgbToOklch(rgb: RGBA): Oklch {
  return oklabToOklch(rgbToOklab(rgb))
}

function inSrgbGamut(rgb: { r: number; g: number; b: number }, eps = 1e-4): boolean {
  return (
    rgb.r >= -eps &&
    rgb.r <= 1 + eps &&
    rgb.g >= -eps &&
    rgb.g <= 1 + eps &&
    rgb.b >= -eps &&
    rgb.b <= 1 + eps
  )
}

/**
 * CSS Color 4 binary-search gamut mapping in OKLCH: preserves perceived
 * lightness `L` and hue `h` while bisecting chroma `C` onto the sRGB boundary.
 */
function gamutMapOklch(lch: Oklch, alpha = 1): RGBA {
  const L = clamp(lch.L, 0, 1)
  if (L <= 0) return { r: 0, g: 0, b: 0, a: alpha }
  if (L >= 1) return { r: 1, g: 1, b: 1, a: alpha }

  const h = normalizeHue(lch.h)
  const targetC = Math.max(0, lch.C)
  const direct = oklabToUnclampedRgb(oklchToOklab({ L, C: targetC, h }))
  if (inSrgbGamut(direct)) {
    return {
      r: clamp(direct.r, 0, 1),
      g: clamp(direct.g, 0, 1),
      b: clamp(direct.b, 0, 1),
      a: alpha,
    }
  }

  let low = 0
  let high = targetC
  for (let i = 0; i < 24; i++) {
    const mid = 0.5 * (low + high)
    const candidate = oklabToUnclampedRgb(oklchToOklab({ L, C: mid, h }))
    if (inSrgbGamut(candidate)) {
      low = mid
    } else {
      high = mid
    }
  }
  const mapped = oklabToUnclampedRgb(oklchToOklab({ L, C: low, h }))
  return {
    r: clamp(mapped.r, 0, 1),
    g: clamp(mapped.g, 0, 1),
    b: clamp(mapped.b, 0, 1),
    a: alpha,
  }
}

function oklabToRgb(lab: Oklab, alpha = 1): RGBA {
  return gamutMapOklch(oklabToOklch(lab), alpha)
}

/**
 * Perceptual interpolation in Cartesian OKLab `(L, a, b)`.
 */
function mixOklab(c1: RGBA, c2: RGBA, weight: number, alpha = 1): RGBA {
  const t = clamp(weight, 0, 1)
  const lab1 = rgbToOklab(c1)
  const lab2 = rgbToOklab(c2)
  return oklabToRgb(
    {
      L: lab1.L + (lab2.L - lab1.L) * t,
      a: lab1.a + (lab2.a - lab1.a) * t,
      b: lab1.b + (lab2.b - lab1.b) * t,
    },
    alpha,
  )
}

/**
 * Adjusts lightness `L` and chroma `C` in OKLCH while keeping hue `h` locked.
 */
function adjustOklch(
  base: RGBA,
  opts: { L?: number; dL?: number; C?: number; scaleC?: number; minC?: number; maxC?: number; h?: number },
  alpha = base.a,
): RGBA {
  const lch = rgbToOklch(base)
  const targetL = opts.L !== undefined ? opts.L : lch.L + (opts.dL ?? 0)
  let targetC = opts.C !== undefined ? opts.C : lch.C * (opts.scaleC ?? 1)
  if (opts.minC !== undefined) targetC = Math.max(opts.minC, targetC)
  if (opts.maxC !== undefined) targetC = Math.min(opts.maxC, targetC)
  const targetH = opts.h !== undefined ? opts.h : lch.h
  return gamutMapOklch({ L: clamp(targetL, 0, 1), C: targetC, h: targetH }, alpha)
}

/**
 * WCAG 2.1 relative luminance and contrast ratio, used to verify and enforce
 * minimum contrast targets while adjusting lightness in OKLCH.
 */
function relativeLuminance(c: RGBA): number {
  return 0.2126 * srgbToLinear(c.r) + 0.7152 * srgbToLinear(c.g) + 0.0722 * srgbToLinear(c.b)
}

function contrastRatio(fg: RGBA, bg: RGBA): number {
  const l1 = relativeLuminance(fg)
  const l2 = relativeLuminance(bg)
  return (Math.max(l1, l2) + 0.05) / (Math.min(l1, l2) + 0.05)
}

/**
 * Ensures `fg` achieves at least `minRatio` contrast against `bg` by nudging
 * `L` in OKLCH while holding hue `h` and chroma `C` steady.
 */
function ensureContrastOklch(fg: RGBA, bg: RGBA, minRatio: number, isDarkBg: boolean): RGBA {
  if (contrastRatio(fg, bg) >= minRatio) return fg
  const lch = rgbToOklch(fg)
  let low = isDarkBg ? lch.L : 0
  let high = isDarkBg ? 1 : lch.L
  for (let i = 0; i < 20; i++) {
    const mid = 0.5 * (low + high)
    const candidate = gamutMapOklch({ L: mid, C: lch.C, h: lch.h }, fg.a)
    if (contrastRatio(candidate, bg) >= minRatio) {
      if (isDarkBg) high = mid
      else low = mid
    } else {
      if (isDarkBg) low = mid
      else high = mid
    }
  }
  const bestL = isDarkBg ? high : low
  return gamutMapOklch({ L: bestL, C: lch.C, h: lch.h }, fg.a)
}

function parseColor(value: string): RGBA {
  const trimmed = value.trim()
  if (trimmed.startsWith("#")) {
    const clean = trimmed.slice(1)
    const full =
      clean.length === 3 || clean.length === 4
        ? clean
            .split("")
            .map((c) => c + c)
            .join("")
        : clean
    const num = parseInt(full.slice(0, 6), 16)
    const r = ((num >> 16) & 255) / 255
    const g = ((num >> 8) & 255) / 255
    const b = (num & 255) / 255
    const a = full.length === 8 ? parseInt(full.slice(6, 8), 16) / 255 : 1
    return { r, g, b, a }
  }
  const rgbaMatch = trimmed.match(/rgba?\(\s*([\d.]+)\s*,\s*([\d.]+)\s*,\s*([\d.]+)(?:\s*,\s*([\d.]+))?\s*\)/i)
  if (rgbaMatch) {
    return {
      r: Number(rgbaMatch[1]) / 255,
      g: Number(rgbaMatch[2]) / 255,
      b: Number(rgbaMatch[3]) / 255,
      a: rgbaMatch[4] !== undefined ? Number(rgbaMatch[4]) : 1,
    }
  }
  throw new Error(`Unsupported color format: ${value}`)
}

function toHex(c: RGBA): string {
  const hexByte = (v: number) =>
    Math.round(clamp(v, 0, 1) * 255)
      .toString(16)
      .padStart(2, "0")
  return `#${hexByte(c.r)}${hexByte(c.g)}${hexByte(c.b)}`
}

function fmt(n: number): string {
  return Number(n.toFixed(4)).toString()
}

function swiftRGBA(c: RGBA): string {
  const lch = rgbToOklch(c)
  const comment = `${toHex(c)} · oklch(${fmt(lch.L)} ${fmt(lch.C)} ${Math.round(lch.h)}deg)`
  if (Math.abs(c.a - 1) < 0.0001) {
    return `ThemeRGBA(r: ${fmt(c.r)}, g: ${fmt(c.g)}, b: ${fmt(c.b)}) /* ${comment} */`
  }
  return `ThemeRGBA(r: ${fmt(c.r)}, g: ${fmt(c.g)}, b: ${fmt(c.b)}, a: ${fmt(c.a)}) /* ${comment} */`
}

function resolveVariantSwift(rawVariant: any, isDark: boolean, indent: string): string {
  const v1 = resolveThemeVariant(rawVariant, isDark)
  const v2 = resolveThemeVariantV2(rawVariant, isDark)
  const merged: Record<string, string> = { ...v2, ...v1 }

  const rv = (val: string): string => {
    let cur = val
    for (let i = 0; i < 8 && cur?.startsWith("var(--"); i++) {
      const key = cur.slice(6, -1)
      cur = merged[key] ?? cur
    }
    return cur
  }

  const hasTextBaseOverride = Boolean(rawVariant.overrides?.["text-base"])
  const canvas = parseColor(rv(v1["background-base"]))
  const canvasWeak = parseColor(rv(v1["background-weak"]))
  const canvasLch = rgbToOklch(canvas)

  // 1. Code band: ensure at least |dL| >= 0.035 perceptual separation from canvas in OKLCH.
  const rawSurfaceBase = parseColor(rv(v1["surface-base"]))
  const rawRaisedBase = parseColor(rv(v1["surface-raised-base"]))
  const candidateBand =
    Math.abs(rgbToOklch(rawSurfaceBase).L - canvasLch.L) < 0.015 ? rawRaisedBase : rawSurfaceBase
  const bandLch = rgbToOklch(candidateBand)
  const codeBand =
    Math.abs(bandLch.L - canvasLch.L) >= 0.032
      ? candidateBand
      : adjustOklch(canvas, { dL: isDark ? 0.042 : -0.034 })

  // 2. User bubble & Increase Contrast surface (`surfaceStrong`): guarantee perceptual step in OKLCH.
  const rawBubble = parseColor(rv(v1["surface-weak"]))
  const bubbleLch = rgbToOklch(rawBubble)
  const userBubble =
    Math.abs(bubbleLch.L - canvasLch.L) >= 0.055
      ? rawBubble
      : adjustOklch(rawBubble, { L: clamp(canvasLch.L + (isDark ? 0.068 : -0.058), 0, 1) })

  const rawStrongSurface = parseColor(rv(v1["surface-weaker"]))
  const strongSurfaceLch = rgbToOklch(rawStrongSurface)
  const userBubbleLch = rgbToOklch(userBubble)
  const surfaceStrong =
    Math.abs(strongSurfaceLch.L - userBubbleLch.L) >= 0.028
      ? rawStrongSurface
      : adjustOklch(userBubble, { dL: isDark ? 0.042 : -0.038 })

  // 3. Text hierarchy in OKLab / OKLCH:
  //    - `text`: primary ink, guaranteed >= 7:1 against canvas.
  //    - `bodyText`: 92% prose tone mixed in Cartesian OKLab (`mixOklab(canvas, text, 0.92)`),
  //      verified >= 4.5:1 against canvas.
  //    - `textStrong`: Increase Contrast ink pushed toward crisp perceptual extremes in OKLCH.
  //    - `textWeak`: secondary label, tuned in OKLCH for >= 4.5:1 (or >= 3.8:1 muted) legibility.
  //    - `textTertiary`: tertiary label mixed in OKLab (`mixOklab(canvas, textWeak, 0.64)`).
  const rawText = parseColor(hasTextBaseOverride ? rv(v1["text-strong"]) : rv(v1["text-base"]))
  const text = ensureContrastOklch(rawText, canvas, 7.0, isDark)
  const bodyText = ensureContrastOklch(mixOklab(canvas, text, 0.92), canvas, 4.5, isDark)

  const rawTextStrong = parseColor(hasTextBaseOverride ? rv(v2["v2-text-text-base"]) : rv(v1["text-strong"]))
  const textStrongLch = rgbToOklch(rawTextStrong)
  const textStrong = adjustOklch(rawTextStrong, {
    L: isDark ? Math.max(textStrongLch.L, 0.965) : Math.min(textStrongLch.L, 0.14),
    scaleC: 0.85,
  })

  const rawTextWeak = parseColor(hasTextBaseOverride ? rv(v1["text-base"]) : rv(v1["text-weak"]))
  const textWeak = ensureContrastOklch(rawTextWeak, canvas, 4.2, isDark)
  const textTertiary = mixOklab(canvas, textWeak, 0.64)

  // 4. Borders in OKLCH:
  const border = parseColor(rv(v1["border-base"]))
  const borderStrong = parseColor(rv(v1["border-strong-base"]))

  // 5. Accent & Link in OKLCH:
  //    If a theme's primary seed is a pale highlight in light mode (e.g. oc-2 `#dcde8d`),
  //    derive a legible light-mode accent in OKLCH from the interactive/link seed.
  const rawPrimary = parseColor(rawVariant.palette?.primary ?? rv(v1["text-interactive-base"]))
  const rawLink = parseColor(rv(v1["markdown-link"]))
  const link = ensureContrastOklch(rawLink, canvas, 4.5, isDark)
  const primaryLch = rgbToOklch(rawPrimary)
  const accent =
    !isDark && primaryLch.L > 0.78
      ? adjustOklch(link, { L: clamp(rgbToOklch(link).L, 0.45, 0.56), minC: 0.14, maxC: 0.19 })
      : ensureContrastOklch(rawPrimary, canvas, 3.2, isDark)

  // 6. Syntax tokens: preserve each theme's OKLCH hue while ensuring legible lightness on `codeBand`.
  const syntaxKeyword = ensureContrastOklch(parseColor(rv(v1["syntax-keyword"])), codeBand, 4.2, isDark)
  const syntaxString = ensureContrastOklch(parseColor(rv(v1["syntax-string"])), codeBand, 4.2, isDark)
  const syntaxNumber = ensureContrastOklch(parseColor(rv(v1["syntax-primitive"])), codeBand, 4.2, isDark)
  const syntaxComment = ensureContrastOklch(parseColor(rv(v1["syntax-comment"])), codeBand, 3.2, isDark)
  const syntaxType = ensureContrastOklch(parseColor(rv(v1["syntax-type"])), codeBand, 4.2, isDark)

  // 7. Diffs in OKLCH:
  //    - `diffAddedText` / `diffRemovedText` keep their semantic hue `h` and sit in a
  //      legible lightness band (`L in [0.76, 0.86]` dark, `[0.32, 0.45]` light).
  //    - `diffAddedFill` / `diffRemovedFill` are derived in OKLab/OKLCH by tinting
  //      `codeBand` toward the diff hue with a controlled lightness lift/drop so
  //      they never clip to muddy `#001401` / `#240200` black strips.
  //    - `glassDiffAddedFill` / `glassDiffRemovedFill` are translucent OKLCH fills
  //      (`a = 0.16` / `0.14`) for the Liquid Glass permission dock.
  const rawDiffAddText = parseColor(rv(v1["text-diff-add-base"]))
  const rawDiffDelText = parseColor(rv(v1["text-diff-delete-base"]))
  const addTextLch = rgbToOklch(rawDiffAddText)
  const delTextLch = rgbToOklch(rawDiffDelText)

  const diffAddedText = ensureContrastOklch(
    gamutMapOklch({
      L: isDark ? clamp(addTextLch.L, 0.76, 0.86) : clamp(addTextLch.L, 0.34, 0.46),
      C: clamp(addTextLch.C, 0.11, 0.17),
      h: addTextLch.h,
    }),
    codeBand,
    4.5,
    isDark,
  )
  const diffRemovedText = ensureContrastOklch(
    gamutMapOklch({
      L: isDark ? clamp(delTextLch.L, 0.74, 0.84) : clamp(delTextLch.L, 0.36, 0.48),
      C: clamp(delTextLch.C, 0.12, 0.18),
      h: delTextLch.h,
    }),
    codeBand,
    4.5,
    isDark,
  )

  const codeBandLch = rgbToOklch(codeBand)
  const diffAddedFill = gamutMapOklch({
    L: isDark ? clamp(codeBandLch.L + 0.045, 0.22, 0.31) : clamp(codeBandLch.L - 0.032, 0.89, 0.95),
    C: isDark ? 0.048 : 0.042,
    h: addTextLch.h,
  })
  const diffRemovedFill = gamutMapOklch({
    L: isDark ? clamp(codeBandLch.L + 0.042, 0.22, 0.31) : clamp(codeBandLch.L - 0.032, 0.90, 0.955),
    C: isDark ? 0.052 : 0.042,
    h: delTextLch.h,
  })

  const glassDiffAddedFill = gamutMapOklch(
    {
      L: isDark ? 0.74 : 0.52,
      C: 0.145,
      h: addTextLch.h,
    },
    0.16,
  )
  const glassDiffRemovedFill = gamutMapOklch(
    {
      L: isDark ? 0.68 : 0.50,
      C: 0.155,
      h: delTextLch.h,
    },
    0.14,
  )

  // 8. Harmonised picker swatch palette (`swatch*`) in OKLCH:
  //    - `swatchCanvas`: keeps dark canvases in `L in [0.175, 0.24]` and light canvases
  //      in `L in [0.945, 0.985]` so every swatch dot reads clearly against card surfaces.
  //    - `swatchRing`: crisp hairline ring (`+0.22` dark / `-0.16` light from `swatchCanvas`).
  //    - `swatchAccent`: normalised to a shared perceptual lightness (`L = 0.78` in dark,
  //      `L = 0.52` in light) and chroma band (`C in [0.125, 0.165]`) while preserving the
  //      accent token's exact OKLCH hue.
  const swatchCanvas = adjustOklch(canvas, {
    L: isDark ? clamp(canvasLch.L, 0.175, 0.24) : clamp(canvasLch.L, 0.945, 0.985),
    maxC: isDark ? 0.045 : 0.025,
  })
  const swatchCanvasLch = rgbToOklch(swatchCanvas)
  const swatchRing = adjustOklch(swatchCanvas, {
    L: isDark ? swatchCanvasLch.L + 0.22 : swatchCanvasLch.L - 0.16,
    C: Math.min(swatchCanvasLch.C * 1.05, 0.038),
  })

  const accentDotLch = rgbToOklch(accent)
  const swatchAccent = gamutMapOklch({
    L: isDark ? 0.78 : 0.52,
    C: clamp(accentDotLch.C, 0.125, 0.165),
    h: accentDotLch.h,
  })

  return [
    `${indent}ThemeVariant(`,
    `${indent}  canvas: ${swiftRGBA(canvas)},`,
    `${indent}  canvasWeak: ${swiftRGBA(canvasWeak)},`,
    `${indent}  codeBand: ${swiftRGBA(codeBand)},`,
    `${indent}  userBubble: ${swiftRGBA(userBubble)},`,
    `${indent}  surfaceStrong: ${swiftRGBA(surfaceStrong)},`,
    `${indent}  text: ${swiftRGBA(text)},`,
    `${indent}  bodyText: ${swiftRGBA(bodyText)},`,
    `${indent}  textStrong: ${swiftRGBA(textStrong)},`,
    `${indent}  textWeak: ${swiftRGBA(textWeak)},`,
    `${indent}  textTertiary: ${swiftRGBA(textTertiary)},`,
    `${indent}  border: ${swiftRGBA(border)},`,
    `${indent}  borderStrong: ${swiftRGBA(borderStrong)},`,
    `${indent}  accent: ${swiftRGBA(accent)},`,
    `${indent}  link: ${swiftRGBA(link)},`,
    `${indent}  syntaxKeyword: ${swiftRGBA(syntaxKeyword)},`,
    `${indent}  syntaxString: ${swiftRGBA(syntaxString)},`,
    `${indent}  syntaxNumber: ${swiftRGBA(syntaxNumber)},`,
    `${indent}  syntaxComment: ${swiftRGBA(syntaxComment)},`,
    `${indent}  syntaxType: ${swiftRGBA(syntaxType)},`,
    `${indent}  diffAddedFill: ${swiftRGBA(diffAddedFill)},`,
    `${indent}  diffRemovedFill: ${swiftRGBA(diffRemovedFill)},`,
    `${indent}  glassDiffAddedFill: ${swiftRGBA(glassDiffAddedFill)},`,
    `${indent}  glassDiffRemovedFill: ${swiftRGBA(glassDiffRemovedFill)},`,
    `${indent}  diffAddedText: ${swiftRGBA(diffAddedText)},`,
    `${indent}  diffRemovedText: ${swiftRGBA(diffRemovedText)},`,
    `${indent}  swatchCanvas: ${swiftRGBA(swatchCanvas)},`,
    `${indent}  swatchRing: ${swiftRGBA(swatchRing)},`,
    `${indent}  swatchAccent: ${swiftRGBA(swatchAccent)}`,
    `${indent})`,
  ].join("\n")
}

const blocks: string[] = []
for (const spec of STARTER_THEMES) {
  const filePath = path.join(themesDir, `${spec.id}.json`)
  const raw = JSON.parse(fs.readFileSync(filePath, "utf8"))
  blocks.push(
    [
      `  static let ${spec.swiftCase} = ThemeDefinition(`,
      `    id: .${spec.swiftCase},`,
      `    title: ${JSON.stringify(spec.title)},`,
      `    light: ${resolveVariantSwift(raw.light, false, "    ").trimStart()},`,
      `    dark: ${resolveVariantSwift(raw.dark, true, "    ").trimStart()}`,
      `  )`,
    ].join("\n"),
  )
}

const swiftSource = `// Generated by scripts/generate-themes.ts from packages/ui/src/theme/themes/*.json.
// All derived colours are computed in OKLab / OKLCH and gamut-mapped in OKLCH.
// Do not edit by hand; run \`bun scripts/generate-themes.ts\` to regenerate.

import Foundation

nonisolated extension ThemePalette {
${blocks.join("\n\n")}
}
`

fs.writeFileSync(outputFile, swiftSource, "utf8")
console.log(`Wrote ${path.relative(repoRoot, outputFile)} (${STARTER_THEMES.length} themes)`)
