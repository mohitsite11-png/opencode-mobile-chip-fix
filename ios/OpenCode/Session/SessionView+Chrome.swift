import SwiftUI
import UIKit

extension Collection {
  subscript(safe index: Index) -> Element? {
    indices.contains(index) ? self[index] : nil
  }
}

/// The drawer button's glyph: a long stroke over a short one. Drawn as a
/// template image at whole pixels, so glass renders it at full strength like
/// the system symbols beside it (plain shapes come out faded).
struct DrawerGlyph: View {
  @ScaledMetric(relativeTo: .body) private var width: CGFloat = 18
  @Environment(\.displayScale) private var scale

  var body: some View {
    Image(uiImage: Self.image(width: min(width, 22), scale: scale))
      .renderingMode(.template)
      .foregroundStyle(.primary)
      .accessibilityHidden(true)
  }

  /// Drawn once per width and scale: the header's body runs while streaming
  /// and typing, and a new image each time is new contents for the glass
  /// button's layer.
  private static var images: [SIMD2<Double>: UIImage] = [:]
  #if DEBUG
  /// Bitmaps drawn, for `DrawerPerfGateTests`.
  static var renders = 0
  #endif

  static func image(width: CGFloat, scale: CGFloat) -> UIImage {
    // A handful of keys: one per text size and screen.
    let key = SIMD2(Double(width), Double(scale))
    if let image = images[key] { return image }
    #if DEBUG
    renders += 1
    #endif
    let image = render(width: width, scale: scale)
    images[key] = image
    return image
  }

  private static func render(width: CGFloat, scale: CGFloat) -> UIImage {
    func pixels(_ points: CGFloat) -> CGFloat { (points * scale).rounded() / scale }
    let stroke = pixels(2.5), gap = pixels(width * 0.3), long = pixels(width), short = pixels(width * 0.6)
    let format = UIGraphicsImageRendererFormat()
    format.scale = scale
    let size = CGSize(width: long, height: stroke * 2 + gap)
    return UIGraphicsImageRenderer(size: size, format: format).image { _ in
      UIColor.black.setFill()
      UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: long, height: stroke), cornerRadius: stroke / 2).fill()
      UIBezierPath(roundedRect: CGRect(x: 0, y: stroke + gap, width: short, height: stroke), cornerRadius: stroke / 2).fill()
    }
    .withRenderingMode(.alwaysTemplate)
  }
}

/// Readable display names for model provider IDs.
nonisolated enum ModelProviderGroup {
  static func title(for providerID: String) -> String {
    switch providerID {
    case "opencode": "OpenCode"
    case "opencode-go": "OpenCode Go"
    case "openai": "OpenAI"
    case "anthropic": "Anthropic"
    case "google": "Google"
    case "openrouter": "OpenRouter"
    case "github-copilot": "GitHub Copilot"
    case "xai": "xAI"
    case "deepseek": "DeepSeek"
    case "mistral": "Mistral"
    case "groq": "Groq"
    case "amazon-bedrock": "Amazon Bedrock"
    case "google-vertex": "Google Vertex"
    case "azure": "Azure"
    default:
      providerID.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
  }

  /// The vendor's name for the Fused + Stack picker (OC-397): drops a
  /// `console-` connection prefix and names a few more vendors
  /// (`"console-google"` → `"Google"`, `"fireworks-ai"` → `"Fireworks AI"`).
  static func canonicalVendorTitle(for providerID: String) -> String {
    let cleaned = providerID.hasPrefix("console-") ? String(providerID.dropFirst(8)) : providerID
    return switch cleaned {
    case "meta": "Meta"
    case "fireworks-ai": "Fireworks AI"
    case "nvidia": "NVIDIA"
    case "novita", "novita-chat-completion": "Novita"
    default: title(for: cleaned)
    }
  }
}

/// A provider's logo from OpenCode's provider icon set, tinted like text.
struct ProviderIcon: View {
  var providerID: String
  /// The provider this one stands for, when its own ID has no icon.
  var canonical: String? = nil

  /// Whether inline model chrome (composer chip, model-switch divider, and
  /// session details row) shows this provider's mark. Native `opencode` omits
  /// its logo to feel built-in; `opencode-go` and all other providers keep theirs.
  nonisolated static func showsInlineMark(for providerID: String) -> Bool {
    providerID != "opencode"
  }

  /// Like desktop: the provider's own icon, else its canonical provider's,
  /// else a Console connection's upstream, else the neutral placeholder.
  static func assetName(providerID: String, canonical: String?) -> String {
    let candidates = [providerID, canonical, providerID.hasPrefix("console-") ? String(providerID.dropFirst(8)) : nil]
    return candidates.compactMap(\.self).map { "provider-\($0)" }.first { UIImage(named: $0) != nil } ?? "provider-synthetic"
  }

  var body: some View {
    let name = Self.assetName(providerID: providerID, canonical: canonical)
    Image(name)
      .resizable()
      .renderingMode(.template)
      .scaledToFit()
      .accessibilityHidden(true)
  }
}

/// What the composer's row swaps as a request takes it or gives it back
/// (the placeholder, the mark and +, the trailing controls): the outgoing
/// leaves on the same frame the incoming arrives (`Motion.swap`), so the
/// row never stands empty. Reduce Motion cross-fades.
enum RequestBarSwap {
  static func transition(reducedMotion: Bool) -> AnyTransition {
    .motionSwap(reduceMotion: reducedMotion)
  }
}

/// The request panel grows up out of the composer's bar and folds back into
/// it: one glass shape anchored to the bar's bottom edge, on
/// `Motion.panelOpen` and `Motion.panelClose`. Reduce Motion cross-fades.
enum RequestPanelReveal {
  static func animation(opening: Bool, reducedMotion: Bool) -> Animation {
    Motion.panelOpen.animation(opening ? .enter : .exit, reduceMotion: reducedMotion)
  }
}

extension View {
  /// The composer and the call trade places on one glass, on the same
  /// frame (`Motion.swap`), or cross-fade under Reduce Motion.
  func composerSwap(reducedMotion: Bool) -> some View {
    transition(.motionSwap(reduceMotion: reducedMotion))
  }
}

/// A screen's request for the composer's keyboard (`composerFocusRequest`).
struct ComposerFocusRequest: Hashable {
  var screen: Int
  var count: Int
}

struct DictationFoldKey: Hashable {
  var identity: SessionFeature.State.TaskIdentity
  var recording: Bool
}
