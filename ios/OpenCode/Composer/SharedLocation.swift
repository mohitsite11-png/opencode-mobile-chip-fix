import ComposableArchitecture
import CoreLocation
import MapKit
import SwiftUI
import Synchronization

/// A location shared from the composer's + menu: one fix and its nearest
/// address. It travels as a tagged block at the top of the prompt's text,
/// readable by the agent as-is, and the transcript draws it as a card.
nonisolated struct SharedLocation: Equatable, Sendable {
  var latitude: Double
  var longitude: Double
  /// Horizontal accuracy in meters, when known.
  var accuracy: Double?
  /// The nearest place's name, when it isn't just the street address.
  var place: String?
  /// The nearest address, on one line.
  var address: String?
  var capturedAt: Date

  static let openTag = "<shared-location>"
  static let closeTag = "</shared-location>"

  var coordinateText: String {
    String(format: "%.6f, %.6f", latitude, longitude)
  }

  var mapsURL: URL {
    var components = URLComponents(string: "https://maps.apple.com/")!
    components.queryItems = [
      URLQueryItem(name: "ll", value: String(format: "%.6f,%.6f", latitude, longitude)),
      URLQueryItem(name: "q", value: place ?? address ?? "Shared Location"),
    ]
    return components.url!
  }

  /// The block the agent reads.
  var messageText: String {
    var lines = [Self.openTag]
    if let place { lines.append("Place: \(place)") }
    if let address { lines.append("Address: \(address)") }
    lines.append("Coordinates: \(coordinateText)")
    if let accuracy { lines.append("Accuracy: ±\(Int(accuracy.rounded())) m") }
    lines.append("Shared: \(capturedAt.ISO8601Format())")
    lines.append("Map: \(mapsURL.absoluteString)")
    lines.append(Self.closeTag)
    return lines.joined(separator: "\n")
  }

  /// The prompt's text: the location block, then whatever the user typed.
  func prompt(with text: String) -> String {
    text.isEmpty ? messageText : messageText + "\n\n" + text
  }

  /// A prompt that starts with a location block: the location, and the
  /// user's own text after it.
  static func parse(_ text: String) -> (location: SharedLocation, remainder: String)? {
    guard text.hasPrefix(openTag), let close = text.range(of: closeTag) else { return nil }
    let body = text[text.index(text.startIndex, offsetBy: openTag.count)..<close.lowerBound]
    var fields: [String: String] = [:]
    for line in body.split(separator: "\n") {
      guard let colon = line.firstIndex(of: ":") else { continue }
      let key = line[..<colon].trimmingCharacters(in: .whitespaces)
      let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      fields[key] = value
    }
    let parts = (fields["Coordinates"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    guard parts.count == 2, let latitude = Double(parts[0]), let longitude = Double(parts[1]) else { return nil }
    let accuracy = fields["Accuracy"].flatMap { Double($0.filter { $0.isNumber || $0 == "." }) }
    let capturedAt = fields["Shared"].flatMap { try? Date($0, strategy: .iso8601) } ?? .distantPast
    let location = SharedLocation(
      latitude: latitude, longitude: longitude, accuracy: accuracy,
      place: fields["Place"], address: fields["Address"], capturedAt: capturedAt
    )
    let remainder = text[close.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
    return (location, remainder)
  }
}

nonisolated enum LocationClientError: Error, Equatable, LocalizedError {
  case denied
  case unavailable

  var errorDescription: String? {
    switch self {
    case .denied: "Location access is off for OpenCode. Turn it on in Settings."
    case .unavailable: "Couldn’t find your location."
    }
  }
}

/// One fix of where the phone is, with its nearest address.
nonisolated struct LocationClient: Sendable {
  /// Maximum time `.locationTapped` waits for the compact map snapshot before
  /// delivering the resolved fix and letting the map finish loading in place.
  nonisolated static let defaultPrefetchTimeout: Duration = .milliseconds(1200)

  var current: @Sendable () async throws -> SharedLocation
  var snapshot: @Sendable @MainActor (_ location: SharedLocation, _ size: CGSize, _ scale: CGFloat, _ dark: Bool) async -> UIImage? = { _, _, _, _ in nil }
  var cachedSnapshot: @Sendable @MainActor (_ location: SharedLocation, _ size: CGSize, _ scale: CGFloat, _ dark: Bool) -> UIImage? = { _, _, _, _ in nil }
  var prefetchTimeout: Duration = Self.defaultPrefetchTimeout

  /// Pre-renders the composer's compact map snapshot before the location
  /// response lands so the card reveals with its map already in cache, bounded
  /// by `timeout` (`1.2 s` default) so slow MapKit tiles never hold the card on
  /// "Finding Location…".
  nonisolated func prefetchCompactSnapshot(_ location: SharedLocation, timeout: Duration? = nil) async {
    let limit = timeout ?? prefetchTimeout
    let snapshotTask = Task { @MainActor in
      await self.loadCompactSnapshot(location)
    }
    let gate = OneShotRequestGate<Bool>()
    let timeoutTask = Task {
      do {
        try await Task.sleep(for: limit)
        gate.cancel()
      } catch {}
    }
    defer { timeoutTask.cancel() }
    _ = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard gate.arm(continuation) else { return }
        gate.started { snapshotTask.cancel() }
        Task {
          await snapshotTask.value
          gate.finish(true)
        }
      }
    } onCancel: {
      gate.cancel()
    }
  }

  @MainActor
  private func loadCompactSnapshot(_ location: SharedLocation) async {
    let windows = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap(\.windows)
    let window = ActiveScene.window(windows.first(where: \.isKeyWindow) ?? windows.first(where: { !$0.isHidden }))
    let traits = window?.traitCollection
    let scale = max(traits?.displayScale ?? 3, 1)
    let dark = (traits?.userInterfaceStyle ?? .dark) == .dark
    _ = await snapshot(location, SharedLocationCard.compactMapSize, scale, dark)
  }
}

nonisolated extension LocationClient: DependencyKey {
  static let liveValue: Self = {
    let snapshots = SharedLocationSnapshots()
    #if DEBUG
    if LabLocationFixture.isEnabled {
      return Self(
        current: { try await LabLocationFixture.current() },
        snapshot: { location, size, scale, dark in
          await snapshots.image(for: location, size: size, scale: scale, dark: dark)
        },
        cachedSnapshot: { location, size, scale, dark in
          snapshots.cachedImage(for: location, size: size, scale: scale, dark: dark)
        }
      )
    }
    #endif
    return Self(
      current: { try await LiveLocation.current() },
      snapshot: { location, size, scale, dark in
        await snapshots.image(for: location, size: size, scale: scale, dark: dark)
      },
      cachedSnapshot: { location, size, scale, dark in
        snapshots.cachedImage(for: location, size: size, scale: scale, dark: dark)
      }
    )
  }()
  static let testValue = Self(
    current: { throw LocationClientError.unavailable },
    snapshot: { _, _, _, _ in nil },
    cachedSnapshot: { _, _, _, _ in nil }
  )
}

nonisolated extension DependencyValues {
  var location: LocationClient {
    get { self[LocationClient.self] }
    set { self[LocationClient.self] = newValue }
  }
}

@MainActor
private enum LiveLocation {
  /// Good enough to name a street; the first fix is often coarse.
  static let wantedAccuracy: CLLocationAccuracy = 65
  /// How long to wait for that before taking the best fix so far.
  static let settle: Duration = .seconds(4)
  static let timeout: Duration = .seconds(15)

  static func current() async throws -> SharedLocation {
    // Asks for When In Use the first time; a session keeps it for this use.
    let session = CLServiceSession(authorization: .whenInUse)
    defer { session.invalidate() }
    let fix = try await bestFix()
    var location = SharedLocation(
      latitude: fix.coordinate.latitude,
      longitude: fix.coordinate.longitude,
      accuracy: fix.horizontalAccuracy >= 0 ? fix.horizontalAccuracy : nil,
      capturedAt: fix.timestamp
    )
    if let request = MKReverseGeocodingRequest(location: fix),
       let item = try? await request.mapItems.first {
      let address = item.addressRepresentations?.fullAddress(includingRegion: false, singleLine: true)
        ?? item.address?.fullAddress
      location.address = address
      // "Apple Park, 1 Apple Park Way, …": the place as the title, the
      // street address under it. A bare street address stays as is.
      if let name = item.name, !name.isEmpty {
        if let address, address.hasPrefix(name + ", ") {
          location.place = name
          location.address = String(address.dropFirst(name.count + 2))
        } else if !(address ?? "").hasPrefix(name) {
          location.place = name
        }
      }
    }
    return location
  }

  private static func bestFix() async throws -> CLLocation {
    let started = ContinuousClock.now
    var best: CLLocation?
    for try await update in CLLocationUpdate.liveUpdates() {
      if update.authorizationDenied || update.authorizationDeniedGlobally || update.authorizationRestricted {
        throw LocationClientError.denied
      }
      if let fix = update.location, fix.horizontalAccuracy >= 0 {
        if best == nil || fix.horizontalAccuracy < best!.horizontalAccuracy { best = fix }
        if fix.horizontalAccuracy <= wantedAccuracy { return fix }
      }
      let waited = ContinuousClock.now - started
      if let best, waited >= settle { return best }
      if waited >= timeout { break }
    }
    if let best { return best }
    throw LocationClientError.unavailable
  }
}

/// A shared location in the transcript and the composer: a map with a pin,
/// the place or address, and the coordinates. A tap opens it in Maps.
struct SharedLocationCard: View {
  nonisolated static let compactWidth: CGFloat = 220
  nonisolated static let fullWidth: CGFloat = 260
  nonisolated static let compactMapHeight: CGFloat = 72
  nonisolated static let fullMapHeight: CGFloat = 120
  nonisolated static let defaultCompactFooterHeight: CGFloat = 64
  nonisolated static let compactMapSize = CGSize(width: compactWidth, height: compactMapHeight)
  nonisolated static let defaultCompactSize = CGSize(width: compactWidth, height: compactMapHeight + defaultCompactFooterHeight)

  let location: SharedLocation
  var isPending = false
  var compact = false
  /// Tight trailing corners where a sent card meets another surface of its run.
  var corners = UserSurfaceCorners.round
  @Environment(\.openURL) private var openURL
  @ScaledMetric(relativeTo: .subheadline) private var compactFooterHeight: CGFloat = Self.defaultCompactFooterHeight

  private var title: String { location.place ?? location.address ?? "Shared Location" }
  private var subtitle: String? { location.place != nil ? location.address : nil }

  var body: some View {
    Button {
      openURL(location.mapsURL)
    } label: {
      VStack(alignment: .leading, spacing: 0) {
        SharedLocationMap(location: location)
          .frame(height: compact ? Self.compactMapHeight : Self.fullMapHeight)
        VStack(alignment: .leading, spacing: 2) {
          Label {
            Text(title)
              .font(.subheadline.weight(.semibold))
              .lineLimit(compact ? 1 : 2)
          } icon: {
            Image(systemName: "location.fill")
              .font(.caption)
              .foregroundStyle(.blue)
          }
          if let subtitle {
            Text(subtitle)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(compact ? 1 : 2)
          }
          Text(location.coordinateText + (compact ? "" : location.accuracy.map { " · ±\(Int($0.rounded())) m" } ?? ""))
            .font(.caption2.monospaced())
            .foregroundStyle(.tertiary)
            .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, compact ? 8 : 10)
        .frame(maxWidth: .infinity, minHeight: compact ? compactFooterHeight : nil, maxHeight: compact ? compactFooterHeight : nil, alignment: .leading)
      }
      .frame(width: compact ? Self.compactWidth : Self.fullWidth)
      .background(Color(.secondarySystemBackground))
      .clipShape(corners.shape(radius: TranscriptMetrics.cardCornerRadius))
      .opacity(isPending ? 0.6 : 1)
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Location: \(title)\(subtitle.map { ", \($0)" } ?? "")")
    .accessibilityHint("Opens in Maps")
    .accessibilityIdentifier(compact ? "composer-location-card" : "shared-location-card")
  }
}

/// A still map of the spot, rendered once per place and size and cached.
private struct SharedLocationMap: View {
  let location: SharedLocation
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Dependency(\.location) private var locationClient
  @State private var image: UIImage?

  var body: some View {
    GeometryReader { proxy in
      let resolvedImage = image ?? locationClient.cachedSnapshot(
        location, proxy.size, displayScale, colorScheme == .dark
      )
      ZStack {
        Color(.tertiarySystemFill)
        if let resolvedImage {
          Image(uiImage: resolvedImage)
            .resizable()
            .scaledToFill()
        }
        Image(systemName: "mappin.circle.fill")
          .font(.title)
          .symbolRenderingMode(.palette)
          .foregroundStyle(.white, .red)
          .shadow(radius: 2, y: 1)
      }
      .frame(width: proxy.size.width, height: proxy.size.height)
      .clipped()
      .task(id: "\(location.coordinateText)-\(Int(proxy.size.width))x\(Int(proxy.size.height))-\(colorScheme)") {
        if let resolvedImage {
          if image == nil { image = resolvedImage }
          return
        }
        let loaded = await locationClient.snapshot(
          location, proxy.size, displayScale, colorScheme == .dark
        )
        withAnimation(Motion.swap.animation(reduceMotion: reduceMotion)) {
          image = loaded
        }
      }
    }
    .accessibilityHidden(true)
  }
}

/// Unified composer location attachment card that keeps a single stable
/// `220 × (72 + compactFooterHeight)` frame across `"Finding Location…"` and
/// the resolved `SharedLocationCard`, animating in once via `PresenceGate` +
/// `MotionBlurReveal` and revealing the prefetched map + address in place when
/// ready without a second pop or height snap.
struct ComposerLocationAttachment: View {
  /// Subtle scale origin for the location card entrance (`0.965 -> 1.00`), keeping
  /// the per-frame height step of the `136 pt` surface well under `1.5 pt`.
  nonisolated static let entranceScale: CGFloat = 0.965

  let location: SharedLocation?
  let isLocating: Bool
  let gateProgress: CGFloat
  let onAppear: () -> Void
  let onRemove: () -> Void

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @ScaledMetric(relativeTo: .subheadline) private var compactFooterHeight = SharedLocationCard.defaultCompactFooterHeight
  @State private var displayedLocation: SharedLocation?
  @State private var resolvedProgress: CGFloat

  init(
    location: SharedLocation?,
    isLocating: Bool,
    gateProgress: CGFloat,
    onAppear: @escaping () -> Void,
    onRemove: @escaping () -> Void
  ) {
    self.location = location
    self.isLocating = isLocating
    self.gateProgress = gateProgress
    self.onAppear = onAppear
    self.onRemove = onRemove
    _displayedLocation = State(initialValue: location)
    _resolvedProgress = State(initialValue: location != nil ? 1 : 0)
  }

  private var cardHeight: CGFloat {
    SharedLocationCard.compactMapHeight + compactFooterHeight
  }

  private var activeLocation: SharedLocation? {
    location ?? displayedLocation
  }

  var body: some View {
    ZStack(alignment: .topTrailing) {
      ZStack {
        if resolvedProgress < 1 {
          locatingSurface
            .opacity(Double(max(0, 1 - resolvedProgress * 2.2)))
            .blur(radius: reduceMotion ? 0 : min(max(resolvedProgress, 0), 1) * Motion.blurSubtle.value)
            .accessibilityHidden(activeLocation != nil)
        }

        if let activeLocation {
          SharedLocationCard(location: activeLocation, compact: true)
            .motionBlurReveal(
              progress: resolvedProgress,
              blur: Motion.blurSubtle.value
            )
            .onAppear {
              displayedLocation = activeLocation
              if resolvedProgress < 1 {
                withAnimation(Motion.panelOpen.animation(reduceMotion: reduceMotion)) {
                  resolvedProgress = 1
                }
              }
            }
        }
      }
      .frame(width: SharedLocationCard.compactWidth, height: cardHeight)
      .background(Color(.secondarySystemBackground))
      .clipShape(.rect(cornerRadius: TranscriptMetrics.cardCornerRadius, style: .continuous))

      Button {
        onRemove()
      } label: {
        Image(systemName: "xmark.circle.fill")
          .font(.body.weight(.semibold))
          .symbolRenderingMode(.palette)
          .foregroundStyle(.white, .black.opacity(0.65))
          .openCodeTapTarget()
      }
      .buttonStyle(.plain)
      .accessibilityLabel(location != nil ? "Remove location" : "Cancel location")
      .accessibilityIdentifier(location != nil ? "remove-pending-location" : "cancel-pending-location")
      .offset(x: 8, y: -8)
    }
    .modifier(
      ComposerLocationEntranceModifier(
        gateProgress: gateProgress,
        resolvedProgress: resolvedProgress,
        cardHeight: cardHeight,
        reduceMotion: reduceMotion
      )
    )
    .accessibilityElement(children: .contain)
    .onAppear {
      if let location {
        displayedLocation = location
        resolvedProgress = 1
      } else {
        resolvedProgress = 0
      }
      onAppear()
    }
    .onChange(of: location) { _, newLocation in
      guard let newLocation else { return }
      displayedLocation = newLocation
      if resolvedProgress < 1 {
        withAnimation(Motion.panelOpen.animation(reduceMotion: reduceMotion)) {
          resolvedProgress = 1
        }
      }
    }
    .onChange(of: isLocating) { _, locating in
      if locating, location == nil {
        displayedLocation = nil
        resolvedProgress = 0
      }
    }
  }

  private var locatingSurface: some View {
    VStack(alignment: .leading, spacing: 0) {
      ZStack {
        Color(.tertiarySystemFill)
        Image(systemName: "mappin.circle.fill")
          .font(.title)
          .symbolRenderingMode(.palette)
          .foregroundStyle(.white, .red)
          .shadow(radius: 2, y: 1)
      }
      .frame(width: SharedLocationCard.compactWidth, height: SharedLocationCard.compactMapHeight)

      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          ProgressView()
            .controlSize(.small)
          Text("Finding Location…")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
        }
        Text("Current coordinates")
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
      .frame(maxWidth: .infinity, minHeight: compactFooterHeight, maxHeight: compactFooterHeight, alignment: .leading)
    }
    .frame(width: SharedLocationCard.compactWidth, height: cardHeight)
    .accessibilityElement(children: .combine)
    .accessibilityLabel("Finding Location…")
    .accessibilityIdentifier(activeLocation == nil ? "composer-location-card" : "")
  }
}

/// Applies the card's single continuous scale + blur + opacity entrance and
/// records each interpolated frame in `LocationAttachmentTrace` during debug
/// trace runs.
struct ComposerLocationEntranceModifier: ViewModifier, Animatable {
  var gateProgress: CGFloat
  var resolvedProgress: CGFloat
  let cardHeight: CGFloat
  let reduceMotion: Bool

  var animatableData: AnimatablePair<CGFloat, CGFloat> {
    get { AnimatablePair(gateProgress, resolvedProgress) }
    set {
      gateProgress = newValue.first
      resolvedProgress = newValue.second
    }
  }

  nonisolated static func metrics(
    gateProgress: CGFloat,
    resolvedProgress: CGFloat,
    cardHeight: CGFloat = SharedLocationCard.defaultCompactSize.height,
    reduceMotion: Bool
  ) -> (scale: CGFloat, opacity: CGFloat, blur: CGFloat, height: CGFloat, resolved: CGFloat) {
    let clamped = min(max(gateProgress, 0), 1)
    let resolved = min(max(resolvedProgress, 0), 1)
    let scale = reduceMotion
      ? 1
      : ComposerLocationAttachment.entranceScale + (1 - ComposerLocationAttachment.entranceScale) * clamped
    let opacity: CGFloat = clamped <= 0.02 ? 0 : clamped
    let blur = MotionBlurReveal.blurRadius(progress: clamped, maxBlur: Motion.blurSubtle.value, reduceMotion: reduceMotion)
    let height = cardHeight * scale
    return (scale, opacity, blur, height, resolved)
  }

  func body(content: Content) -> some View {
    let m = Self.metrics(
      gateProgress: gateProgress,
      resolvedProgress: resolvedProgress,
      cardHeight: cardHeight,
      reduceMotion: reduceMotion
    )
    #if DEBUG
    let _ = LocationAttachmentTrace.shared.record(
      scale: m.scale,
      opacity: m.opacity,
      height: m.height,
      resolvedProgress: m.resolved
    )
    #endif
    content
      .scaleEffect(m.scale, anchor: .bottomLeading)
      .blur(radius: m.blur)
      .opacity(Double(m.opacity))
  }
}

#if DEBUG
nonisolated enum LabLocationFixture {
  static let isEnabled = ProcessInfo.processInfo.arguments.contains("-lab-location-fixture")

  static let spot = SharedLocation(
    latitude: 37.3349,
    longitude: -122.00902,
    accuracy: 8,
    place: "Apple Park",
    address: "1 Apple Park Way, Cupertino, CA 95014",
    capturedAt: Date(timeIntervalSince1970: 1_800_000_000)
  )

  static var delayMilliseconds: Int {
    if let raw = ProcessInfo.processInfo.environment["OPENCODE_LAB_LOCATION_DELAY_MS"],
       let ms = Int(raw), ms >= 0 {
      return ms
    }
    return 180
  }

  static func current() async throws -> SharedLocation {
    let ms = delayMilliseconds
    if ms > 0 {
      try await Task.sleep(for: .milliseconds(ms))
    }
    return spot
  }

}
#endif

nonisolated private final class SnapshotterBox: @unchecked Sendable {
  let snapshotter: MKMapSnapshotter
  init(_ snapshotter: MKMapSnapshotter) { self.snapshotter = snapshotter }
  func cancel() { snapshotter.cancel() }
}

nonisolated private final class SharedLocationSnapshots: @unchecked Sendable {
  private let cache = NSCache<NSString, UIImage>()

  @MainActor
  private func key(for location: SharedLocation, size: CGSize, scale: CGFloat, dark: Bool) -> NSString {
    "\(location.coordinateText)|\(Int(size.width))x\(Int(size.height))@\(scale)|\(dark)" as NSString
  }

  @MainActor
  func cachedImage(for location: SharedLocation, size: CGSize, scale: CGFloat, dark: Bool) -> UIImage? {
    guard size.width > 0, size.height > 0 else { return nil }
    return cache.object(forKey: key(for: location, size: size, scale: scale, dark: dark))
  }

  @MainActor
  func store(_ image: UIImage, for location: SharedLocation, size: CGSize, scale: CGFloat, dark: Bool) {
    guard size.width > 0, size.height > 0 else { return }
    cache.setObject(image, forKey: key(for: location, size: size, scale: scale, dark: dark))
  }

  @MainActor
  func image(for location: SharedLocation, size: CGSize, scale: CGFloat, dark: Bool) async -> UIImage? {
    guard size.width > 0, size.height > 0 else { return nil }
    let cacheKey = key(for: location, size: size, scale: scale, dark: dark)
    if let cached = cache.object(forKey: cacheKey) { return cached }
    guard let rendered = await Self.renderSnapshot(location: location, size: size, scale: scale, dark: dark) else {
      return nil
    }
    cache.setObject(rendered, forKey: cacheKey)
    return rendered
  }

  @concurrent
  private static func renderSnapshot(
    location: SharedLocation,
    size: CGSize,
    scale: CGFloat,
    dark: Bool
  ) async -> UIImage? {
    guard !Task.isCancelled else { return nil }
    let options = MKMapSnapshotter.Options()
    let center = CLLocationCoordinate2D(latitude: location.latitude, longitude: location.longitude)
    options.region = MKCoordinateRegion(center: center, latitudinalMeters: 600, longitudinalMeters: 600)
    options.size = size
    options.scale = scale
    options.traitCollection = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
    options.pointOfInterestFilter = .excludingAll
    let box = SnapshotterBox(MKMapSnapshotter(options: options))
    let gate = OneShotRequestGate<UIImage>()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard gate.arm(continuation) else { return }
        box.snapshotter.start(with: .global(qos: .userInitiated)) { snapshot, error in
          gate.finish(snapshot?.image, failed: error != nil)
        }
        gate.started { box.cancel() }
      }
    } onCancel: {
      gate.cancel()
    }
  }
}

#if DEBUG
/// Per-frame trace of the composer's location attachment surface
/// (`-lab-location-trace` or `-lab-location-fixture`), recording `(scale,
/// opacity, height, resolvedProgress, ms)` across entrance, location
/// resolution, and removal (`location-attachment-trace`).
@MainActor @Observable
final class LocationAttachmentTrace {
  nonisolated struct Sample: Equatable, Sendable {
    var scale: CGFloat
    var opacity: CGFloat
    var height: CGFloat
    var resolvedProgress: CGFloat
    var ms: Double
  }

  static let isEnabled = ProcessInfo.processInfo.arguments.contains("-lab-location-trace")
    || ProcessInfo.processInfo.arguments.contains("-lab-location-fixture")
  fileprivate static let shared = LocationAttachmentTrace()

  static func beginShared() {
    shared.begin()
  }

  private(set) var summary = ""
  @ObservationIgnored private(set) var samples: [Sample] = []
  @ObservationIgnored private var started: CFTimeInterval = 0
  @ObservationIgnored private var isActive = false

  func begin() {
    guard Self.isEnabled || isActive else { return }
    started = CACurrentMediaTime()
    samples = []
    summary = ""
    isActive = true
  }

  func resetForTesting() {
    started = CACurrentMediaTime()
    samples = []
    summary = ""
    isActive = true
  }

  func record(scale: CGFloat, opacity: CGFloat, height: CGFloat, resolvedProgress: CGFloat) {
    guard Self.isEnabled || isActive else { return }
    if started == 0 {
      started = CACurrentMediaTime()
    }
    let timeScale = max(Double(AnimationTimeScale.shared.scale), 0.05)
    let ms = (CACurrentMediaTime() - started) * 1000 * timeScale
    let candidate = Sample(
      scale: scale,
      opacity: opacity,
      height: height,
      resolvedProgress: resolvedProgress,
      ms: ms
    )
    if let last = samples.last,
       abs(last.scale - candidate.scale) < 0.0005,
       abs(last.opacity - candidate.opacity) < 0.0005,
       abs(last.height - candidate.height) < 0.05,
       abs(last.resolvedProgress - candidate.resolvedProgress) < 0.0005 {
      return
    }
    samples.append(candidate)
    summary = Self.encode(samples)
  }

  nonisolated static func encode(_ samples: [Sample]) -> String {
    let encoded = samples.map { s in
      String(
        format: "%.3f,%.3f,%.2f,%.3f@%.1f",
        s.scale, s.opacity, s.height, s.resolvedProgress, s.ms
      )
    }.joined(separator: " ")
    return "open: \(encoded)"
  }

  nonisolated static func parse(_ summary: String) -> [Sample] {
    guard let range = summary.range(of: "open: ") else { return [] }
    let body = summary[range.upperBound...].split(separator: "|", maxSplits: 1).first ?? ""
    return body.split(separator: " ").compactMap { token -> Sample? in
      let parts = token.split(separator: "@")
      guard parts.count == 2, let ms = Double(parts[1]) else { return nil }
      let nums = parts[0].split(separator: ",").compactMap { Double($0) }
      guard nums.count == 4 else { return nil }
      return Sample(
        scale: CGFloat(nums[0]),
        opacity: CGFloat(nums[1]),
        height: CGFloat(nums[2]),
        resolvedProgress: CGFloat(nums[3]),
        ms: ms
      )
    }
  }

  /// Maximum frame-to-frame height delta across the recorded samples.
  nonisolated static func maxHeightJump(in samples: [Sample]) -> CGFloat {
    guard samples.count >= 2 else { return 0 }
    var worst: CGFloat = 0
    for idx in 1..<samples.count {
      let step = abs(samples[idx].height - samples[idx - 1].height)
      if step > worst { worst = step }
    }
    return worst
  }
}

struct LocationAttachmentTraceMarker: View {
  var body: some View {
    Color.clear
      .frame(width: 1, height: 1)
      .accessibilityElement()
      .accessibilityIdentifier("location-attachment-trace")
      .accessibilityValue(LocationAttachmentTrace.shared.summary)
  }
}
#endif
