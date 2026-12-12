import SwiftUI

/// The share sheet as a composer: what was shared, large, at the top; the
/// sessions as chips right above an app-style composer; Send in the
/// composer and Continue in OpenCode beside the title.
struct ShareView: View {
  @Bindable var model: ShareModel
  let onCancel: () -> Void
  let onSend: () -> Void
  let onSendLater: () -> Void
  let onContinue: () -> Void
  let onDone: () -> Void

  @FocusState private var messageFocused: Bool
  @State private var showsSessionSearch = false
  /// Bumped to reset the field when it refuses an edit mid-send.
  @State private var lockRevision = 0
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// How far the centre of the field's last-line capitals sits above the
  /// field's bottom edge (measured at the default text size; scales with it).
  @ScaledMetric(relativeTo: .body) private var lastLineCapCentre: CGFloat = 11.8

  var body: some View {
    NavigationStack {
      Group {
        if model.targets == nil {
          ContentUnavailableView(
            "Connect to a Server First",
            systemImage: "desktopcomputer",
            description: Text("Open OpenCode and connect to your computer, then share again.")
          )
        } else {
          composer
        }
      }
      .navigationTitle("OpenCode")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", systemImage: "xmark", role: .cancel, action: onCancel)
            // Inert, not dimmed, from Send until the sheet closes.
            .allowsHitTesting(!model.isBusy)
        }
        if model.targets != nil {
          ToolbarItem(placement: .primaryAction) {
            Button("Continue in OpenCode", systemImage: "arrow.up.forward.app", action: onContinue)
              .disabled(!model.canContinue && !model.isBusy)
              .allowsHitTesting(!model.isBusy)
          }
        }
      }
      .alert("Couldn’t Save for OpenCode", isPresented: Binding(
        get: { model.saveError != nil },
        set: { if !$0 { model.saveError = nil } }
      )) {
        Button("OK") { model.saveError = nil }
      } message: {
        Text(model.saveError ?? "")
      }
      .sheet(isPresented: $showsSessionSearch) {
        ShareSessionSearch(model: model) { showsSessionSearch = false }
      }
    }
    .sensoryFeedback(.success, trigger: model.phase == .sent) { _, sent in sent }
  }

  private var composer: some View {
    VStack(spacing: 0) {
      ShareItemsPreview(model: model)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(SendingStage(phase: model.phase, reduceMotion: reduceMotion, rest: 0.85))
      status
      ShareTargetChips(model: model) { if !model.isBusy { showsSessionSearch = true } }
        .padding(.bottom, 10)
        .modifier(SendingStage(phase: model.phase, reduceMotion: reduceMotion, rest: 0.5))
      messageBar
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }
    // The failure row comes and goes without the card above jumping.
    .animation(phaseAnimation, value: model.phase)
    .onAppear { messageFocused = true }
  }

  @ViewBuilder
  private var status: some View {
    switch model.phase {
    case let .failed(problem):
      HStack(spacing: 10) {
        Text(problem.message)
          .font(.subheadline.weight(.semibold))
          .frame(maxWidth: .infinity, alignment: .leading)
        Button("Send Later", action: onSendLater)
          .buttonStyle(.bordered)
        if problem.canRetry {
          Button("Try Again", action: onSend)
            .buttonStyle(.borderedProminent)
        }
      }
      .padding(.horizontal, 20)
      .padding(.bottom, 12)
      .transition(.opacity)
    case .continueManually:
      HStack(spacing: 10) {
        Text("Saved. Open OpenCode to continue")
          .font(.subheadline.weight(.semibold))
          .frame(maxWidth: .infinity, alignment: .leading)
        Button("Done", action: onDone)
          .buttonStyle(.borderedProminent)
      }
      .padding(.horizontal, 20)
      .padding(.bottom, 12)
    default:
      EmptyView()
    }
  }

  /// The bar keeps its size and the keyboard through Send → Sent → close:
  /// the field locks in place and dims, the arrow turns into the spinner in
  /// the same circle, then into a checkmark that pops, while the words give
  /// way to where they went. The system slides the sheet away after.
  private var messageBar: some View {
    HStack(alignment: .bottom, spacing: 4) {
      ZStack(alignment: .bottomLeading) {
        TextField("Message", text: lockedMessage, axis: .vertical)
          .lineLimit(1...6)
          .focused($messageFocused)
          .allowsHitTesting(!model.isBusy)
          .id(lockRevision)
          // Never `.disabled`: that takes the keyboard, and the sheet would drop.
          .tint(model.isBusy ? .clear : .accentColor)
          .opacity(model.phase == .sent ? 0 : model.phase == .sending ? 0.55 : 1)
          .blur(radius: model.phase == .sent && !reduceMotion ? 6 : 0)
          .offset(y: model.phase == .sent && !reduceMotion ? -6 : 0)
          .animation(ShareMotion.swap(model.phase == .sent ? .exit : .enter, reduceMotion: reduceMotion), value: model.phase)
          .accessibilityHidden(model.phase == .sent)
        if model.phase == .sent, let destination = model.destination {
          Text("Sent to \(destination.title)")
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .transition(sentTransition)
        }
      }
      .padding(.leading, 16)
      .padding(.top, 12)
      // Centre the last line's capitals on the arrow (26 pt up: the 44 pt
      // button's middle plus its 4 pt inset), as SF Symbols centre on caps.
      .padding(.bottom, max(26 - lastLineCapCentre, 4))
      Button(action: onSend) {
        ZStack {
          Circle().fill(model.canSend || model.phase == .sending || model.phase == .sent ? Color(.label) : Color(.tertiarySystemFill))
          switch model.phase {
          case .sending:
            SendingSpinner()
              .transition(glyphTransition)
          case .sent:
            Image(systemName: "checkmark")
              .font(.body.weight(.bold))
              .foregroundStyle(Color(.systemBackground))
              .transition(glyphTransition)
          default:
            Image(systemName: "arrow.up")
              .font(.body.weight(.medium))
              .foregroundStyle(model.canSend ? Color(.systemBackground) : Color(.tertiaryLabel))
              .transition(glyphTransition)
          }
        }
        .frame(width: 34, height: 34)
        .keyframeAnimator(initialValue: 1.0, trigger: model.phase == .sent) { circle, scale in
          circle.scaleEffect(reduceMotion ? 1 : scale)
        } keyframes: { _ in
          // Plays as the checkmark arrives (the sheet closes before Sent ever
          // ends): out like a press going down, back on `microIn`.
          KeyframeTrack {
            LinearKeyframe(ShareComposition.SendMotion.popScale, duration: ShareComposition.Roles.pressDuration, timingCurve: .easeOut)
            SpringKeyframe(1.0, spring: ShareMotion.microInSpring)
          }
        }
        .frame(width: 44, height: 44)
        .contentShape(.rect)
      }
      .buttonStyle(ShareMotion.PressStyle())
      // Sending and sent keep their look but take no taps.
      .allowsHitTesting(model.canSend)
      .disabled(!model.canSend && !model.isBusy)
      .accessibilityRemoveTraits(model.isBusy ? .isButton : [])
      .accessibilityLabel(sendLabel)
      .padding(4)
    }
    .animation(phaseAnimation, value: model.phase)
    .glassEffect(.regular, in: .rect(cornerRadius: 26))
  }

  /// Edits are ignored while it sends, without taking the keyboard. A key
  /// pressed meanwhile changes the text view's own text, so a refused edit
  /// rebuilds the field from the model (and hands it the keyboard back).
  private var lockedMessage: Binding<String> {
    Binding(get: { model.message }, set: { text in
      if !model.isBusy {
        model.message = text
      } else if text != model.message {
        lockRevision &+= 1
        messageFocused = true
      }
    })
  }

  /// Arrow, spinner and checkmark swap in the same circle.
  private var glyphTransition: AnyTransition {
    ShareMotion.swapTransition(reduceMotion: reduceMotion)
  }

  /// The words give way upward to where they went, on the swap's fade in.
  private var sentTransition: AnyTransition {
    reduceMotion
      ? ShareMotion.swapTransition(reduceMotion: true)
      : AnyTransition(.blurReplace(.downUp)).animation(ShareMotion.swap(.enter, reduceMotion: false))
  }

  /// The sheet moving into its sending, sent or failed layout.
  private var phaseAnimation: Animation {
    ShareMotion.layout(reduceMotion: reduceMotion)
  }

  private var sendLabel: String {
    switch model.phase {
    case .sending: "Sending"
    case .sent: "Sent"
    default: "Send"
    }
  }
}

/// The sending arc, drawn in the background colour on the label-coloured
/// circle (the system spinner takes the glass's vibrant colour and vanishes).
/// It turns once per half of the ambient sweep, at 60 Hz, and holds still
/// under Reduce Motion.
private struct SendingSpinner: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduceMotion)) { context in
      let period = ShareMotion.spinnerPeriod
      Circle()
        .trim(from: 0, to: 0.72)
        .stroke(Color(.systemBackground), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
        .frame(width: 15, height: 15)
        .rotationEffect(.degrees(reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period * 360))
    }
    .accessibilityHidden(true)
  }
}

/// What sits above the bar while it sends: dimmed and locked in place,
/// then lifted away (faded only, under Reduce Motion) once it's sent. Only
/// opacity and offset change, so nothing around it moves.
private struct SendingStage: ViewModifier {
  let phase: ShareModel.Phase
  let reduceMotion: Bool
  /// Its opacity while sending.
  let rest: Double

  func body(content: Content) -> some View {
    content
      .opacity(phase == .sent ? 0 : phase == .sending ? rest : 1)
      .offset(y: phase == .sent && !reduceMotion ? -14 : 0)
      .allowsHitTesting(phase != .sending && phase != .sent)
      .accessibilityHidden(phase == .sent)
      .animation(ShareMotion.microOut(reduceMotion: reduceMotion), value: phase)
  }
}

/// What was shared: images large, then files, then shared text and links.
private struct ShareItemsPreview: View {
  let model: ShareModel

  var body: some View {
    GeometryReader { proxy in
      ScrollView {
        VStack(spacing: 12) {
          if model.isLoading && !model.hasContent {
            ProgressView().accessibilityLabel("Loading shared items")
          }
          images(height: max(160, proxy.size.height - 40 - extrasHeight))
          ForEach(model.files) { file in
            card {
              Label {
                VStack(alignment: .leading, spacing: 2) {
                  Text(file.name).lineLimit(1).truncationMode(.middle)
                  Text(AttachmentFileType.subtitle(name: file.name, mime: file.mime, size: file.size))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
              } icon: {
                Image(systemName: AttachmentFileType.symbolName(name: file.name, mime: file.mime))
                  .font(.title2)
                  .foregroundStyle(.secondary)
              }
            }
            .accessibilityElement(children: .combine)
          }
          ForEach(model.sharedText, id: \.self) { text in
            card {
              if let link = SharedLink(text) {
                Label {
                  VStack(alignment: .leading, spacing: 2) {
                    Text(link.host).lineLimit(1)
                    Text(link.address)
                      .font(.footnote)
                      .foregroundStyle(.secondary)
                      .lineLimit(2)
                      .truncationMode(.middle)
                  }
                } icon: {
                  Image(systemName: "link")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
              } else {
                Text(text)
                  .font(.callout)
                  .foregroundStyle(.secondary)
                  .lineLimit(8)
                  .frame(maxWidth: .infinity, alignment: .leading)
              }
            }
          }
          if model.skippedImageCount + model.skippedFileCount > 0 {
            Text(skippedNote)
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(minHeight: proxy.size.height)
      }
      .scrollBounceBehavior(.basedOnSize)
    }
  }

  private var extrasHeight: CGFloat {
    CGFloat(model.files.count) * 72 + CGFloat(model.sharedText.count) * 80
  }

  @ViewBuilder
  private func images(height: CGFloat) -> some View {
    if model.images.count == 1, let image = model.images.first {
      Image(uiImage: image.preview)
        .resizable()
        .scaledToFit()
        .clipShape(.rect(cornerRadius: 18))
        .frame(maxHeight: height)
        .accessibilityLabel("Image")
    } else if !model.images.isEmpty {
      ScrollView(.horizontal) {
        HStack(spacing: 10) {
          ForEach(Array(model.images.enumerated()), id: \.element.id) { index, image in
            Image(uiImage: image.preview)
              .resizable()
              .scaledToFit()
              .clipShape(.rect(cornerRadius: 16))
              .frame(maxHeight: min(height, 300))
              .accessibilityLabel("Image \(index + 1) of \(model.images.count)")
          }
        }
      }
      .scrollIndicators(.hidden)
    }
  }

  private func card(@ViewBuilder content: () -> some View) -> some View {
    content()
      .padding(14)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 14))
  }

  private var skippedNote: String {
    var parts: [String] = []
    if model.skippedImageCount > 0 {
      parts.append(model.skippedImageCount == 1 ? "1 image couldn’t be added" : "\(model.skippedImageCount) images couldn’t be added")
    }
    if model.skippedFileCount > 0 {
      parts.append(model.skippedFileCount == 1 ? "1 file couldn’t be added" : "\(model.skippedFileCount) files couldn’t be added")
    }
    return parts.joined(separator: " · ")
  }
}

/// A shared web link: its host over the full address.
private struct SharedLink {
  let host: String
  let address: String

  init?(_ text: String) {
    guard !text.contains(where: \.isWhitespace), let url = URL(string: text),
          ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let host = url.host() else { return nil }
    self.host = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    address = text
  }
}

/// New Session (in its project) first, then pinned and recent sessions,
/// then search. The chosen one is filled.
private struct ShareTargetChips: View {
  let model: ShareModel
  let onSearch: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    ScrollViewReader { reader in
      ScrollView(.horizontal) {
        HStack(spacing: 8) {
          newSessionChip.id("new")
          ForEach(model.sessions) { session in
            chip(session.title, isSelected: isSelected(session)) {
              model.choose(.session(session))
            }
            .accessibilityLabel("\(session.title), \(session.projectName)")
            .id(session.id)
          }
          Button(action: onSearch) {
            Image(systemName: "magnifyingglass")
              .font(.subheadline.weight(.medium))
              .foregroundStyle(.secondary)
              .frame(width: 36, height: 36)
              .background(Color(.tertiarySystemFill), in: .circle)
              .frame(width: 44, height: 44)
              .contentShape(.rect)
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Search sessions")
        }
        .padding(.horizontal, 16)
      }
      .scrollIndicators(.hidden)
      .allowsHitTesting(!model.isBusy)
      .onAppear { scroll(reader, animated: false) }
      .onChange(of: model.destination) { scroll(reader, animated: true) }
    }
  }

  private func scroll(_ reader: ScrollViewProxy, animated: Bool) {
    let id: String = switch model.destination {
    case let .session(session)?: session.id
    default: "new"
    }
    // Scrolling is travel: under Reduce Motion the strip goes straight to the chip.
    // motion-allow: retyped-reduce-motion -- a scroll has no fade; Reduce Motion jumps to the chosen chip
    withAnimation(animated && !reduceMotion ? ShareMotion.layout(reduceMotion: false) : nil) { reader.scrollTo(id, anchor: .center) }
  }

  private func isSelected(_ session: ShareTargets.Session) -> Bool {
    if case let .session(chosen)? = model.destination { return chosen.id == session.id }
    return false
  }

  @ViewBuilder
  private var newSessionChip: some View {
    if case let .newSession(project)? = model.destination {
      // Chosen: it names its project, and a tap picks another.
      Menu {
        ForEach(model.projects) { candidate in
          Button {
            model.choose(.newSession(candidate))
          } label: {
            if candidate.id == project.id {
              Label(candidate.name, systemImage: "checkmark")
            } else {
              Text(candidate.name)
            }
          }
        }
      } label: {
        chipLabel(isSelected: true) {
          Image(systemName: "plus").font(.footnote.weight(.semibold))
          Text("New Session")
          Text(project.name).opacity(0.65)
          Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
        }
      }
      .accessibilityLabel("New Session in \(project.name)")
      .accessibilityHint("Chooses its project")
      .accessibilityAddTraits(.isSelected)
    } else if let project = model.projects.first {
      chip(isSelected: false) {
        model.choose(.newSession(project))
      } label: {
        Image(systemName: "plus").font(.footnote.weight(.semibold))
        Text("New Session")
      }
      .accessibilityLabel("New Session")
    }
  }

  private func chip(_ title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
    chip(isSelected: isSelected, action: action) { Text(title).lineLimit(1) }
  }

  private func chip(isSelected: Bool, action: @escaping () -> Void, @ViewBuilder label: () -> some View) -> some View {
    Button(action: action) { chipLabel(isSelected: isSelected, content: label) }
      .buttonStyle(.plain)
      .accessibilityAddTraits(isSelected ? .isSelected : [])
  }

  private func chipLabel(isSelected: Bool, @ViewBuilder content: () -> some View) -> some View {
    HStack(spacing: 5) { content() }
      .font(.subheadline.weight(.medium))
      .foregroundStyle(isSelected ? Color(.systemBackground) : Color(.label))
      .padding(.horizontal, 14)
      .frame(height: 36)
      .background(isSelected ? Color(.label) : Color(.tertiarySystemFill), in: .capsule)
      .frame(height: 44)
      .contentShape(.rect)
  }
}

/// Every session the sheet offers, searchable, for when the chips run long.
private struct ShareSessionSearch: View {
  let model: ShareModel
  let onClose: () -> Void
  @State private var query = ""

  var body: some View {
    NavigationStack {
      List {
        section("Pinned", model.targets?.pinned ?? [])
        section("Recents", model.targets?.recents ?? [])
      }
      .searchable(
        text: $query,
        placement: ProcessInfo.processInfo.isiOSAppOnMac ? .automatic : .navigationBarDrawer(displayMode: .always)
      )
      .navigationTitle("Sessions")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close", systemImage: "xmark", role: .close, action: onClose)
        }
      }
    }
  }

  @ViewBuilder
  private func section(_ title: String, _ sessions: [ShareTargets.Session]) -> some View {
    let matches = sessions.filter {
      query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.projectName.localizedCaseInsensitiveContains(query)
    }
    if !matches.isEmpty {
      Section(title) {
        ForEach(matches) { session in
          Button {
            model.choose(.session(session))
            onClose()
          } label: {
            VStack(alignment: .leading, spacing: 2) {
              Text(session.title).foregroundStyle(.primary).lineLimit(1)
              Text(session.projectName).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(minHeight: 44)
          }
          .accessibilityAddTraits(model.destination == .session(session) ? .isSelected : [])
        }
      }
    }
  }
}
