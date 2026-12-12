import ComposableArchitecture
import Sharing
import SwiftUI

/// One user message, whether still pending (steering or queued, from the
/// inbox) or delivered (a transcript user group). Both render through
/// `TranscriptUserMessageView` so a pending row promotes in place: the same
/// view brightens and its label fades, instead of one row replacing another.
nonisolated struct TranscriptUserMessage: Equatable, Sendable {
  var id: String
  var text: String
  var images: [OpenCodeImageAttachment]
  var files: [OpenCodeTranscriptFile]
  /// Set while the message waits in the inbox.
  var pending: OpenCodeDelivery?
  /// The voice agent sent it on the user's behalf: a Voice message, with the
  /// prompt one long press away.
  var voiceDelegation: VoiceHandoff.Delegation?
  /// Another session's agent or the parent agent sent it.
  var source: OpenCodePromptSource?
  /// A location shared from the + menu, drawn as a card above the text.
  var location: SharedLocation?
  /// The text to show: the prompt without its location block.
  var displayText: String

  /// A user group made of exactly one prompt's text, images, and files.
  init?(entry: TranscriptEntry) {
    guard case let .userGroup(_, items, _) = entry, let id = entry.userMessageID else { return nil }
    var text = ""
    var images: [OpenCodeImageAttachment] = []
    var files: [OpenCodeTranscriptFile] = []
    var source: OpenCodePromptSource?
    for item in items {
      guard TranscriptEntry.promptID(for: item) == id else { return nil }
      switch item {
      case let .userText(_, value, origin): text = value; source = origin
      case let .userImages(_, value): images = value
      case let .userFiles(_, value): files = value
      default: return nil
      }
    }
    self.init(id: id, text: text, images: images, files: files, pending: nil, source: source)
  }

  /// A plain pending message; compaction and notices keep their own rows.
  init?(queued input: OpenCodeQueuedInput) {
    guard !input.isCompaction, input.notice == nil else { return nil }
    self.init(
      id: input.id,
      text: input.text,
      images: input.images,
      files: input.files.enumerated().map { index, file in
        OpenCodeTranscriptFile(id: "\(input.id)-file-\(index)", name: file.name, mime: file.mime, path: file.path)
      } + input.input.inlineFiles,
      pending: input.delivery,
      source: input.input.source
    )
  }

  init(
    id: String, text: String, images: [OpenCodeImageAttachment], files: [OpenCodeTranscriptFile],
    pending: OpenCodeDelivery?, source: OpenCodePromptSource? = nil
  ) {
    self.id = id
    self.source = source
    self.text = text
    self.images = images
    self.files = files
    self.pending = pending
    var parsedDelegation = VoiceHandoff.parse(text)
    if parsedDelegation != nil, files.contains(where: { $0.name.hasPrefix("voice-call-") }) {
      parsedDelegation?.callLogAttached = true
    }
    voiceDelegation = parsedDelegation
    if let shared = SharedLocation.parse(text) {
      location = shared.location
      displayText = shared.remainder
    } else {
      location = nil
      displayText = text
    }
  }

  /// An agent sent it: Voice and the delegator, another session, or a parent
  /// spawning a subagent. Only these reveal on arrival
  /// (`AgentMessageReveal`); what's typed or dictated here never does.
  var isFromAgent: Bool { voiceDelegation != nil || source != nil }

  /// Whether every attachment on this message can be restored to the composer
  /// without losing inline binary files whose bytes aren't retained.
  var canRestoreToComposer: Bool {
    !images.contains(where: \.isUnavailable)
      && !files.contains { $0.isUnavailable || ($0.text == nil && $0.path == nil && $0.mediaHash == nil) }
  }
}

struct TranscriptUserMessageView: View {
  let message: TranscriptUserMessage
  var onPreviewImage: (TranscriptImagePreview) -> Void = { _ in }
  var onOpenFile: ((AgentFileReference) -> Void)? = nil
  var onCopy: (String) -> Void = { _ in }
  var onRevertToHere: (() -> Void)? = nil
  /// When an agent's message arrived (`TranscriptAgentMessageReveal`), to reveal it.
  var revealArrival: TimeInterval?
  /// Set when its send failed: dimmed, with Couldn’t send and Retry below.
  var failedSend: TranscriptFailedSend?
  /// A quiet line below a send waiting behind a failed one (“Waiting to
  /// send”); Send never waits for it.
  var deliveryNote: String?
  /// A steering message's long press while it waits: Move to Queue, Delete.
  var pendingActions: TranscriptPendingActions?
  /// A long message's fold: whether it's open, and Show More/Show Less.
  var fold = UserBubbleFold.State()
  /// Its place in a run of user messages: one Steering label for the run,
  /// and tight corners where its surfaces meet the next message's.
  var run = UserMessageRun.alone
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  /// Set while the list morphs this row through a promotion (`installMorphs`):
  /// its change lands at once, and the list moves and fades it on the
  /// promotion's spring in Core Animation, which a main-thread stall can't
  /// freeze or snap.
  @Environment(\.promotionMorph) private var morphs

  /// The row's own animation of a change, none while the list morphs it.
  private var promotionAnimation: Animation? { morphs ? nil : PromotionMotion.animation(reduceMotion: reducedMotion) }

  /// Pending and failed messages both read dim: neither has reached the agent.
  private var isPending: Bool { message.pending != nil || failedSend != nil }

  var body: some View {
    if let delegation = message.voiceDelegation {
      TranscriptVoiceMessageView(
        delegation: delegation, prompt: message.text, pending: message.pending, arrival: revealArrival,
        pendingActions: pendingActions, onCopy: onCopy, run: run, messageID: message.id
      )
    } else {
      AgentMessageRevealClock(arrival: message.isFromAgent ? revealArrival : nil) { reveal in
        userMessage(reveal)
      }
    }
  }

  private func userMessage(_ reveal: AgentMessageReveal.Frame) -> some View {
    VStack(alignment: .trailing, spacing: TranscriptMetrics.clustered) {
      content(reveal)
        // A message of only images or files has no bubble to hold.
        .modifier(PendingAttachmentMenu(actions: message.displayText.isEmpty ? pendingActions : nil))
        // The message's state, once: the status line below names it itself.
        .modifier(UserMessageAccessibilityStatus(status: accessibilityStatus))
        .accessibilityActions {
          if let pendingActions {
            pendingActions.accessibilityActions(copying: message.displayText)
          } else if failedSend == nil {
            if !message.displayText.isEmpty {
              Button("Copy") { onCopy(message.displayText) }
            }
            if let onRevertToHere {
              Button("Revert to Here", action: onRevertToHere)
            }
          }
        }
      if let failedSend {
        TranscriptFailedSendLine(failedSend: failedSend)
          .padding(.trailing, TranscriptMetrics.contentGutter)
          .transition(.opacity)
      } else if let deliveryNote {
        Text(deliveryNote)
          .font(.footnote)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .padding(.trailing, TranscriptMetrics.contentGutter)
          .accessibilityHidden(true)
          .accessibilityIdentifier("delivery-note")
          .transition(.opacity)
      }
    }
    .frame(maxWidth: .infinity, alignment: .trailing)
    .animation(promotionAnimation, value: message.pending)
    // A message joining or leaving a run (one sent after it) gains or lets
    // go of the label and tight corners on the same spring.
    .animation(promotionAnimation, value: run)
    .animation(Motion.swap.animation(reduceMotion: reducedMotion), value: failedSend?.failure.reason)
    .animation(Motion.swap.animation(reduceMotion: reducedMotion), value: deliveryNote)
  }

  /// The message's state, once: a failure, or its pending label and any
  /// delivery note.
  private var accessibilityStatus: String {
    if failedSend != nil { return TranscriptFailedSend.status }
    return [message.pending?.pendingLabel, deliveryNote].compactMap { $0 }.joined(separator: ", ")
  }

  /// The message's surfaces, top to bottom: images, files, a location, the bubble.
  private enum Surface: CaseIterable { case images, files, location, bubble }

  private var surfaces: [Surface] {
    Surface.allCases.filter { surface in
      switch surface {
      case .images: !message.images.isEmpty
      case .files: !message.files.isEmpty
      case .location: message.location != nil
      case .bubble: !message.displayText.isEmpty
      }
    }
  }

  /// Attachments keep their own round shape; only a bubble's corners join.
  private func corners(_ surface: Surface) -> UserSurfaceCorners {
    guard surface == .bubble else { return .round }
    return run.bubbleCorners(hasAttachments: surfaces.count > 1)
  }

  private func content(_ reveal: AgentMessageReveal.Frame) -> some View {
    VStack(alignment: .trailing, spacing: 0) {
      // A run waiting under Working has one label, over its first message.
      if let pending = message.pending, !run.joinsAbove {
        TranscriptPendingLabel(delivery: pending)
          .opacity(reveal.body)
          // Its text lines up with the bubble's.
          .padding(.trailing, TranscriptMetrics.contentGutter)
          .padding(.bottom, TranscriptMetrics.clustered - 2)
          // Where the label sits: a promotion's morph lifts exactly it out.
          .background(SendLandingProbe(itemID: message.id + SendLandingProbe.labelSuffix).accessibilityHidden(true))
          .transition(morphs ? .identity : PromotionMotion.pendingLabelTransition(reduceMotion: reducedMotion))
      }
      VStack(alignment: .trailing, spacing: UserMessageRun.spacing) {
        if !message.images.isEmpty { images }
        if !message.files.isEmpty {
          TranscriptFileChips(files: message.files, onOpen: isPending ? nil : onOpenFile, trailingCorners: corners(.files))
            .opacity(isPending ? 0.6 : 1)
        }
        if let location = message.location {
          SharedLocationCard(location: location, isPending: isPending, corners: corners(.location))
        }
        if !message.displayText.isEmpty {
          TranscriptUserBubble(
            text: message.displayText,
            isPending: isPending,
            // A steering send lands on its dim bubble too.
            itemID: message.id,
            reveal: reveal,
            failedSend: failedSend,
            pendingActions: pendingActions,
            onCopy: onCopy,
            onRevertToHere: onRevertToHere,
            corners: corners(.bubble),
            fold: fold
          )
        }
      }
      // Where the message's surfaces start: a send's flight carries what
      // sits above its bubble (a sent image) with the bubble, apart from the
      // label above them.
      .background(SendLandingProbe(itemID: message.id + SendLandingProbe.surfacesSuffix).accessibilityHidden(true))
    }
  }

  private var images: some View {
    let images = message.images
    let side: CGFloat = images.count > 1 ? 130 : 200
    let trailing = corners(.images)
    let strip = HStack(spacing: TranscriptMetrics.clustered) {
        // By position: a steering message's images are the phone's copies
        // (local IDs) until it's delivered and the server's arrive, and
        // keeping the views through that swap lets them undim and move with
        // the promotion instead of being replaced at once.
        ForEach(Array(images.enumerated()), id: \.offset) { index, attachment in
          // Only the strip's trailing image meets the run's other surfaces.
          let corners = index == images.count - 1 ? trailing : .round
          UserImageAttachmentTile(
            messageID: message.id,
            images: images,
            attachment: attachment,
            index: index,
            side: side,
            corners: corners,
            isPending: isPending,
            isZoomHidden: MediaZoomSources.shared.isHidden([attachment.id]),
            onPreviewImage: onPreviewImage
          )
        }
    }
    return Group {
      // Up to three always fit the column; a scroll view around them would
      // update the row outside the promotion's transaction, so it snaps
      // undimmed and loses its label at once instead of moving with it.
      if images.count <= 3 {
        strip
      } else {
        ScrollView(.horizontal) { strip }
          .scrollIndicators(.hidden)
          .defaultScrollAnchor(.trailing, for: .alignment)
      }
    }
    .frame(maxWidth: .infinity, alignment: .trailing)
    .opacity(isPending ? 0.6 : 1)
  }
}

/// A transcript entry or a pending inbox row. A plain user message from
/// either source takes the same branch, so promotion animates in place.
struct TranscriptMessageRow: View {
  var rowID: String?
  let entry: TranscriptEntry?
  let queued: OpenCodeQueuedInput?
  /// Why this message's send failed, if it did.
  var failure: TranscriptSendFailure?
  /// Why it hasn't reached the server yet, when it's taking a while.
  var deliveryNote: String?
  var canSendNow = false
  var canEditMessage: Bool? = nil
  let server: OpenCodeServer
  let sessionID: String?
  let directory: String?
  var runErrorActions: [OpenCodeRunError.Action] = []
  var subagents: [String: TranscriptSubagent] = [:]
  var isGrowing = false
  let onPreviewImage: (TranscriptImagePreview) -> Void
  let onOpenFile: (AgentFileReference) -> Void
  let disclosure: TranscriptDisclosureState
  var revealArrival: TimeInterval?
  /// Its place in a run of user messages (`UserMessageRun`).
  var run = UserMessageRun.alone
  let send: (SessionFeature.Action) -> Void

  private var userMessage: TranscriptUserMessage? {
    if let entry { return TranscriptUserMessage(entry: entry) }
    return queued.flatMap(TranscriptUserMessage.init(queued:))
  }

  private var showsEditActions: Bool {
    guard let canEditMessage else {
      return sessionID != nil
    }
    return canEditMessage
  }

  private var insets: (top: CGFloat, bottom: CGFloat) {
    var insets: (top: CGFloat, bottom: CGFloat) = entry?.rowInsets ?? queued?.rowInsets ?? (TranscriptMetrics.turnHalf, TranscriptMetrics.turnHalf)
    // A run's messages stack as close as one message's own surfaces: the
    // upper message's bottom reaches into the lower one's top half. Only the
    // upper row's cell edge moves (the list's own spring, on the render
    // server); no message moves inside its row as a run forms or breaks.
    let half = TranscriptMetrics.turnHalf
    if run.joinsAbove { insets.top = half }
    if run.joinsBelow { insets.bottom = UserMessageRun.spacing - half }
    return insets
  }

  /// Only a steering message still waiting in the inbox; delivered, it has
  /// the normal message menu. One left behind when its run ended, with
  /// nothing running to take it, can be sent now.
  private var pendingActions: TranscriptPendingActions? {
    guard entry == nil, let queued, queued.delivery == .steer, !queued.isCompaction, queued.notice == nil else { return nil }
    let id = queued.id
    return TranscriptPendingActions(
      sendNow: canSendNow ? { send(.pendingInputSendNowTapped(id)) } : nil,
      moveToQueue: { send(.pendingInputMoveToQueueTapped(id)) },
      delete: { send(.pendingInputCancelTapped(id)) },
      copy: { send(.copyTextTapped($0)) }
    )
  }

  /// Opened and closed through the list's disclosure motion, keyed by the
  /// message, so a steering message keeps its fold when it promotes.
  private func fold(for messageID: String) -> UserBubbleFold.State {
    let entryID = entry?.id ?? rowID ?? messageID
    return UserBubbleFold.State(isExpanded: disclosure.userMessages.contains(messageID)) {
      disclosure.toggle(\.userMessages, messageID, in: entryID, crossFades: true)
    }
  }

  var body: some View {
    TopAnchoredRow {
      Group {
        if let userMessage {
          let canRevertOwnMessage = entry != nil && failure == nil && deliveryNote == nil && userMessage.pending == nil && !userMessage.isFromAgent && userMessage.canRestoreToComposer && showsEditActions
          let id = userMessage.id
          TranscriptUserMessageView(
            message: userMessage, onPreviewImage: onPreviewImage, onOpenFile: onOpenFile,
            onCopy: { send(.copyTextTapped($0)) },
            onRevertToHere: canRevertOwnMessage ? { send(.revertToHereTapped(id)) } : nil,
            revealArrival: revealArrival,
            failedSend: failure.map { failure in
              let id = userMessage.id
              return TranscriptFailedSend(
                failure: failure,
                move: { send(.failedSendMoveTapped(id)) },
                retry: { send(.failedSendRetryTapped(id)) },
                edit: { send(.failedSendEditTapped(id)) },
                delete: { send(.failedSendDeleteTapped(id)) }
              )
            },
            deliveryNote: deliveryNote,
            pendingActions: pendingActions,
            fold: fold(for: userMessage.id),
            run: run
          )
        } else if let entry {
          TranscriptEntryView(
            entry: entry,
            rowID: rowID,
            server: server,
            sessionID: sessionID,
            directory: directory,
            runErrorActions: runErrorActions,
            subagents: subagents,
            isGrowing: isGrowing,
            onPreviewImage: onPreviewImage,
            onOpenFile: onOpenFile,
            disclosure: disclosure,
            send: send
          )
        } else if let queued {
          TranscriptQueuedInputView(input: queued)
        }
      }
      .padding(.top, insets.top)
      .padding(.bottom, insets.bottom)
      .transcriptRowActions(server: server, directory: directory, send: send, onOpenFile: onOpenFile)
    }
  }
}

/// Lays a row out at its own height and pins it to the top of its cell.
/// While the list animates a cell to a new height, the hosted content is
/// already laid out for the new one; centred in the old frame it would jump
/// up and slide back. Pinned, it stays put while the cell's edge moves.
struct TopAnchoredRow: Layout {
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let subview = subviews.first else { return .zero }
    let size = subview.sizeThatFits(.init(width: proposal.width, height: nil))
    // Self-sizing asks with no height; rendering proposes the cell's.
    let height = proposal.height.flatMap { $0.isFinite ? $0 : nil } ?? size.height
    return CGSize(width: proposal.width ?? size.width, height: height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: .init(width: bounds.width, height: nil))
  }
}

/// A steering message accepted: the list moves its row past Working while
/// the row lets its label go, both on `Motion.layout`, so the bubble's two
/// motions (the row moving, the label's space closing) add up to one and
/// nothing passes its place.
enum PromotionMotion {
  static var duration: TimeInterval { Motion.layout.curve().duration }
  static func animation(reduceMotion: Bool) -> Animation { Motion.layout.animation(reduceMotion: reduceMotion) }
  /// The list's half: rows and edges moving, and the morphs, on the same spring.
  @MainActor static func animate(_ animations: @escaping () -> Void, completion: ((Bool) -> Void)? = nil) {
    Motion.layout.animate(reduceMotion: false, animations: animations, completion: completion)
  }
  /// The label leaves toward (and lands from) a few points above, fading.
  static var labelRise: CGFloat { TranscriptTunables.promotionLabelRise.value }
  /// A pending label leaves the same way (fading only under Reduce Motion);
  /// one that arrives on a message already on screen (the next steering
  /// message taking its run's label as the first is accepted) fades in
  /// where it lands on `Motion.swap`, whatever transaction brought it.
  static func pendingLabelTransition(reduceMotion: Bool) -> AnyTransition {
    .asymmetric(
      insertion: .opacity.animation(Motion.swap.animation(reduceMotion: reduceMotion)),
      removal: reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -labelRise))
    )
  }
}

/// "↗ Steering" or "Queued" above a pending message.
struct TranscriptPendingLabel: View {
  let delivery: OpenCodeDelivery

  var body: some View {
    Label(delivery.pendingLabel, systemImage: delivery.symbolName)
      .labelStyle(SmallGlyphLabelStyle())
      .font(.caption)
      .foregroundStyle(.secondary)
      .lineLimit(1)
  }
}

/// Places the bubble at the trailing edge within `fraction` of the width.
struct TrailingFractionLayout: Layout {
  var fraction: CGFloat

  func sizeThatFits(
    proposal: ProposedViewSize,
    subviews: Subviews,
    cache: inout ()
  ) -> CGSize {
    guard let subview = subviews.first else { return .zero }
    let availableWidth = proposal.width ?? subview.sizeThatFits(.unspecified).width
    let child = subview.sizeThatFits(.init(width: availableWidth * fraction, height: proposal.height))
    return .init(width: availableWidth, height: child.height)
  }

  func placeSubviews(
    in bounds: CGRect,
    proposal: ProposedViewSize,
    subviews: Subviews,
    cache: inout ()
  ) {
    guard let subview = subviews.first else { return }
    let childProposal = ProposedViewSize(width: bounds.width * fraction, height: proposal.height)
    let size = subview.sizeThatFits(childProposal)
    subview.place(
      at: .init(x: bounds.maxX - size.width, y: bounds.minY),
      anchor: .topLeading,
      proposal: childProposal
    )
  }
}

private struct TranscriptUserBubble: View {
  var text: String
  /// Dimmed while the message waits in the inbox, or after its send failed.
  var isPending = false
  var itemID: String? = nil
  var reveal = AgentMessageReveal.Frame.rest
  /// A failed message's bubble opens Retry, Edit, and Delete instead of
  /// selecting its text.
  var failedSend: TranscriptFailedSend?
  /// A waiting steering message's long press opens its actions.
  var pendingActions: TranscriptPendingActions?
  var onCopy: (String) -> Void = { _ in }
  var onRevertToHere: (() -> Void)? = nil
  /// Tight where it meets another surface of its run.
  var corners = UserSurfaceCorners.round
  var fold = UserBubbleFold.State()
  @State private var isSelecting = false
  @State private var folds = false
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.sessionLinks) private var sessionLinks

  private var metrics: UserBubbleFold.Metrics {
    UserBubbleFold.Metrics(dynamicTypeSize: dynamicTypeSize)
  }

  private func beginSelection() {
    if folds, !fold.isExpanded {
      fold.toggle()
    }
    isSelecting = true
  }

  var body: some View {
    TrailingFractionLayout(fraction: TranscriptMetrics.maximumUserBubbleFraction) {
      if let failedSend {
        Menu {
          failedSend.actions
        } label: {
          bubble
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .modifier(failedSend.accessibilityActions)
      } else {
        // Long press opens the bubble's menu (lifting the bubble shape), not
        // word-by-word text selection; Select enters native range selection.
        bubble
          .contentShape(.contextMenuPreview, corners.shape(radius: TranscriptMetrics.bubbleCornerRadius))
          .contextMenu {
            if let pendingActions {
              pendingActions.menu(copying: text, selecting: beginSelection)
            } else if !text.isEmpty {
              Button("Copy", systemImage: "square.on.square") { onCopy(text) }
              Button("Select", systemImage: "selection.pin.in.out", action: beginSelection)
              if let onRevertToHere {
                Button("Revert to Here", systemImage: "arrow.uturn.backward", action: onRevertToHere)
              }
            }
          }
          .transcriptDragSource(
            isSelecting || isPending || pendingActions != nil ? nil : .text(text),
            cornerRadius: TranscriptMetrics.bubbleCornerRadius,
            surface: .bubble
          )
      }
    }
    .onChange(of: itemID) { isSelecting = false }
    .onChange(of: fold.isExpanded) {
      if !fold.isExpanded { isSelecting = false }
    }
  }

  private var bubble: some View {
    face
      .background {
        if let itemID { SendLandingProbe(itemID: itemID) }
      }
  }

  private var face: some View {
    UserBubbleFoldView(
      metrics: metrics,
      fold: fold,
      reduceMotion: reduceMotion
    ) {
      // Opacity rather than a secondary style, so promotion can animate it.
      SessionMentionText(text: text)
        .lineSpacing(UserBubbleFold.lineSpacing)
        .foregroundStyle(ThemePalette.text)
        .opacity(isSelecting ? 0 : (isPending ? 0.6 : 1)) // tap-target: ok its selectable copy stands in while selecting; hidden from VoiceOver below
        .opacity(reveal.text)
        .accessibilityHidden(isSelecting)
        .onGeometryChange(for: Bool.self) { [metrics] in
          UserBubbleFold.folds(height: $0.size.height, metrics: metrics)
        } action: {
          folds = $0
        }
        .overlay {
          if isSelecting {
            UserBubbleSelectableText(
              text: SessionMentionText.shown(text, context: sessionLinks),
              dynamicTypeSize: dynamicTypeSize,
              isPending: isPending,
              onEndSelection: { isSelecting = false }
            )
            .opacity(reveal.text)
          }
        }
    } control: {
      // Inside the bubble, a quiet line under the text.
      fold.label
        .opacity(isPending ? 0.6 : 1)
        .opacity(reveal.text)
    }
      .padding(.horizontal, TranscriptMetrics.contentGutter)
      .padding(.vertical, TranscriptMetrics.bubbleVertical)
      .modifier(VoiceMessageBackground(style: .standard, isPending: isPending, reveal: reveal, corners: corners))
      .contentShape(corners.shape(radius: TranscriptMetrics.bubbleCornerRadius))
  }
}

/// Applies `.accessibilityValue` only when the message has a non-empty status
/// (pending or failed), so an ordinary delivered bubble does not clobber the
/// selection text view's `accessibilityValue`.
private struct UserMessageAccessibilityStatus: ViewModifier {
  let status: String

  func body(content: Content) -> some View {
    if status.isEmpty {
      content
    } else {
      content.accessibilityValue(status)
    }
  }
}

/// A long user message folds: past `overLines` lines its bubble shows
/// `showLines`, fading out over its last two into Show More, which opens it
/// in place on the list's disclosure motion (Show Less closes it). Whatever
/// sent it, typed, dictated, or another client's paste. VoiceOver reads the
/// whole message either way.
enum UserBubbleFold {
  static let overLines = 12
  static let showLines = 8
  static let lineSpacing: CGFloat = 2
  static let fade: CGFloat = 44
  /// Show More's row, under the text inside the bubble.
  static let controlHeight: CGFloat = 32

  /// Open or folded, and the toggle, from the list's `TranscriptDisclosureState`.
  struct State {
    var isExpanded = false
    var toggle: () -> Void = {}

    var label: some View {
      HStack(spacing: 4) {
        Text(isExpanded ? "Show Less" : "Show More")
        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
          .imageScale(.small)
          .accessibilityHidden(true)
      }
      .font(.subheadline.weight(.semibold))
      .foregroundStyle(ThemePalette.secondaryText)
    }
  }

  /// Heights at the body font's size, for this Dynamic Type size.
  struct Metrics: Equatable {
    var lineHeight: CGFloat

    init(lineHeight: CGFloat) { self.lineHeight = lineHeight }

    init(dynamicTypeSize: DynamicTypeSize) {
      let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
      lineHeight = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits).lineHeight
    }

    func height(lines: Int) -> CGFloat {
      CGFloat(lines) * lineHeight + CGFloat(max(lines - 1, 0)) * UserBubbleFold.lineSpacing
    }

    /// Text up to this tall shows whole; a little slack keeps a 12-line
    /// message from folding on rounding.
    var limit: CGFloat { height(lines: UserBubbleFold.overLines) + lineHeight / 2 }
    /// The folded text, cut halfway into the gap under its last line.
    var folded: CGFloat { height(lines: UserBubbleFold.showLines) + UserBubbleFold.lineSpacing / 2 }
  }

  /// Whether text this tall folds.
  static func folds(height: CGFloat, metrics: Metrics) -> Bool { height > metrics.limit }
}

/// Lays the text out whole when it fits `limit`, otherwise folded with its
/// control: one measurement (`ViewThatFits` against the limit), so the row's
/// first layout is already its height.
private struct UserBubbleFoldView<Content: View, Control: View>: View {
  let metrics: UserBubbleFold.Metrics
  let fold: UserBubbleFold.State
  let reduceMotion: Bool
  @ViewBuilder let content: Content
  @ViewBuilder let control: Control

  var body: some View {
    FoldProposal(height: metrics.limit) {
      ViewThatFits(in: .vertical) {
        content
          .fixedSize(horizontal: false, vertical: true)
        folded.fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private var folded: some View {
    VStack(alignment: .leading, spacing: 0) {
      Group {
        if reduceMotion {
          // Reduce Motion: the two cross-fade in place.
          clipped.id(fold.isExpanded).transition(.opacity)
        } else {
          clipped
        }
      }
      Button(action: fold.toggle) {
        control
          .frame(maxWidth: .infinity, minHeight: UserBubbleFold.controlHeight, alignment: .bottomLeading)
          .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityLabel(fold.isExpanded ? "Show Less" : "Show More")
      .accessibilityIdentifier(fold.isExpanded ? "user-bubble-show-less" : "user-bubble-show-more")
    }
  }

  private var clipped: some View {
    // Laid out whole and cut, so the last lines fade out mid-sentence
    // rather than ending on an ellipsis.
    content
      .fixedSize(horizontal: false, vertical: true)
      .frame(height: fold.isExpanded ? nil : metrics.folded, alignment: .top)
      .clipped()
      .mask {
        VStack(spacing: 0) {
          Color.black
          LinearGradient(colors: [.black, .black.opacity(0)], startPoint: .top, endPoint: .bottom)
            .frame(height: fold.isExpanded ? 0 : UserBubbleFold.fade)
        }
      }
      // Touches end at the cut too: the whole text, laid out beneath it,
      // would otherwise take them over Show More.
      .contentShape(.rect)
  }
}

/// Proposes `height` to its content, which reports its own size: lets
/// `ViewThatFits` test against a limit while the row self-sizes freely.
private struct FoldProposal: Layout {
  var height: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    subviews.first?.sizeThatFits(.init(width: proposal.width, height: height)) ?? .zero
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: .init(width: bounds.width, height: height))
  }
}

/// The long-press menu on a waiting steering message that has no text bubble.
private struct PendingAttachmentMenu: ViewModifier {
  var actions: TranscriptPendingActions?

  func body(content: Content) -> some View {
    // Over the content, which keeps its identity when the message promotes.
    content.overlay {
      if let actions {
        Color.clear
          .contentShape(.rect)
          .contextMenu { actions.menu(copying: nil) } preview: { content }
      }
    }
  }
}

/// A waiting steering message's actions: its long-press menu and the same
/// names for VoiceOver.
struct TranscriptPendingActions {
  var sendNow: (() -> Void)? = nil
  var moveToQueue: () -> Void
  var delete: () -> Void
  var copy: (String) -> Void = { _ in }

  @ViewBuilder func menu(copying text: String?, selecting: (() -> Void)? = nil) -> some View {
    if let text, !text.isEmpty {
      Button("Copy", systemImage: "square.on.square") { copy(text) }
      if let selecting {
        Button("Select", systemImage: "selection.pin.in.out", action: selecting)
      }
    }
    queueAndDelete
  }

  /// Send Now (when stranded), Move to Queue and Delete, after a menu's own Copy.
  @ViewBuilder var queueAndDelete: some View {
    if let sendNow {
      Button("Send Now", systemImage: OpenCodeDelivery.steer.symbolName, action: sendNow)
    }
    Button("Move to Queue", systemImage: OpenCodeDelivery.queue.symbolName, action: moveToQueue)
    Button("Delete", systemImage: "trash", role: .destructive, action: delete)
  }

  @ViewBuilder func accessibilityActions(copying text: String? = nil) -> some View {
    if let text, !text.isEmpty {
      Button("Copy") { copy(text) }
    }
    if let sendNow { Button("Send Now", action: sendNow) }
    Button("Move to Queue", action: moveToQueue)
    Button("Delete", action: delete)
  }
}

/// Why a send failed, and where its session can move when its folder is
/// gone (`SessionFeature.State.missingFolderMoveTarget`).
nonisolated struct TranscriptSendFailure: Equatable, Sendable {
  var reason: String
  /// The name of the project whose folder Move to takes the session to.
  var moveTo: String? = nil
  /// The session's move is on its way: Move to and Retry wait for it.
  var isMoving = false
}

/// A message whose send failed (`SessionFeature.FailedSend`): what its
/// bubble and the line below it offer.
struct TranscriptFailedSend {
  static let status = "Couldn’t send"
  static let moving = "Moving…"
  var failure: TranscriptSendFailure
  var move: () -> Void
  var retry: () -> Void
  var edit: () -> Void
  var delete: () -> Void

  var moveTitle: String? { failure.moveTo.map { "Move to \($0)" } }

  /// The bubble's menu: why it failed, then what to do about it.
  @ViewBuilder var actions: some View {
    Section(failure.reason) {
      if failure.isMoving {
        Button(Self.moving, systemImage: "folder", action: {}).disabled(true)
      } else if let moveTitle {
        Button(moveTitle, systemImage: "folder", action: move)
      }
      Button("Retry", systemImage: "arrow.clockwise", action: retry).disabled(failure.isMoving)
      Button("Edit", systemImage: "pencil", action: edit)
      Button("Delete", systemImage: "trash", role: .destructive, action: delete)
    }
  }

  var accessibilityActions: FailedSendAccessibilityActions { .init(failedSend: self) }
}

struct FailedSendAccessibilityActions: ViewModifier {
  let failedSend: TranscriptFailedSend

  func body(content: Content) -> some View {
    content
      .accessibilityActions {
        if !failedSend.failure.isMoving {
          if let moveTitle = failedSend.moveTitle { Button(moveTitle, action: failedSend.move) }
          Button("Retry", action: failedSend.retry)
        }
      }
      .accessibilityAction(named: "Edit", failedSend.edit)
      .accessibilityAction(named: "Delete", failedSend.delete)
  }
}

/// “! Couldn’t send · Retry” under a failed message. The status opens the
/// same menu as the bubble, so a message of only images or files has it too.
private struct TranscriptFailedSendLine: View {
  let failedSend: TranscriptFailedSend

  var body: some View {
    HStack(spacing: 6) {
      Menu {
        failedSend.actions
      } label: {
        Label(TranscriptFailedSend.status, systemImage: "exclamationmark.circle.fill")
          .labelStyle(FailedSendLabelStyle())
          .rowHitTarget(top: 12, bottom: 12)
      }
      .menuStyle(.button)
      .buttonStyle(.plain)
      .accessibilityLabel(TranscriptFailedSend.status)
      .accessibilityHint(failedSend.failure.reason)
      .modifier(failedSend.accessibilityActions)
      .accessibilityIdentifier("failed-send-status")
      Text("·")
        .foregroundStyle(.tertiary)
        .accessibilityHidden(true)
      // Retry can't help while the session's folder is gone: moving it can.
      if failedSend.failure.isMoving {
        Text(TranscriptFailedSend.moving)
          .foregroundStyle(.secondary)
          .accessibilityIdentifier("failed-send-moving")
      } else {
        let moveTitle = failedSend.moveTitle
        Button(moveTitle ?? "Retry", action: moveTitle == nil ? failedSend.retry : failedSend.move)
          .buttonStyle(.plain)
          .fontWeight(.semibold)
          .foregroundStyle(.tint)
          .rowHitTarget(top: 12, bottom: 12)
          .accessibilityIdentifier(moveTitle == nil ? "failed-send-retry" : "failed-send-move")
      }
    }
    .font(.footnote)
    .lineLimit(1)
  }
}

/// The red mark a touch smaller than its word, like the pending label's glyph.
private struct FailedSendLabelStyle: LabelStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack(spacing: 4) {
      configuration.icon
        .imageScale(.small)
        .foregroundStyle(.red)
        .accessibilityHidden(true)
      configuration.title
        .foregroundStyle(.secondary)
    }
  }
}

/// The glyph a touch smaller and heavier than its word, for the quiet labels
/// above a message.
struct SmallGlyphLabelStyle: LabelStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack(spacing: 4) {
      configuration.icon
        .imageScale(.small)
        .fontWeight(.semibold)
        .accessibilityHidden(true)
      configuration.title
    }
  }
}

extension EnvironmentValues {
  /// See `TranscriptUserMessageView.morphs`.
  @Entry var promotionMorph = false
}
