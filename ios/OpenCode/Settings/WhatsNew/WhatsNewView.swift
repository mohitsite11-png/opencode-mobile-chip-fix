import ComposableArchitecture
import Sharing
import SwiftUI

/// What’s New opened from the drawer’s row: pushed over the drawer like
/// Settings (`SettingsPresentation`), on a navigation stack of its own with
/// the same back swipe and VoiceOver escape.
struct WhatsNewStack: View {
  let store: StoreOf<HomeFeature>
  let navigator: SettingsNavigator
  let onClose: () -> Void

  var body: some View {
    NavigationStack {
      WhatsNewList(store: store)
        .toolbar {
          ToolbarItem(placement: .topBarLeading) {
            Button("Back", systemImage: "chevron.backward", action: onClose)
              .accessibilityIdentifier("BackButton")
          }
        }
        .background { SettingsNavigationReader(navigator: navigator).frame(width: 0, height: 0) }
    }
    .accessibilityAction(.escape) { navigator.escape() }
  }
}

/// The features, newest first, grouped by the day they shipped, each opening
/// its own page; with Developer Mode on, Developer Updates follow; Smaller
/// Changes is the last row.
struct WhatsNewList: View {
  let store: StoreOf<HomeFeature>
  @Shared(.developerMode) private var developerMode = false

  private var whatsNew: WhatsNewFeature.State { store.whatsNew }

  var body: some View {
    List {
      ForEach(WhatsNewDay.group(whatsNew.features)) { day in
        Section {
          ForEach(day.entries) { entry in
            // Inline: rows built by a helper method left every other row
            // empty on iOS 27.
            NavigationLink {
              WhatsNewDetail(entry: entry, store: store)
            } label: {
              WhatsNewFeatureRow(entry: entry, isNew: whatsNew.isNew(entry))
            }
            .accessibilityValue(whatsNew.isNew(entry) ? "New" : "")
            .accessibilityIdentifier("whats-new-entry-\(entry.id)")
          }
        } header: {
          if let date = Calendar.current.date(from: day.day) {
            Text(date, format: .dateTime.month(.wide).day())
          }
        }
      }
      if developerMode, !whatsNew.developerFeatures.isEmpty {
        Section("Developer Updates") {
          ForEach(whatsNew.developerFeatures) { entry in
            NavigationLink {
              WhatsNewDetail(entry: entry, store: store)
            } label: {
              WhatsNewFeatureRow(entry: entry, isNew: whatsNew.isNew(entry))
            }
            .accessibilityValue(whatsNew.isNew(entry) ? "New" : "")
            .accessibilityIdentifier("whats-new-entry-\(entry.id)")
          }
        }
      }
      if !whatsNew.smallerChanges.isEmpty {
        Section {
          NavigationLink {
            WhatsNewSmallerList(entries: whatsNew.smallerChanges, store: store)
          } label: {
            LabeledContent("Smaller Changes") {
              Text(whatsNew.smallerChanges.count, format: .number)
            }
          }
          .accessibilityIdentifier("whats-new-smaller-changes")
        }
      }
    }
    .navigationTitle("What’s New")
    .screenName("What’s New")
    .navigationBarTitleDisplayMode(.inline)
    .accessibilityIdentifier("whats-new-list")
    .onAppear { store.send(.whatsNew(.viewed)) }
  }
}

/// A feature’s row: its tile, its title, and a short summary, with a dot
/// while it’s new. Its action is on its page.
private struct WhatsNewFeatureRow: View {
  let entry: WhatsNewEntry
  let isNew: Bool
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  var body: some View {
    HStack(spacing: 14) {
      WhatsNewTile(entry: entry)
      VStack(alignment: .leading, spacing: 2) {
        Text(entry.title)
        Text(entry.summary)
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .lineLimit(dynamicTypeSize.isAccessibilitySize ? 4 : 2)
      }
      Spacer(minLength: 0)
      if isNew {
        Image(systemName: "circle.fill")
          .font(.system(size: 8))
          .foregroundStyle(.tint)
          .accessibilityHidden(true)
      }
    }
    .padding(.vertical, 4)
  }
}

/// A Settings row’s tile, a size up for two lines.
private struct WhatsNewTile: View {
  let entry: WhatsNewEntry

  var body: some View {
    Image(systemName: entry.symbol)
      .font(.system(size: 17, weight: .semibold))
      .foregroundStyle(.white)
      .frame(width: 36, height: 36)
      .background(entry.tint.color.gradient, in: .rect(cornerRadius: 9))
      .accessibilityHidden(true)
  }
}

/// An entry’s page: its symbol lit on the dot grid, its details, what to
/// try, and its action in the foot where the app can take you there.
struct WhatsNewDetail: View {
  let entry: WhatsNewEntry
  let store: StoreOf<HomeFeature>
  @State private var showsTitle = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        WhatsNewDotSymbol(symbol: entry.symbol, tint: entry.tint.color)
          .frame(height: 220)
          .padding(6)
          .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 26))
          .padding(.horizontal, 20)

        VStack(alignment: .leading, spacing: 8) {
          Text(entry.title)
            .font(.title.bold())
            .accessibilityAddTraits(.isHeader)
          Text(entry.summary)
        }
        .padding(.horizontal, 26)
        .padding(.top, 22)
        .onGeometryChange(for: Bool.self) { $0.frame(in: .scrollView).maxY < 0 } action: { showsTitle = $0 }

        if !entry.details.isEmpty {
          VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(entry.details.enumerated()), id: \.offset) { index, detail in
              if index > 0 { Divider().padding(.leading, 47) }
              HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: "checkmark")
                  .font(.subheadline.weight(.semibold))
                  .foregroundStyle(entry.tint.color)
                  .accessibilityHidden(true)
                Text(detail)
                  .font(.subheadline)
                  .frame(maxWidth: .infinity, alignment: .leading)
              }
              .padding(.horizontal, 18)
              .padding(.vertical, 13)
            }
          }
          .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 26))
          .padding(.horizontal, 20)
          .padding(.top, 22)
        }

        if let example = entry.example {
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "arrow.turn.down.right")
              .font(.footnote)
              .foregroundStyle(.tertiary)
              .accessibilityHidden(true)
            Text(example)
          }
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .padding(.horizontal, 26)
          .padding(.top, 22)
        }
      }
      .padding(.top, 8)
      .padding(.bottom, 32)
    }
    // On the page alone: set after the bar, it would name the button too.
    .accessibilityIdentifier("whats-new-detail-\(entry.id)")
    .background(Color(.systemGroupedBackground))
    .safeAreaBar(edge: .bottom, spacing: 0) {
      if let destination = entry.destination, store.offersWhatsNew(destination) {
        WhatsNewTryButton(entry: entry, destination: destination, store: store)
          .padding(.horizontal, 20)
          .padding(.top, 12)
          .padding(.bottom, 8)
      }
    }
    .navigationTitle(entry.title)
    .screenName("What’s New › " + entry.title)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      // The bar names the feature once its own title has scrolled under it.
      ToolbarItem(placement: .principal) {
        Text(entry.title)
          .font(.headline)
          .opacity(showsTitle ? 1 : 0) // tap-target: ok the bar's title, a label, hidden from VoiceOver below
          .animation(Motion.swap.animation(showsTitle ? .enter : .exit, reduceMotion: reduceMotion), value: showsTitle)
          .accessibilityHidden(!showsTitle)
      }
    }
    .whatsNewSettingsPage(store, over: entry.id)
  }
}

/// The page's action, full width in its foot: a session destination leaves
/// What’s New for the session; a Settings page pushes on this stack. Nothing
/// is ever sent.
private struct WhatsNewTryButton: View {
  let entry: WhatsNewEntry
  let destination: WhatsNewEntry.Destination
  let store: StoreOf<HomeFeature>

  var body: some View {
    Button { store.send(.whatsNew(.tryTapped(destination, from: entry.id))) } label: {
      Text(destination.title(voiceAvailable: store.voicePreferences.isAvailable(server: store.server)))
        .font(.body.weight(.semibold))
        .frame(maxWidth: .infinity, minHeight: 44)
    }
    .openCodePrimaryButton()
    .disabled(!store.canTryWhatsNew(destination))
    .accessibilityHint(destination.hint ?? "")
    .accessibilityIdentifier("whats-new-try")
  }
}

/// Fixes and nuances, by day. One with an action opens a page for it.
private struct WhatsNewSmallerList: View {
  let entries: [WhatsNewEntry]
  let store: StoreOf<HomeFeature>

  var body: some View {
    List {
      ForEach(WhatsNewDay.group(entries)) { day in
        Section {
          ForEach(day.entries) { entry in
            // Inline, like the features' rows.
            if entry.destination != nil {
              NavigationLink {
                WhatsNewDetail(entry: entry, store: store)
              } label: {
                WhatsNewSmallerRow(entry: entry)
              }
              .accessibilityIdentifier("whats-new-smaller-\(entry.id)")
            } else {
              WhatsNewSmallerRow(entry: entry)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("whats-new-smaller-\(entry.id)")
            }
          }
        } header: {
          if let date = Calendar.current.date(from: day.day) {
            Text(date, format: .dateTime.month(.wide).day())
          }
        }
      }
    }
    .navigationTitle("Smaller Changes")
    .screenName("What’s New › Smaller Changes")
    .navigationBarTitleDisplayMode(.inline)
  }
}

private struct WhatsNewSmallerRow: View {
  let entry: WhatsNewEntry

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 14) {
      Image(systemName: entry.symbol)
        .font(.body)
        .foregroundStyle(.secondary)
        .frame(width: 36)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(entry.title)
        Text(entry.summary)
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
    }
    .padding(.vertical, 2)
  }
}

/// Settings’ server page, reached from an entry’s action.
struct WhatsNewServerPage: View {
  let store: StoreOf<HomeFeature>
  @State private var monitor: ConnectionMonitor
  @State private var isRenaming = false
  @State private var nameDraft = ""

  init(store: StoreOf<HomeFeature>) {
    self.store = store
    _monitor = State(initialValue: ConnectionMonitor(
      server: store.server,
      link: ConnectionMonitor.link(store.connectionStatus, switchingTo: store.switchingTo, credentialsRejected: store.credentialsRejected)
    ))
  }

  private var link: ConnectionHealth.Link {
    ConnectionMonitor.link(store.connectionStatus, switchingTo: store.switchingTo, credentialsRejected: store.credentialsRejected)
  }

  var body: some View {
    ServerPage(
      monitor: monitor,
      status: store.connectionStatus,
      error: store.connectionErrorMessage,
      onRetry: { monitor.retry { store.send(.retryConnectionTapped) } },
      onEditServer: { store.send(.editServerRequested(store.server)) },
      onSwitch: { store.send(.serverSwitchTapped($0)) },
      onRename: {
        nameDraft = store.server.name ?? ""
        isRenaming = true
      },
      onServerAction: { store.send($0) }
    )
    // What the connection card watches: the link (status, a switch, a
    // refused password) and the server itself (a rename, a switch landing).
    .onChange(of: link) { _, link in monitor.update(server: store.server, link: link) }
    .onChange(of: store.server) { _, server in monitor.update(server: server, link: link) }
    .alert("Rename Server", isPresented: $isRenaming) {
      TextField("Name", text: $nameDraft, prompt: Text(store.server.defaultName))
        .textInputAutocapitalization(.words)
      Button("Cancel", role: .cancel) {}
      Button("Save") { store.send(.serverRenamed(store.server, nameDraft)) }
    } message: {
      Text("Only this iPhone uses the name. Leave it blank for “\(store.server.defaultName)”.")
    }
  }
}

/// A feature’s symbol lit on the app’s LED dot grid (the call scope’s and the
/// connection card’s 3.5 pt pitch), in the feature’s colour with a soft glow,
/// under a slow sweep of light, on the shared ambient clock (a large, slow
/// field, so 30 Hz). Still under Reduce Motion and paused off screen.
struct WhatsNewDotSymbol: View {
  let symbol: String
  let tint: Color
  @Environment(\.colorScheme) private var colorScheme
  @State private var field: DotField?
  @State private var isOnScreen = false

  static let pitch: CGFloat = 3.5
  static let sweepPeriod: TimeInterval = 4.2

  var body: some View {
    GeometryReader { proxy in
      ZStack {
        // The unlit grid never changes: drawn once beneath, not every tick.
        Canvas { context, size in
          guard let field, field.size == size else { return }
          drawUnlit(field, in: &context)
        }
        AmbientTimelineView(rate: .background, isActive: isOnScreen) { sample in
          // The band keeps its own slower period, on the ambient clock's
          // (slow-motion aware) time.
          let phase = sample.isSettled ? nil : AmbientClock.phase(at: AmbientClock.mediaTime(for: .now), period: Self.sweepPeriod)
          Canvas { context, size in
            guard let field, field.size == size else { return }
            drawLit(field, in: &context, sweep: phase)
          }
        }
      }
      .task(id: "\(symbol)|\(proxy.size.width)x\(proxy.size.height)") {
        field = DotField(symbol: symbol, size: proxy.size, pitch: Self.pitch)
      }
    }
    .background(colorScheme == .dark ? Color(white: 0.04) : Color(white: 0.965), in: .rect(cornerRadius: 20))
    .clipShape(.rect(cornerRadius: 20))
    .onAppear { isOnScreen = true }
    .onDisappear { isOnScreen = false }
    .accessibilityHidden(true)
  }

#if DEBUG
  /// Canvas passes, counted so a test can tell the still grid from the sweep.
  static var labDraws = (unlit: 0, lit: 0)
#endif

  private func drawUnlit(_ field: DotField, in context: inout GraphicsContext) {
#if DEBUG
    Self.labDraws.unlit += 1
#endif
    let ink: Color = colorScheme == .dark ? .white.opacity(0.075) : .black.opacity(0.07)
    context.fill(field.unlit, with: .color(ink))
  }

  /// `phase` is `0..<1` through the sweep, or `nil` for the still field.
  private func drawLit(_ field: DotField, in context: inout GraphicsContext, sweep phase: Double?) {
#if DEBUG
    Self.labDraws.lit += 1
#endif
    // A band of light crossing left to right, leaning with the rows.
    let sweep = phase.map { CGFloat($0) * CGFloat(field.columns + 40) - 20 }
    var levels = Array(repeating: Path(), count: 4)
    for dot in field.lit {
      let band = sweep.map { exp(-pow(CGFloat(dot.column) - CGFloat(dot.row) * 0.35 - $0, 2) / 60) } ?? 0
      let value = min(1, dot.coverage * (0.78 + 0.22 * dot.shade) + band * 0.35 * dot.coverage)
      let radius = 0.95 + 0.45 * value
      let level = min(3, Int(value * 4))
      levels[level].addEllipse(in: CGRect(x: dot.center.x - radius, y: dot.center.y - radius, width: radius * 2, height: radius * 2))
    }
    let glow = colorScheme == .dark ? 0.75 : 0.4
    context.drawLayer { layer in
      layer.addFilter(.blur(radius: 5))
      layer.opacity = glow
      for (index, path) in levels.enumerated() { layer.fill(path, with: .color(tint.opacity(0.3 + 0.7 * (Double(index) + 0.5) / 4))) }
    }
    for (index, path) in levels.enumerated() { context.fill(path, with: .color(tint.opacity(0.3 + 0.7 * (Double(index) + 0.5) / 4))) }
  }
}

/// Which dots a symbol lights on a grid: each dot’s share of the symbol’s ink,
/// from a 4× supersampled rendering.
struct DotField: Equatable {
  struct Dot: Equatable {
    let column: Int
    let row: Int
    let center: CGPoint
    /// How much of the dot’s cell the symbol covers, 0…1.
    let coverage: CGFloat
    /// Brighter toward the top, like the scope’s phosphor.
    let shade: CGFloat
  }

  let size: CGSize
  let columns: Int
  let rows: Int
  let lit: [Dot]
  let unlit: Path

  static func == (lhs: DotField, rhs: DotField) -> Bool {
    lhs.size == rhs.size && lhs.columns == rhs.columns && lhs.rows == rhs.rows && lhs.lit == rhs.lit
  }

  init(symbol: String, size: CGSize, pitch: CGFloat, scale: CGFloat = 0.56) {
    self.size = size
    let columns = max(1, Int(size.width / pitch)), rows = max(1, Int(size.height / pitch))
    self.columns = columns
    self.rows = rows
    let origin = CGPoint(x: (size.width - CGFloat(columns) * pitch) / 2, y: (size.height - CGFloat(rows) * pitch) / 2)
    let coverage = Self.coverage(symbol: symbol, columns: columns, rows: rows, scale: scale)
    var lit: [Dot] = []
    var unlit = Path()
    for row in 0..<rows {
      for column in 0..<columns {
        let center = CGPoint(x: origin.x + (CGFloat(column) + 0.5) * pitch, y: origin.y + (CGFloat(row) + 0.5) * pitch)
        let value = coverage[row * columns + column]
        if value > 0.04 {
          lit.append(Dot(column: column, row: row, center: center, coverage: value, shade: 1 - CGFloat(row) / CGFloat(rows)))
        } else {
          unlit.addEllipse(in: CGRect(x: center.x - 0.62, y: center.y - 0.62, width: 1.24, height: 1.24))
        }
      }
    }
    self.lit = lit
    self.unlit = unlit
  }

  /// The symbol drawn centred at `scale` of the grid’s height (at most 80%
  /// of its width), averaged per cell.
  static func coverage(symbol: String, columns: Int, rows: Int, scale: CGFloat) -> [CGFloat] {
    let sample = 4
    let width = columns * sample, height = rows * sample
    var result = Array(repeating: CGFloat(0), count: columns * rows)
    guard let symbol = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 200, weight: .medium))?
      .withTintColor(.black, renderingMode: .alwaysOriginal)
    else { return result }
    var drawHeight = CGFloat(height) * scale
    var drawWidth = drawHeight * symbol.size.width / max(symbol.size.height, 1)
    let maxWidth = CGFloat(width) * 0.8
    if drawWidth > maxWidth {
      drawHeight *= maxWidth / drawWidth
      drawWidth = maxWidth
    }
    let rect = CGRect(x: (CGFloat(width) - drawWidth) / 2, y: (CGFloat(height) - drawHeight) / 2, width: drawWidth, height: drawHeight)
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = false
    let rendered = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { _ in
      symbol.draw(in: rect)
    }
    // Read the rendering's alpha back, top row first.
    guard let image = rendered.cgImage,
      let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return result }
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return result }
    for row in 0..<rows {
      for column in 0..<columns {
        var sum = 0
        for y in 0..<sample {
          for x in 0..<sample {
            sum += Int(data[((row * sample + y) * width + column * sample + x) * 4 + 3])
          }
        }
        result[row * columns + column] = CGFloat(sum) / CGFloat(sample * sample * 255)
      }
    }
    return result
  }
}

extension WhatsNewEntry.Tint {
  var color: Color {
    switch self {
    case .blue: .blue
    case .brown: .brown
    case .cyan: .cyan
    case .gray: .gray
    case .green: .green
    case .indigo: .indigo
    case .mint: .mint
    case .orange: .orange
    case .pink: .pink
    case .purple: .purple
    case .red: .red
    case .teal: .teal
    }
  }
}

/// The drawer’s What’s New row, while some feature is unseen.
struct WhatsNewButton: View {
  let action: () -> Void
  let onHide: () -> Void

  var body: some View {
    Button(action: action) {
      DrawerShortcutLabel(title: "What’s New", systemImage: "gift") {
        Image(systemName: "circle.fill")
          .font(.caption2)
          .foregroundStyle(.tint)
          .frame(height: 18)
          .accessibilityHidden(true)
      }
      // The drawer’s own background: invisible in the list, it gives the
      // context menu’s lifted preview a surface.
      .background(Color(.systemBackground), in: .rect(cornerRadius: DrawerMetrics.rowCornerRadius))
      .contentShape(.contextMenuPreview, .rect(cornerRadius: DrawerMetrics.rowCornerRadius))
    }
    .buttonStyle(.plain)
    .contextMenu {
      Button("Hide", systemImage: "eye.slash", action: onHide)
    }
    .accessibilityLabel("What’s New")
    .accessibilityAction(named: "Hide", onHide)
    .accessibilityIdentifier("drawer-whats-new")
  }
}
