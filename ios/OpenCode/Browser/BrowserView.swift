import ComposableArchitecture
import SwiftUI
import UIKit
import WebKit

enum BrowserMetrics {
  /// The controls, like the session header's.
  static let controlSize: CGFloat = 44
  /// The back button's row at the top, where the session header's sits.
  static let headerClearance: CGFloat = TranscriptMetrics.clustered + controlSize + 8
  /// The bottom bar's height.
  static let barHeight: CGFloat = 52
}

/// The page pushed over the session (D-40, Push In): the web view edge to
/// edge, a glass back button where the drawer button sits, and a Liquid
/// Glass bar at the bottom (the page's back and forward, its title and host,
/// Share, Safari, and Ask). Ask raises a composer over the bar; the question
/// goes to the session with the page attached, and a capsule shows the
/// reply's progress. Going back from the first page closes it: the back
/// button, the stack's back swipe (the web view's own edge swipe goes back
/// through its history first), or VoiceOver's escape.
struct BrowserPage: View {
  let store: StoreOf<BrowserFeature>
  var replyStatus: () -> BrowserReplyStatus? = { nil }
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @FocusState private var askFocused: Bool
  @State private var bottomHeight: CGFloat = BrowserMetrics.barHeight
  /// The visit as it was last open: closing clears the store at once, while
  /// the page still slides off the stack showing it.
  @State private var closingSnapshot: BrowserFeature.State.Snapshot?

  init(
    store: StoreOf<BrowserFeature>,
    replyStatus: @escaping () -> BrowserReplyStatus? = { nil }
  ) {
    self.store = store
    self.replyStatus = replyStatus
    _closingSnapshot = State(initialValue: store.snapshot)
  }

  /// The page's place in the session's stack: stable for one visit, and
  /// never a detail's identity (small positive or negative numbers).
  static func stackID(_ pageID: UUID) -> Int {
    let bytes = pageID.uuid
    let value = [bytes.0, bytes.1, bytes.2, bytes.3, bytes.4, bytes.5, bytes.6, bytes.7]
      .reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    return Int(bitPattern: UInt(value | 1 << 62))
  }

  var body: some View {
    let page = BrowserFeature.State.Snapshot.displayed(live: store.snapshot, closing: closingSnapshot)
    let isAsking = page?.isAsking == true
    let status = replyStatus()
    GeometryReader { proxy in
      ZStack(alignment: .top) {
        Color(.systemBackground)
        if let page {
          BrowserWebViewHost(
            pageID: page.pageID,
            url: page.openedURL,
            insets: UIEdgeInsets(
              top: proxy.safeAreaInsets.top + BrowserMetrics.headerClearance,
              left: proxy.safeAreaInsets.leading,
              bottom: proxy.safeAreaInsets.bottom + bottomHeight + 8,
              right: proxy.safeAreaInsets.trailing
            ),
            onEvent: { store.send($0) }
          )
        }
        // Legibility behind the status bar and the back button, like the
        // session header's wash.
        LinearGradient(
          stops: [
            .init(color: Color(.systemBackground), location: 0),
            .init(color: Color(.systemBackground).opacity(0.85), location: 0.5),
            .init(color: Color(.systemBackground).opacity(0), location: 1),
          ],
          startPoint: .top, endPoint: .bottom
        )
        .frame(height: proxy.safeAreaInsets.top + BrowserMetrics.headerClearance)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      }
      .ignoresSafeArea()
    }
    // The bar and Ask rise with the keyboard; the page stays put beneath.
    .overlay(alignment: .topLeading) {
      backToSession
        .padding(.leading, 12)
        .windowControlsClearance()
        .padding(.top, TranscriptMetrics.clustered)
    }
    .overlay(alignment: .bottom) {
      VStack(alignment: .leading, spacing: 10) {
        if let status, !isAsking {
          replyCapsule(status)
            .transition(appear)
        }
        if let page, page.isAsking {
          askComposer(page)
            .transition(appear)
        }
        bar(page)
      }
      .padding(.horizontal, 16)
      .padding(.bottom, 4)
      .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bottomHeight = $0 }
      // Ask and the reply capsule rise as panels and fold away on
      // `panelClose`; the capsule resizes in place on `layout` as the reply
      // moves on (the inner modifier wins when both change).
      .animation(Motion.panelOpen.animation(isAsking ? .enter : .exit, reduceMotion: reduceMotion), value: isAsking)
      .animation(Motion.panelOpen.animation(status != nil ? .enter : .exit, reduceMotion: reduceMotion), value: status != nil)
      .animation(Motion.layout.animation(reduceMotion: reduceMotion), value: status)
    }
    .onChange(of: store.snapshot, initial: true) { _, snapshot in
      if let snapshot { closingSnapshot = snapshot }
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("browser")
    // VoiceOver's escape puts Ask away first, then goes back to the session.
    .accessibilityAction(.escape) {
      if store.isAsking { store.send(.askDismissed) } else { close() }
    }
  }

  private var appear: AnyTransition {
    reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity)
  }

  private func close() {
    guard store.isOpen else { return }
    askFocused = false
    store.send(.closeTapped)
  }

  /// Where the drawer button sits on the session: back to it.
  private var backToSession: some View {
    Button(action: close) {
      Image(systemName: "chevron.backward")
        .font(.body.weight(.semibold))
        .foregroundStyle(.primary)
        .openCodeGlassCircle(BrowserMetrics.controlSize)
    }
    .buttonStyle(.plain)
    .keyboardShortcut("[", modifiers: .command)
    .accessibilityLabel("Back to Session")
    .accessibilityIdentifier("browser-pop")
  }

  // MARK: The bar

  private func bar(_ page: BrowserFeature.State.Snapshot?) -> some View {
    HStack(spacing: 8) {
      HStack(spacing: 0) {
        barButton("chevron.left", label: "Back", identifier: "browser-back", enabled: page?.canGoBack == true) {
          store.send(.backTapped)
        }
        barButton("chevron.right", label: "Forward", identifier: "browser-forward", enabled: page?.canGoForward == true) {
          store.send(.forwardTapped)
        }
        address(page)
        if let url = page?.url {
          ShareLink(item: url) {
            Image(systemName: "square.and.arrow.up")
              .font(.body.weight(.medium))
              .frame(width: BrowserMetrics.controlSize, height: BrowserMetrics.controlSize)
              .contentShape(.rect)
          }
          .tint(.primary)
          .accessibilityLabel("Share")
          .accessibilityIdentifier("browser-share")
          barButton("safari", label: "Open in Safari", identifier: "browser-safari", enabled: true) {
            store.send(.safariTapped)
          }
        }
      }
      .padding(.horizontal, 4)
      .frame(height: BrowserMetrics.barHeight)
      .openCodeGlass(in: .capsule)
      let isAsking = page?.isAsking == true
      Button {
        guard store.isOpen else { return }
        store.send(store.isAsking ? .askDismissed : .askTapped)
      } label: {
        Image(systemName: isAsking ? "xmark" : "text.bubble")
          .font(.body.weight(.semibold))
          .foregroundStyle(.primary)
          .contentTransition(.symbolEffect(.replace))
          .openCodeGlassCircle(BrowserMetrics.barHeight)
      }
      .buttonStyle(.plain)
      .accessibilityLabel(isAsking ? "Cancel" : "Ask About This Page")
      .accessibilityIdentifier("browser-ask")
    }
  }

  private func barButton(
    _ systemImage: String, label: String, identifier: String, enabled: Bool, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: systemImage)
        .font(.body.weight(.medium))
        .foregroundStyle(enabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
        .frame(width: BrowserMetrics.controlSize, height: BrowserMetrics.controlSize)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .disabled(!enabled)
    .accessibilityLabel(label)
    .accessibilityIdentifier(identifier)
  }

  /// The page's title over its host; a tap scrolls to the top.
  private func address(_ page: BrowserFeature.State.Snapshot?) -> some View {
    Button {
      store.send(.addressTapped)
    } label: {
      VStack(spacing: 1) {
        Text(page?.displayTitle ?? "")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.primary)
          .lineLimit(1)
        HStack(spacing: 3) {
          if page?.isLoading == true {
            ProgressView().controlSize(.mini)
          } else if page?.url.scheme == "https" {
            Image(systemName: "lock.fill").imageScale(.small)
          }
          Text(page?.host ?? "").lineLimit(1).truncationMode(.middle)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, minHeight: BrowserMetrics.controlSize)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(page?.displayTitle ?? "")
    .accessibilityValue(page?.url.absoluteString ?? "")
    .accessibilityHint("Scrolls to the top of the page")
    .accessibilityAddTraits(.isButton)
    .accessibilityIdentifier("browser-address")
  }

  // MARK: Ask

  private func askComposer(_ page: BrowserFeature.State.Snapshot) -> some View {
    HStack(alignment: .bottom, spacing: 8) {
      TextField("Ask about this page", text: Binding(
        get: { page.askDraft },
        set: { text in
          guard store.isOpen else { return }
          // A vertical field's Send key types a newline: that's Send.
          if text == page.askDraft + "\n" { send() } else { store.send(.askDraftChanged(text)) }
        }
      ), axis: .vertical)
        .lineLimit(1...5)
        .focused($askFocused)
        .submitLabel(.send)
        .onSubmit(send)
        .padding(.vertical, 11)
        .padding(.leading, 16)
        .accessibilityIdentifier("browser-ask-field")
      Button(action: send) {
        Image(systemName: "arrow.up")
          .font(.body.weight(.semibold))
          .foregroundStyle(Color(.systemBackground))
          .frame(width: 34, height: 34)
          .background(page.canSendAsk ? Color.primary : Color.secondary.opacity(0.4), in: .circle)
          .openCodeTapTarget(minSize: BrowserMetrics.controlSize)
      }
      .buttonStyle(.plain)
      .disabled(!page.canSendAsk)
      .accessibilityLabel("Send")
      .accessibilityIdentifier("browser-ask-send")
      .padding(.trailing, 2)
    }
    .frame(minHeight: BrowserMetrics.barHeight)
    .openCodeGlass(in: .rect(cornerRadius: BrowserMetrics.barHeight / 2))
    .onAppear { if store.isOpen { askFocused = true } }
  }

  private func send() {
    guard store.canSendAsk else { return }
    askFocused = false
    store.send(.askSent)
  }

  /// What the agent is doing with the question asked here; once its reply
  /// lands, a tap goes back to the session to read it.
  private func replyCapsule(_ status: BrowserReplyStatus) -> some View {
    let goesBack = status.goesBack
    let label = switch status {
    case .ready: "Reply ready"
    case .needsInput: "Needs your input"
    case .working: "Working"
    }
    return Button {
      if goesBack { close() }
    } label: {
      Group {
        switch status {
        case .working, .needsInput:
          WorkingIndicator(activity: WorkingActivity(needsInput: status == .needsInput))
            .font(.subheadline.weight(.medium))
        case .ready:
          HStack(spacing: 6) {
            Image(systemName: "text.bubble")
              .foregroundStyle(.secondary)
              .accessibilityHidden(true)
            Text("Reply ready").fontWeight(.semibold)
            Text("· Back to read it").foregroundStyle(.secondary)
          }
          .font(.subheadline)
        }
      }
      .lineLimit(1)
      .padding(.horizontal, 14)
      .frame(minHeight: BrowserMetrics.controlSize)
      .openCodeGlass(in: .capsule, interactive: goesBack)
      .openCodeTapTarget(minSize: BrowserMetrics.controlSize)
    }
    .buttonStyle(.plain)
    .allowsHitTesting(goesBack)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(label)
    .accessibilityHint(goesBack ? "Goes back to the session" : "")
    .accessibilityAddTraits(goesBack ? .isButton : [])
    .accessibilityIdentifier("browser-reply")
  }
}

/// Hosts the page's `WKWebView` from `BrowserWebViews`, which outlives this
/// view, so a rebuilt page keeps its history and scroll position.
struct BrowserWebViewHost: UIViewRepresentable {
  let pageID: UUID
  let url: URL
  /// The back button above and the bar below; fixed and sticky page
  /// elements stay clear of them.
  let insets: UIEdgeInsets
  let onEvent: (BrowserFeature.Action) -> Void

  final class Coordinator {
    var pageID: UUID
    init(pageID: UUID) { self.pageID = pageID }
  }

  func makeCoordinator() -> Coordinator { Coordinator(pageID: pageID) }

  func makeUIView(context: Context) -> BrowserPageContainer {
    let container = BrowserPageContainer()
    mount(in: container)
    return container
  }

  func updateUIView(_ container: BrowserPageContainer, context: Context) {
    if context.coordinator.pageID != pageID {
      BrowserWebViews.shared.setEventHandler(context.coordinator.pageID, nil)
      context.coordinator.pageID = pageID
      mount(in: container)
      if let sceneID = container.window?.windowScene?.session.persistentIdentifier {
        let onEvent = onEvent
        Task { @MainActor in onEvent(.sceneChanged(sceneID)) }
      }
      return
    }
    applyInsets(to: container.webView)
    bindCallbacks(to: container)
  }

  private func mount(in container: BrowserPageContainer) {
    let pages = BrowserWebViews.shared
    let webView = pages.webView(for: pageID, url: url)
    if webView.superview !== container {
      container.subviews.forEach { $0.removeFromSuperview() }
      webView.frame = container.bounds
      webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      container.addSubview(webView)
    }
    applyInsets(to: webView)
    bindCallbacks(to: container)
  }

  private func bindCallbacks(to container: BrowserPageContainer) {
    let pageID = pageID
    let onEvent = onEvent
    BrowserWebViews.shared.setEventHandler(pageID, onEvent)
    BrowserWebViews.shared.noteScene(pageID, sceneID: container.window?.windowScene?.session.persistentIdentifier)
    container.onWindowSceneChanged = { sceneID in
      BrowserWebViews.shared.noteScene(pageID, sceneID: sceneID)
      Task { @MainActor in onEvent(.sceneChanged(sceneID)) }
    }
  }

  private func applyInsets(to webView: WKWebView?) {
    guard let webView else { return }
    let obscured = Self.obscuredInsets(insets)
    if webView.obscuredContentInsets != obscured { webView.obscuredContentInsets = obscured }
  }

  /// WebKit raises on a negative obscured inset, and mid-rotation or
  /// mid-drawer-slide the safe area can briefly report one.
  static func obscuredInsets(_ insets: UIEdgeInsets) -> UIEdgeInsets {
    UIEdgeInsets(
      top: max(0, insets.top),
      left: max(0, insets.left),
      bottom: max(0, insets.bottom),
      right: max(0, insets.right)
    )
  }

  /// Off screen, the page plays nothing and keeps nothing of the screen,
  /// not even its store.
  static func dismantleUIView(_ container: BrowserPageContainer, coordinator: Coordinator) {
    container.onWindowSceneChanged = nil
    container.subviews.forEach { $0.removeFromSuperview() }
    BrowserWebViews.shared.pauseMedia(coordinator.pageID)
    BrowserWebViews.shared.setEventHandler(coordinator.pageID, nil)
  }
}

/// Holds the page's web view and its back swipe. While the page has history
/// to go back through, a rightward drag (from the edge, or anywhere under
/// `BackSwipeRules`) slides the page away and goes back a page, which slides
/// in from beneath; the session's stack pan stands aside meanwhile
/// (`SessionStackPage.yieldsBackSwipe`). From the first page the stack's pan
/// takes the same drag and pops back to the session, so there's only ever one
/// back gesture.
final class BrowserPageContainer: UIView {
  var onWindowSceneChanged: ((String?) -> Void)?
  private lazy var pan: BackPanGestureRecognizer = {
    let pan = BackPanGestureRecognizer(target: self, action: #selector(panned(_:)))
    pan.isActive = { [weak self] in self?.webView?.canGoBack == true }
    return pan
  }()
  private let spring = BackSwipeSpring()
  private var offset: CGFloat = 0
  private var dragStart: CGFloat = 0
  /// A committed back still sliding away: a new touch lands it at once.
  private var pendingBack = false

  init() {
    super.init(frame: .zero)
    backgroundColor = .clear
    clipsToBounds = true
    addGestureRecognizer(pan)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  fileprivate var webView: WKWebView? { subviews.first as? WKWebView }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if let sceneID = window?.windowScene?.session.persistentIdentifier {
      onWindowSceneChanged?(sceneID)
    }
  }

  @objc private func panned(_ pan: BackPanGestureRecognizer) {
    let width = bounds.width
    guard width > 0 else { return }
    switch pan.state {
    case .began:
      spring.stop()
      if pendingBack {
        pendingBack = false
        move(to: 0)
        arrive()
      }
      dragStart = offset
      move(to: dragStart + pan.fingerTranslation)
    case .changed:
      move(to: dragStart + pan.fingerTranslation)
    case .ended, .cancelled, .failed:
      let velocity = pan.state == .ended ? pan.velocity(in: self).x : 0
      let goesBack = pan.state == .ended && BackSwipeSpring.goesBack(offset: offset, width: width, velocity: velocity)
      if MotionReduce.isEnabled {
        // No slide: going back cross-fades in `arrive`; staying eases the
        // finger's offset home on `Motion.reduced` rather than jumping.
        if goesBack {
          move(to: 0)
          arrive()
        } else {
          Motion.release.animate(reduceMotion: true) { self.move(to: 0) }
        }
        return
      }
      pendingBack = goesBack
      spring.run(from: offset, to: goesBack ? width : 0, velocity: velocity, bounds: 0...width, step: { [weak self] in
        self?.move(to: $0)
      }, settled: { [weak self] in
        guard let self, self.pendingBack else { return }
        self.pendingBack = false
        self.arrive()
      })
    default:
      break
    }
  }

  private func move(to position: CGFloat) {
    offset = min(max(position, 0), bounds.width)
    webView?.transform = offset == 0 ? .identity : CGAffineTransform(translationX: offset, y: 0)
  }

  /// The page before comes in from beneath, as a pop reveals its parent.
  private func arrive() {
    guard let webView else { return }
    webView.goBack()
    offset = 0
    let reduceMotion = MotionReduce.isEnabled
    if reduceMotion {
      webView.alpha = 0.4
    } else {
      webView.transform = CGAffineTransform(translationX: -bounds.width * SessionPageStack.parallax, y: 0)
      webView.alpha = 0.6
    }
    Motion.release.animate(reduceMotion: reduceMotion) {
      webView.transform = .identity
      webView.alpha = 1
    }
  }
}
