import SwiftUI
import UIKit

/// The menu overlaps the software keyboard without changing its responder.
/// UIKit's remote keyboard is composited above app windows, regardless of level.
struct PlusMenuGlassSurface: View {
  let anchors: AttachmentMenuAnchors
  let isOpen: Bool
  var handsOff = false
  let items: [AttachmentMenuItem]
  let highlighted: AttachmentMenuItem?
  let onChoose: (AttachmentMenuItem) -> Void
  let onPaste: ([NSItemProvider]) -> Void
  let onDismiss: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  var body: some View {
    GeometryReader { proxy in
      let origin = proxy.frame(in: .named(AttachmentMenuAnchors.space)).origin
      PlusMenuWindowBridge(
        menu: anchors.menu.offsetBy(dx: -origin.x, dy: -origin.y),
        seed: anchors.seed.offsetBy(dx: -origin.x, dy: -origin.y),
        isOpen: isOpen, handsOff: handsOff, items: items,
        buttonCenterX: anchors.buttonCenterXInMenu, highlighted: highlighted,
        reduceMotion: reduceMotion, colorScheme: colorScheme, dynamicTypeSize: dynamicTypeSize,
        onChoose: onChoose, onPaste: onPaste, onDismiss: onDismiss
      )
      // A remote-keyboard window only receives touches in the keyboard region.
      // Keep an app-window scrim as well, covering the header and composer.
      if isOpen && !handsOff {
        Color.clear
          .contentShape(.rect)
          .onTapGesture(perform: onDismiss)
          .excludedFromDrawerPan(isEnabled: true)
          .accessibilityHidden(true)
      }
    }
    .ignoresSafeArea()
    .allowsHitTesting(isOpen && !handsOff)
    .accessibilityHidden(true)
  }
}

/// What of a morph crosses into the keyboard's region, drawn on the keyboard's
/// own surface, under the + menu's: the keys composite above app windows, so a
/// morph between the menu (which overlaps them) and a sheet resting on them
/// lost its foot there. `content` is a second copy of the morph, observing the
/// same `ComposerMorph`, so it runs the same springs; it shows only below the
/// keyboard's top, and touches and accessibility stay with the app's copy.
/// Without the guarded keyboard surface, the menu sits above the keys instead.
///
/// `drawsWhole`: `content` is the only copy, drawn whole over the keys, which
/// stay up untouched beneath it, and it takes the touches and accessibility
/// there (a sibling over the keys in their own window hit-tests first).
struct KeyboardBandSurface<Content: View>: View {
  let isActive: Bool
  var drawsWhole = false
  /// Drawn whole, it covers the screen and its host takes every touch there,
  /// whatever its content takes, so only while that content does: never
  /// while it folds away over the transcript (p282).
  var takesTouches: Bool
  @ViewBuilder let content: () -> Content

  /// The guarded keyboard window is up (`PrivateAPI`'s kill switch off).
  static func canDrawWhole(on screen: UIScreen?) -> Bool {
    PrivateAPI.remoteKeyboardWindow(on: screen) != nil
  }
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @State private var lifetime = KeyboardBandLifetime()

  var body: some View {
    GeometryReader { proxy in
      KeyboardBandBridge(
        isActive: isActive, drawsWhole: drawsWhole, takesTouches: takesTouches,
        origin: proxy.frame(in: .named(AttachmentMenuAnchors.space)).origin,
        content: isActive ? AnyView(content()) : AnyView(EmptyView()),
        colorScheme: colorScheme, dynamicTypeSize: dynamicTypeSize,
        lifetime: lifetime
      )
    }
    .onDisappear { lifetime.end() }
    .ignoresSafeArea()
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

/// Takes the keys' host down when its scene goes to the background or its
/// surface disappears: keyboard notifications and dismantling aren't promised
/// then, and a host left on the keyboard's window stays mounted over the keys.
/// The next update while it's still wanted puts it back.
@MainActor
final class KeyboardBandLifetime {
  /// Set by the host's owner; observing starts with the first one.
  var retire: (() -> Void)? {
    didSet { if retire != nil { observe() } }
  }
  /// The host's scene: another scene going to the background leaves it be.
  weak var scene: UIScene?
  private let center: NotificationCenter
  private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

  init(center: NotificationCenter = .default) {
    self.center = center
  }

  // `@State` builds a throwaway one on every re-render (swiftlang/swift#88036;
  // see ConnectionMonitor).
  nonisolated deinit {
    for observer in observers { center.removeObserver(observer) }
  }

  func end() { retire?() }

  private func observe() {
    guard observers.isEmpty else { return }
    observers = [UIScene.didEnterBackgroundNotification, UIScene.didDisconnectNotification].map { name in
      center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
        let object = (note.object as AnyObject?).map(ObjectIdentifier.init)
        MainActor.assumeIsolated {
          guard let self, self.scene == nil || object == self.scene.map(ObjectIdentifier.init) else { return }
          self.end()
        }
      }
    }
  }
}

struct KeyboardBandBridge: UIViewRepresentable {
  let isActive: Bool
  let drawsWhole: Bool
  let takesTouches: Bool
  /// The bridge's origin in the session's named space.
  let origin: CGPoint
  let content: AnyView
  let colorScheme: ColorScheme
  let dynamicTypeSize: DynamicTypeSize
  let lifetime: KeyboardBandLifetime

  /// Its host fills the keys' window, the whole screen, and a hosting view
  /// takes every touch in its bounds, even where its content takes none.
  var takesTouchesOverKeys: Bool { isActive && drawsWhole && takesTouches }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeUIView(context: Context) -> Anchor {
    let view = Anchor()
    view.isUserInteractionEnabled = false
    view.moved = { [weak coordinator = context.coordinator] view in coordinator?.update(from: view) }
    lifetime.retire = { [weak coordinator = context.coordinator] in coordinator?.retire() }
    return view
  }

  func updateUIView(_ view: Anchor, context: Context) {
    context.coordinator.latest = self
    context.coordinator.update(from: view, transaction: context.transaction)
  }

  static func dismantleUIView(_ view: Anchor, coordinator: Coordinator) {
    view.moved = nil
    coordinator.retire()
  }

  final class Anchor: UIView {
    var moved: ((Anchor) -> Void)?
    override func didMoveToWindow() { super.didMoveToWindow(); moved?(self) }
  }

  final class Coordinator {
    var latest: KeyboardBandBridge?
    private var host: UIHostingController<AnyView>?
    private weak var anchor: UIView?
    var keyboardWindow: (UIScreen?) -> UIView? = { PrivateAPI.remoteKeyboardWindow(on: $0) }
    var keyboardFrame: () -> CGRect? = { DockedKeyboard.frameInScreen }
    lazy var touchRecovery = TouchRecovery(owner: .keyboardComposer, inspect: { [weak self] in
      guard let self, let host, host.view.isUserInteractionEnabled else { return nil }
      guard let anchor, anchor.window != nil else { return .init(.detached, host) }
      guard TouchRecovery.active(anchor) else { return nil }
      if latest?.takesTouchesOverKeys != true { return .init(.closed, host) }
      if host.view.superview !== keyboardWindow(anchor.window?.screen) { return .init(.migrated, host) }
      return nil
    }, release: { [weak self] in self?.retire() })
    private var drewWhole = false
    private var rootPending = false

    func update(from anchor: UIView, transaction: Transaction = Transaction()) {
      self.anchor = anchor
      _ = touchRecovery
      guard let latest, latest.isActive, let scene = anchor.window?.windowScene,
            latest.drawsWhole || (!UIAccessibility.isVoiceOverRunning && !UIAccessibility.isSwitchControlRunning),
            let keyboardFrame = self.keyboardFrame(),
            keyboardFrame.height > 0, keyboardFrame.minY < scene.screen.bounds.maxY - 1 else { return retire() }
      latest.lifetime.scene = scene
      let current = keyboardWindow(scene.screen)
      if let host, host.view.window == nil || host.view.window?.isHidden == true
        || (current != nil && host.view.superview !== current) { retire() }
      if host == nil {
        // Made while the morph is closed (as the menu opens), so its springs
        // start here on the same changes as the app's copy.
        guard let keyboard = current else { return }
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        // Over the keys, clipped to them by its own bounds rather than a
        // SwiftUI mask, which drew the whole morph offscreen each frame. It
        // draws nothing while the menu's own glass shows.
        host.view.clipsToBounds = true
        keyboard.addSubview(host.view)
        self.host = host
      }
      guard let host, let keys = host.view.superview else { return }
      host.overrideUserInterfaceStyle = latest.colorScheme == .dark ? .dark : .light
      // UIKit restacks the keys as they change; stay over them.
      keys.bringSubviewToFront(host.view)
      // The keys' window belongs to another scene: converting from the app
      // scene's screen space gives infinity there. It fills the screen, so
      // its own space is the screen's.
      let keyboardTop = latest.drawsWhole ? 0 : keys.convert(keyboardFrame.origin, from: nil).y
      let band = CGRect(x: 0, y: keyboardTop, width: keys.bounds.width, height: max(0, keys.bounds.height - keyboardTop))
      if host.view.frame != band { host.view.frame = band }
      host.view.isUserInteractionEnabled = latest.takesTouchesOverKeys
      host.view.accessibilityElementsHidden = !latest.drawsWhole
      // VoiceOver stays in it rather than reaching the keys beneath.
      host.view.accessibilityViewIsModal = latest.drawsWhole
      let wasWhole = drewWhole
      drewWhole = latest.drawsWhole
      // A new root re-renders the host at once, in its own transaction: set
      // without animation in the same turn as Back's fold, the whole sheet
      // snapped to where it lands. Those updates wait a turn, after the
      // host has drawn the spring's start.
      if wasWhole, latest.drawsWhole, transaction.animation == nil {
        guard !rootPending else { return }
        rootPending = true
        DispatchQueue.main.async { [weak self, weak anchor] in
          guard let self, let anchor else { return }
          self.rootPending = false
          guard let latest = self.latest, latest.drawsWhole, let host = self.host else { return }
          self.setRoot(of: host, from: anchor, latest: latest, transaction: Transaction())
        }
        return
      }
      setRoot(of: host, from: anchor, latest: latest, transaction: transaction)
    }

    private func setRoot(of host: UIHostingController<AnyView>, from anchor: UIView, latest: KeyboardBandBridge, transaction: Transaction) {
      let named = anchor.convert(CGPoint(x: -latest.origin.x, y: -latest.origin.y), to: host.view)
      let area = anchor.convert(anchor.bounds, to: host.view)
      let content = latest.content
      // In the change's transaction: the whole sheet drawn here folds on
      // Back's spring rather than snapping to where it lands.
      withTransaction(transaction) { host.rootView = AnyView(
        // The session's named space at its place on screen, and the morph
        // over the same area as the app's copy, so both lay out alike.
        Color.clear
          .frame(width: 0, height: 0)
          .overlay(alignment: .topLeading) {
            content
              .frame(width: area.width, height: area.height, alignment: .topLeading)
              .offset(x: area.minX - named.x, y: area.minY - named.y)
          }
          .coordinateSpace(.named(AttachmentMenuAnchors.space))
          .offset(x: named.x, y: named.y)
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
          .ignoresSafeArea()
          .allowsHitTesting(latest.drawsWhole)
          .environment(\.dynamicTypeSize, latest.dynamicTypeSize)
          .modifier(LabReduceMotion())
      ) }
    }

    func retire() {
      drewWhole = false
      host?.view.isUserInteractionEnabled = false
      host?.view.removeFromSuperview()
      host = nil
    }
  }
}

/// Hosts outside the app's hierarchy don't inherit its environment, so the
/// lab's forced Reduce Motion (`-lab-reduce-motion`) reaches them here.
private struct LabReduceMotion: ViewModifier {
  func body(content: Content) -> some View {
    #if DEBUG
    let reduces = OpenCodeLab.reducesMotion
    content.transformEnvironment(\._accessibilityReduceMotion) { if reduces { $0 = true } }
    #else
    content
    #endif
  }
}

struct PlusMenuWindowBridge: UIViewRepresentable {
  let menu: CGRect
  let seed: CGRect
  let isOpen: Bool
  let handsOff: Bool
  let items: [AttachmentMenuItem]
  let buttonCenterX: CGFloat
  let highlighted: AttachmentMenuItem?
  let reduceMotion: Bool
  let colorScheme: ColorScheme
  let dynamicTypeSize: DynamicTypeSize
  let onChoose: (AttachmentMenuItem) -> Void
  let onPaste: ([NSItemProvider]) -> Void
  let onDismiss: () -> Void

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeUIView(context: Context) -> Anchor {
    let view = Anchor()
    view.isUserInteractionEnabled = false
    view.moved = { [weak coordinator = context.coordinator] view in coordinator?.update(from: view) }
    return view
  }

  func updateUIView(_ view: Anchor, context: Context) {
    context.coordinator.latest = self
    context.coordinator.update(from: view)
  }

  static func dismantleUIView(_ view: Anchor, coordinator: Coordinator) {
    view.moved = nil
    coordinator.retire()
  }

  final class Anchor: UIView {
    var moved: ((Anchor) -> Void)?
    override func didMoveToWindow() { super.didMoveToWindow(); moved?(self) }
    override func layoutSubviews() { super.layoutSubviews(); moved?(self) }
  }

  final class Window: UIWindow {
    override var canBecomeKey: Bool { false }
  }

  final class Host: UIHostingController<AnyView> {
    override var childForStatusBarStyle: UIViewController? { nil }
    override var childForStatusBarHidden: UIViewController? { nil }
  }

  final class Coordinator {
    var latest: PlusMenuWindowBridge?
    private var window: Window?
    private var host: Host?
    private weak var keyboardSurface: UIView?
    /// The photo sheet took the menu's glass; Back lands it on the menu again.
    private var handedOff = false
    private var hostResumes = false
    private var keyboardHides: NSObjectProtocol?
    private weak var source: Anchor?
    private weak var sourceScene: UIWindowScene?
    private let lifetime: KeyboardBandLifetime
    private let center: NotificationCenter
    var keyboardWindow: (UIScreen?) -> UIView? = { PrivateAPI.remoteKeyboardWindow(on: $0) }
    var keyboardFrame: () -> CGRect? = { DockedKeyboard.frameInScreen }
    lazy var touchRecovery = TouchRecovery(owner: .plusMenu, inspect: { [weak self] in
      guard let self, let host, host.view.isUserInteractionEnabled, window?.isUserInteractionEnabled != false else { return nil }
      guard let source, source.window != nil else { return .init(.detached, host) }
      guard TouchRecovery.active(source) else { return nil }
      if latest?.isOpen != true || latest?.handsOff == true { return .init(.closed, host) }
      if let keyboardSurface, keyboardSurface !== keyboardWindow(source.window?.screen) {
        return .init(.migrated, host)
      }
      if TouchRecovery.invisible(host.view) { return .init(.invisible, host) }
      return nil
    }, release: { [weak self] in self?.retire() })

    init(center: NotificationCenter = .default) {
      self.center = center
      lifetime = KeyboardBandLifetime(center: center)
      lifetime.retire = { [weak self] in self?.retire() }
      // Picking Camera or Files (or a slide-release onto them) can take the
      // keyboard away mid-collapse, and the host drawn on it went with it
      // (Kit: “that kind of just disappears”). Move to our own window first.
      keyboardHides = center.addObserver(
        forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.leaveKeyboard() }
      }
    }

    isolated deinit {
      if let keyboardHides { center.removeObserver(keyboardHides) }
    }

    func leaveKeyboard() {
      guard let host, keyboardSurface != nil else { return }
      guard let scene = sourceScene, source?.window?.windowScene === scene,
            latest?.handsOff != true else { return retire() }
      #if DEBUG
      ComposerMorphTrace.mark("plus-menu", "left-keyboard")
      #endif
      host.view.removeFromSuperview()
      keyboardSurface = nil
      installWindow(for: host, on: scene)
      window?.isUserInteractionEnabled = latest?.isOpen == true
    }

    private func installWindow(for host: Host, on scene: UIWindowScene) {
      let window = Window(windowScene: scene)
      window.windowLevel = .alert + 1
      window.backgroundColor = .clear
      window.rootViewController = host
      self.window = window
      window.isHidden = false
    }

    func update(from source: Anchor) {
      self.source = source
      _ = touchRecovery
      guard let latest else { retire(); return }
      if latest.handsOff { handedOff = true; retire(); return }
      // Touch ownership follows intent, even during a zero-sized layout or
      // after the anchor leaves its window. Waiting for geometry here strands
      // a full-screen interceptor over the transcript.
      host?.view.isUserInteractionEnabled = latest.isOpen
      window?.isUserInteractionEnabled = latest.isOpen
      guard let scene = source.window?.windowScene else {
        if host != nil { AppLog.app.error("transcript_touch_recovered owner=plus_menu reason=detached_anchor") }
        retire()
        return
      }
      if let sourceScene, sourceScene !== scene { retire() }
      sourceScene = scene
      lifetime.scene = scene
      // A full-screen cover (the camera) tears the keyboard down under the
      // host mid-close: its completion never fires, and reusing it would draw
      // every later menu nowhere. Start over.
      if let host, host.view.window == nil { retire() }
      // The keys moved to another keyboard window: start over on the new one.
      if let keyboardSurface, let keys = keyboardWindow(scene.screen), keyboardSurface !== keys { retire() }
      if !latest.isOpen, host == nil { handedOff = false }
      guard latest.isOpen || host != nil else { return }
      guard latest.menu.width > 0, source.bounds.width > 0 else {
        if !latest.isOpen, host != nil {
          AppLog.app.error("transcript_touch_recovered owner=plus_menu reason=closed_without_geometry")
          retire()
        }
        return
      }
      let keyboardFrame = self.keyboardFrame().flatMap { frame in
        frame.height > 0 && frame.minY < scene.screen.bounds.maxY - 1 ? frame : nil
      }
      let created = host == nil
      if host == nil {
        let host = Host(rootView: AnyView(EmptyView()))
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        self.host = host
        // Back from the photo sheet: take over its fold already open rather
        // than growing from the + again (Kit: "a jump right after that").
        hostResumes = handedOff
        handedOff = false
        if keyboardFrame != nil,
           !UIAccessibility.isVoiceOverRunning, !UIAccessibility.isSwitchControlRunning,
           let keyboard = keyboardWindow(scene.screen) {
          // Reuse the drawer's guarded lookup and kill switch. A sibling of the
          // remote keys can both draw and receive touches over them.
          keyboardSurface = keyboard
          keyboard.addSubview(host.view)
          host.view.frame = keyboard.bounds
          host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        } else {
          installWindow(for: host, on: scene)
        }
      }
      guard let host else { return }
      host.overrideUserInterfaceStyle = latest.colorScheme == .dark ? .dark : .light
      keyboardSurface?.bringSubviewToFront(host.view)
      let proposed = source.convert(latest.menu, to: host.view)
      let keyboardTop = keyboardFrame.map { host.view.convert($0, from: scene.screen.coordinateSpace).minY }
      let menu = PlusMenuPlacement.visibleMenu(proposed, keyboardTop: keyboardTop, coversKeyboard: keyboardSurface != nil)
      let root = PlusMenuWindowContent(
        menu: menu, seed: source.convert(latest.seed, to: host.view),
        isOpen: latest.isOpen, resumes: hostResumes, items: latest.items, buttonCenterX: latest.buttonCenterX,
        highlighted: latest.highlighted, reduceMotion: latest.reduceMotion,
        onChoose: latest.onChoose, onPaste: latest.onPaste, onDismiss: latest.onDismiss,
        onRetired: { [weak self] in
          guard let self, self.latest?.isOpen != true else { return }
          self.retire()
        }
      )
      host.rootView = AnyView(root.environment(\.dynamicTypeSize, latest.dynamicTypeSize))
      host.view.isUserInteractionEnabled = latest.isOpen
      window?.isUserInteractionEnabled = latest.isOpen
      // Taking the photo sheet's glass back: draw in this commit, the one
      // that hides the sheet, so the two glasses never stack (a brighter
      // flash) and never leave a gap.
      if created, hostResumes {
        window?.layoutIfNeeded()
        host.view.layoutIfNeeded()
      }
    }

    func retire() {
      hostResumes = false
      host?.view.isUserInteractionEnabled = false
      host?.view.removeFromSuperview()
      keyboardSurface = nil
      window?.isHidden = true
      window?.rootViewController = nil
      host = nil
      window = nil
    }
  }
}

private struct PlusMenuWindowContent: View {
  let menu: CGRect
  let seed: CGRect
  let isOpen: Bool
  let resumes: Bool
  let items: [AttachmentMenuItem]
  let buttonCenterX: CGFloat
  let highlighted: AttachmentMenuItem?
  let reduceMotion: Bool
  let onChoose: (AttachmentMenuItem) -> Void
  let onPaste: ([NSItemProvider]) -> Void
  let onDismiss: () -> Void
  let onRetired: () -> Void
  @State private var expanded: Bool
  @State private var folding = false
  /// The collapsed glass has reached the + and is leaving.
  @State private var glassGone = false
  @State private var generation = 0

  init(
    menu: CGRect, seed: CGRect, isOpen: Bool, resumes: Bool, items: [AttachmentMenuItem], buttonCenterX: CGFloat,
    highlighted: AttachmentMenuItem?, reduceMotion: Bool,
    onChoose: @escaping (AttachmentMenuItem) -> Void, onPaste: @escaping ([NSItemProvider]) -> Void,
    onDismiss: @escaping () -> Void, onRetired: @escaping () -> Void
  ) {
    self.menu = menu
    self.seed = seed
    self.isOpen = isOpen
    self.resumes = resumes
    self.items = items
    self.buttonCenterX = buttonCenterX
    self.highlighted = highlighted
    self.reduceMotion = reduceMotion
    self.onChoose = onChoose
    self.onPaste = onPaste
    self.onDismiss = onDismiss
    self.onRetired = onRetired
    _expanded = State(initialValue: resumes && isOpen)
  }

  var body: some View {
    // Opening grows from the + frame; closing collapses back into it, like
    // ChatGPT's (Kit: “it does open and it does close back”). Glass ignores
    // opacity, so leaving at the + frame's size read as a pop (Kit: “it still
    // does pop out instead of fading”): it shrinks on into the + glyph's
    // centre and leaves there, under the + as it pops back.
    let end = Self.shrunk(seed, to: PlusMenuTunables.collapseEnd.value)
    let rect = expanded || reduceMotion ? menu : end
    let radius = expanded || reduceMotion ? PlusMenuTunables.menuRadius.value : end.height / 2
    let glassShown = expanded || (folding && !glassGone)
    ZStack(alignment: .topLeading) {
      Color.clear
        .contentShape(.rect)
        .onTapGesture(perform: onDismiss)
        .accessibilityHidden(true)
      ZStack(alignment: .topLeading) {
        // Opacity doesn't fade system glass; removing the effect with the
        // materialize transition does, on the same spring as the rows. The
        // rows sit above the container so the glass never samples them.
        GlassEffectContainer(spacing: 0) {
          if glassShown {
            Color.clear
              .glassEffect(.regular, in: .rect(cornerRadius: radius))
              .glassEffectTransition(.materialize)
          }
        }
        PlusMenuRowsHost(
          items: items, buttonCenterX: buttonCenterX, highlighted: highlighted,
          isInteractive: isOpen, entranceProgress: expanded ? 1 : 0, menuWidth: menu.width,
          onChoose: onChoose, onPaste: onPaste
        )
        .frame(width: menu.width, height: menu.height, alignment: .topLeading)
        // Carry the rows with the growing surface. Cropping full-size rows
        // with the frame wiped a whole column away in one frame.
        .scaleEffect(
          x: rect.width / max(menu.width, 1),
          y: rect.height / max(menu.height, 1),
          anchor: .topLeading
        )
      }
      .frame(width: rect.width, height: rect.height, alignment: .topLeading)
      #if DEBUG
      .modifier(PlusMenuFrameProbe(rect: rect, trace: (resumes && isOpen) || folding ? "plus-menu" : nil))
      #endif
      .clipShape(.rect(cornerRadius: radius))
      .allowsHitTesting(isOpen && (!reduceMotion || expanded))
      .accessibilityHidden(!isOpen || (reduceMotion && !expanded))
      .position(x: rect.midX, y: rect.midY)
      .simultaneousGesture(DragGesture(minimumDistance: 12).onEnded { value in
        if PlusMenuPlacement.dragDismisses(translation: value.translation.height, predicted: value.predictedEndTranslation.height) { onDismiss() }
      })
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("attachment-menu")
      .accessibilityAddTraits(.isModal)
      .accessibilityAction(.escape, onDismiss)
    }
    .ignoresSafeArea()
    .accessibilityHidden(!isOpen)
    .onAppear {
      #if DEBUG
      if resumes { ComposerMorphTrace.begin("plus-menu", phase: "resume") }
      #endif
      animate(isOpen)
    }
    .onChange(of: isOpen) { _, open in animate(open) }
  }

  static func shrunk(_ seed: CGRect, to fraction: CGFloat) -> CGRect {
    seed.insetBy(dx: seed.width * (1 - fraction) / 2, dy: seed.height * (1 - fraction) / 2)
  }

  private func animate(_ open: Bool) {
    generation += 1
    if open {
      glassGone = false
      withAnimation(AttachmentMenuMotion.open(reduceMotion: reduceMotion)) {
        expanded = true
        folding = false
      }
      return
    }
    #if DEBUG
    ComposerMorphTrace.begin("plus-menu", phase: "close")
    #endif
    let closing = generation
    if reduceMotion {
      withAnimation(AttachmentMenuMotion.close(reduceMotion: true), completionCriteria: .removed) {
        expanded = false
        folding = true
        glassGone = true
      } completion: { retire(closing) }
      return
    }
    // A spring's tail would park the disc on the + for a beat: the glass
    // leaves once the fold has logically arrived, not when its tail settles.
    withAnimation(AttachmentMenuMotion.close(reduceMotion: false), completionCriteria: .logicallyComplete) {
      expanded = false
      folding = true
      glassGone = false
    } completion: {
      guard closing == generation else { return }
      #if DEBUG
      ComposerMorphTrace.mark("plus-menu", "glass-out")
      #endif
      withAnimation(ComposerMorph.scaled(Motion.microOut.animation(reduceMotion: false)), completionCriteria: .removed) {
        glassGone = true
      } completion: { retire(closing) }
    }
  }

  private func retire(_ closing: Int) {
    guard closing == generation else { return }
    #if DEBUG
    ComposerMorphTrace.mark("plus-menu", "retired")
    #endif
    onRetired()
  }
}

#if DEBUG
/// `-lab-glass-trace`: the menu's glass frame by frame as it takes over from
/// the photo sheet (`resume`) and as it closes (`close`), trace `plus-menu`.
private struct PlusMenuFrameProbe: ViewModifier, Animatable {
  var rect: CGRect
  let trace: String?

  var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
    get { AnimatablePair(AnimatablePair(rect.minX, rect.minY), AnimatablePair(rect.width, rect.height)) }
    set { rect = CGRect(x: newValue.first.first, y: newValue.first.second, width: newValue.second.first, height: newValue.second.second) }
  }

  func body(content: Content) -> some View {
    if let trace { ComposerMorphTrace.record(trace, rect: rect) }
    return content
  }
}
#endif

/// The fold measured from ChatGPT's iOS + menu at 60 fps (Kit's Scrawl, Oct 22):
/// its glass shrinks to a +-sized disc on a critically damped curve, the disc
/// leaves as it arrives, and its + fades in from inside the disc. The fold
/// itself is `Motion.panelClose`; the disc leaves on `Motion.microOut`.
nonisolated extension PlusMenuTunables {
  /// The collapsing glass's size where it leaves, as a fraction of the + frame
  /// (1 leaves a +-sized disc, which reads as a pop).
  static let collapseEnd = Tunable<CGFloat>("composer.plusMenu.collapseEnd", "+ menu glass end size", default: 0.25, in: 0.05...1, step: 0.05)
  /// The scale the + pops back from as the glass arrives (1 is ChatGPT's fade only).
  static let plusPop = Tunable<CGFloat>("composer.plusMenu.plusPop", "+ pop from", default: 0.8, in: 0.4...1, step: 0.02)
  /// How far into the fold the + starts popping back: the glass reaches it
  /// about two thirds of the way through `Motion.panelClose`.
  static let plusPopLead: Double = 0.65
}

@MainActor enum PlusMenuPlacement {
  /// Public fallback when the guarded keyboard surface is unavailable or disabled.
  static func visibleMenu(_ menu: CGRect, keyboardTop: CGFloat?, coversKeyboard: Bool) -> CGRect {
    guard !coversKeyboard, let keyboardTop else { return menu }
    return menu.offsetBy(dx: 0, dy: min(0, keyboardTop - AttachmentMenuMetrics.composerGap - menu.maxY))
  }

  static func foot(composer: CGRect, screenBottom: CGFloat, keyboardTop: CGFloat?, drop: CGFloat) -> CGFloat {
    min(composer.maxY + drop, screenBottom - AttachmentMenuMetrics.overComposerFloor)
  }

  /// A drag on the menu past either threshold puts it away.
  static func dragDismisses(translation: CGFloat, predicted: CGFloat) -> Bool {
    translation > 50 || predicted > 160
  }
}
