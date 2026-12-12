# Native UI reference

Durable implementation rules live in [AGENTS.md](../AGENTS.md). Keep
`ComposableArchitecture2Deprecations` enabled (`ComposableArchitecture2DeprecationOverloads`
is not used); prefer projected presentation scopes, current observation, and async effects
with injected clocks/cancellation (`Effect`, not blanket `EffectOf`).

## Liquid Glass

- **Bound every corner.** Prefer `.capsule` / `.circle` for pills and round
  controls. A rounded rectangle's radius must be at most half its **smallest
  drawn side**. Use `GlassGeometry.radius(_:height:)` in `Core/Glass.swift`
  with `min(width, height)`, after insets and in the animatable calculation when
  dimensions animate independently. Check the smallest intermediate frame, spring overshoot,
  tunable extremes and Dynamic Type, not just the two resting states.
  The interactive press renderer does not reliably clamp oversized radii.
- **Keep the press outside the clip.** Size the face before applying glass;
  clip scrolling/revealing **content**, then apply glass outside that clip (or
  as a separate background). Never clip/mask the finished interactive glass.
  Check scroll-view and UIKit hosting ancestors (`clipsToBounds` /
  `masksToBounds`), too. A `.frame` alone is not a clip; a content clip before
  glass is not by itself a bug. Verify with a held press, not a released still.
- **One surface.** Native glass buttons already supply glass. Do not add another
  glass/blur background around them or put glass on content/error cards. Use
  an opaque semantic content surface for cards, or plain controls on a single
  shared glass toolbar. A `GlassEffectContainer` groups glass; it is not a material.
- **One identity per live surface.** Every `glassEffectID` belongs to a stable
  namespace inside a common `GlassEffectContainer`. Shared source/destination
  IDs require mutually exclusive branches. Distinct simultaneous surfaces need
  distinct IDs. Keep material and interaction configuration stable across a
  morph; use materialization or a fade for Reduce Motion.
- **No container for one glass that moves.** Inside a `GlassEffectContainer`,
  accessibility keeps an element's first frame when the view moves by
  `.position` or offset (iOS 27.2): VoiceOver and UI tests found the dragged
  call orb where it first rested. Group glass only to morph or blend it; a
  lone moving glass takes `.glassEffect` alone (`FloatingCallOverlay`).
- **The whole face takes the tap.** Put `.openCodeTapTarget()` outside the face
  (or use `.openCodeGlassCircle`). Its rectangular target and VoiceOver frame
  must cover the visible glass and be at least 44 × 44 pt. Smaller visual pills
  keep transparent hit padding; pass-through windows must include that padding.
- **Let system glass adapt.** Native `.regular` glass and glass button styles
  handle Reduce Transparency and Increase Contrast. Any custom tint, glow,
  backdrop or blur must separately honor those settings: opaque semantic fill
  for transparency, semantic foreground/boundaries for contrast. Verify light,
  dark, large text, keyboard up/down and both accessibility settings. Simulator
  checks prove geometry, not phone glass legibility.

`scripts/correct-check.py` (`scripts/glass_check.py`) checks the statically decidable
cases (oversized literal corners, clips after interactive glass, double glass in one
modifier chain, and sub-44 explicit targets). It does not prove parent clipping, custom
shape paths, identity exclusivity or rendered contrast.

Sources: [Buttons](https://developer.apple.com/design/human-interface-guidelines/buttons),
[Materials](https://developer.apple.com/design/human-interface-guidelines/materials),
[Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility),
[Adopting Liquid Glass](https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass).
