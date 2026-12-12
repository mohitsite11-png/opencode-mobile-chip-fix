#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

/// Vertical-only 1D Gaussian motion blur for `RollingNumber`'s fast reels (D-50 option 3).
/// `bands` holds `(x0, x1, radius)` triples: pixels inside a horizontal band are averaged
/// along Y over `±radius` with Gaussian weights; horizontal edges (`dx = 0`) stay sharp.
[[ stitchable ]] half4 rollingBlur(
  float2 position,
  SwiftUI::Layer layer,
  device const float *bands,
  int count
) {
  float radius = 0.0;
  for (int i = 0; i + 2 < count; i += 3) {
    if (position.x >= bands[i] && position.x < bands[i + 1]) {
      radius = bands[i + 2];
      break;
    }
  }
  if (radius < 0.45) {
    return layer.sample(position);
  }
  half4 sum = half4(0.0);
  float total = 0.0;
  for (int k = -16; k <= 16; k++) {
    float t = float(k) / 16.0;
    float weight = exp(-2.5 * t * t);
    sum += layer.sample(position + float2(0.0, t * radius)) * half(weight);
    total += weight;
  }
  return sum / half(total);
}
