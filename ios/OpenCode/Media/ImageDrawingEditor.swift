import ComposableArchitecture
import SwiftUI
import UIKit

/// Draw on Image: marks up a copy of one image and hands it to the prompt
/// that opened the viewer (`add`). It never sends, and the original stays
/// as it was.
@Reducer
struct ImageDrawingFeature {
  /// The opener's prompt: takes the drawn copy, or answers false once it
  /// no longer takes attachments.
  typealias Add = @MainActor @Sendable (OpenCodeOutgoingAttachment) -> Bool

  nonisolated private enum CancelID: Hashable, Sendable {
    case add
  }

  @ObservableState
  struct State: Equatable {
    let image: UIImage
    var drawing = ImageDrawing()
    var isAdding = false
    var isConfirmingDiscard = false
    var failure: Failure?

    init(image: UIImage) {
      self.image = image
    }

    // Identity, never pixels (`UIImage.isEqual` compares image data).
    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.image === rhs.image
        && lhs.drawing == rhs.drawing
        && lhs.isAdding == rhs.isAdding
        && lhs.isConfirmingDiscard == rhs.isConfirmingDiscard
        && lhs.failure == rhs.failure
    }
  }

  enum Failure: Equatable {
    /// The drawn copy couldn’t be made.
    case flatten
    /// The session's screen has gone or its composer is answering a request.
    case prompt

    var message: String {
      switch self {
      case .flatten: "Couldn’t create the image. Try again."
      case .prompt: "This session’s message doesn’t take attachments right now."
      }
    }
  }

  enum Action: BindableAction, Equatable {
    case binding(BindingAction<State>)
    case inkSelected(ImageDrawing.Ink)
    /// A stroke the finger or Pencil lifted from; a cancelled touch never
    /// gets here.
    case strokeFinished(ImageDrawing.Stroke)
    case undoTapped
    case cancelTapped
    case discardConfirmed
    case addTapped
    /// nil once the copy is in the prompt.
    case addFinished(Failure?)
    case failureDismissed
    case delegate(Delegate)

    enum Delegate: Equatable {
      /// The drawn copy is in the opener's prompt.
      case added
    }
  }

  let add: Add

  @Dependency(\.imageDrawing) private var imageDrawing
  @Dependency(\.uuid) private var uuid
  @Dependency(\.dismiss) private var dismiss

  init(add: @escaping Add) {
    self.add = add
  }

  var body: some Reducer<State, Action> {
    BindingReducer()

    Reduce { state, action in
      switch action {
      case .binding:
        return .none

      case let .inkSelected(ink):
        state.drawing.ink = ink
        return .none

      case let .strokeFinished(stroke):
        guard !state.isAdding else { return .none }
        state.drawing.strokes.append(stroke)
        return .none

      case .undoTapped:
        guard !state.isAdding else { return .none }
        state.drawing.undo()
        return .none

      case .cancelTapped:
        guard !state.isAdding else { return .none }
        guard state.drawing.changed else { return .run { _ in await dismiss() } }
        state.isConfirmingDiscard = true
        return .none

      case .discardConfirmed:
        state.isConfirmingDiscard = false
        return .run { _ in await dismiss() }

      case .addTapped:
        guard state.drawing.changed, !state.isAdding else { return .none }
        state.isAdding = true
        let drawing = state.drawing
        let image = state.image
        let id = uuid()
        return .run { [imageDrawing, add] send in
          guard let attachment = await imageDrawing.flatten(drawing, image, id) else {
            await send(.addFinished(.flatten))
            return
          }
          // Checked on the main actor with the add, so an editor put away
          // meanwhile adds nothing.
          guard let added = await MainActor.run(body: { Task.isCancelled ? nil : add(attachment) }) else { return }
          await send(.addFinished(added ? nil : .prompt))
        }
        .cancellable(id: CancelID.add, cancelInFlight: true)

      case let .addFinished(failure):
        guard let failure else {
          return .run { send in
            await send(.delegate(.added))
            await dismiss()
          }
        }
        state.isAdding = false
        state.failure = failure
        return .none

      case .failureDismissed:
        state.failure = nil
        return .none

      case .delegate:
        return .none
      }
    }
  }
}

/// A separate full-screen presentation, so the gallery's paging, zoom and
/// dismiss gestures stay out of drawing.
struct ImageDrawingEditor: View {
  @Bindable var store: StoreOf<ImageDrawingFeature>

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Button("Cancel", systemImage: "xmark") { store.send(.cancelTapped) }
          .accessibilityIdentifier("image-drawing-cancel")
        Spacer()
        Button("Undo", systemImage: "arrow.uturn.backward") { store.send(.undoTapped) }
          .disabled(!store.drawing.changed)
          .accessibilityIdentifier("image-drawing-undo")
        Button("Add to Prompt", systemImage: "checkmark") { store.send(.addTapped) }
          .disabled(!store.drawing.changed)
          .accessibilityIdentifier("image-drawing-add")
      }
      .labelStyle(.iconOnly)
      .buttonStyle(.glass)
      .buttonBorderShape(.circle)
      .controlSize(.large)
      .padding(.horizontal, 16)
      .padding(.top, 8)

      GeometryReader { proxy in
        let size = MediaZoomGeometry.fittedSize(store.image.size, in: proxy.size)
        ZStack {
          Image(uiImage: store.image).resizable()
          InkCanvas(pixels: ImageDrawing.pixels(of: store.image), drawing: store.drawing) {
            store.send(.strokeFinished($0))
          }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }

      HStack(spacing: 0) {
        ForEach(ImageDrawing.Ink.allCases, id: \.self) { ink in
          Button { store.send(.inkSelected(ink)) } label: {
            Circle().fill(Color(uiColor: ink.color))
              .overlay { Circle().strokeBorder(.gray, lineWidth: 1) }
              .frame(width: 24, height: 24)
              .overlay {
                if store.drawing.ink == ink { Circle().stroke(.white, lineWidth: 2).padding(-3) }
              }
              .openCodeTapTarget()
          }
          .buttonStyle(.plain)
          .accessibilityLabel(ink.rawValue.capitalized)
          .accessibilityAddTraits(store.drawing.ink == ink ? .isSelected : [])
        }
      }
      .padding(.horizontal, 6)
      .openCodeGlass(in: .capsule, interactive: true) // tap-target: ok each swatch owns its own hit target
      .padding(.bottom, 16)
    }
    .disabled(store.isAdding)
    .background(.black)
    .preferredColorScheme(.dark)
    .interactiveDismissDisabled()
    .confirmationDialog("Discard drawing?", isPresented: $store.isConfirmingDiscard, titleVisibility: .visible) {
      Button("Discard Drawing", role: .destructive) { store.send(.discardConfirmed) }
      Button("Keep Drawing", role: .cancel) {}
    }
    .alert(
      "Couldn’t Add Drawing",
      isPresented: Binding(get: { store.failure != nil }, set: { if !$0 { store.send(.failureDismissed) } }),
      presenting: store.failure
    ) { _ in
      Button("OK", role: .cancel) { store.send(.failureDismissed) }
    } message: { failure in
      Text(failure.message)
    }
  }
}

/// UIKit owns touch sampling and the live stroke; only a finished stroke
/// reaches the reducer (`commit`). A cancelled touch never does.
private struct InkCanvas: UIViewRepresentable {
  let pixels: CGSize
  let drawing: ImageDrawing
  let commit: (ImageDrawing.Stroke) -> Void

  func makeUIView(context: Context) -> Surface { Surface() }
  func updateUIView(_ surface: Surface, context: Context) {
    surface.backgroundColor = .clear
    surface.isOpaque = false
    surface.pixels = pixels
    surface.drawing = drawing
    surface.commit = commit
    surface.isAccessibilityElement = true
    surface.accessibilityLabel = "Drawing canvas"
    surface.accessibilityTraits = .allowsDirectInteraction
    surface.accessibilityIdentifier = "image-drawing-canvas"
    surface.setNeedsDisplay()
  }

  final class Surface: UIView {
    var pixels: CGSize = .zero
    var drawing = ImageDrawing()
    var commit: ((ImageDrawing.Stroke) -> Void)?
    private var live: ImageDrawing.Stroke?

    override func draw(_ rect: CGRect) {
      guard let ctx = UIGraphicsGetCurrentContext(), min(pixels.width, pixels.height) > 0 else { return }
      ctx.scaleBy(x: bounds.width / pixels.width, y: bounds.height / pixels.height)
      let width = min(pixels.width, pixels.height) * 0.01
      for stroke in drawing.strokes { stroke.draw(in: ctx, width: width) }
      live?.draw(in: ctx, width: width)
    }

    private func point(_ touch: UITouch) -> CGPoint {
      let p = touch.preciseLocation(in: self)
      return CGPoint(x: p.x * pixels.width / bounds.width, y: p.y * pixels.height / bounds.height)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
      guard let touch = touches.first else { return }
      live = .init(ink: drawing.ink, points: [point(touch)])
      setNeedsDisplay()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
      guard let touch = touches.first else { return }
      for sample in event?.coalescedTouches(for: touch) ?? [touch] {
        let p = point(sample)
        if live?.points.last != p { live?.points.append(p) }
      }
      setNeedsDisplay()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
      touchesMoved(touches, with: event)
      if let live { commit?(live) }
      live = nil
      setNeedsDisplay()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
      live = nil
      setNeedsDisplay()
    }
  }
}
