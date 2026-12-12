import ComposableArchitecture
import PhotosUI
import SwiftUI

extension View {
  /// Presents Send Feedback's sheet over Home, Settings included.
  func feedbackForm(_ store: StoreOf<FeedbackFeature>) -> some View {
    modifier(FeedbackFormModifier(store: store))
  }
}

private struct FeedbackFormModifier: ViewModifier {
  let store: StoreOf<FeedbackFeature>

  func body(content: Content) -> some View {
    content.sheet(
      isPresented: Binding(
        get: { store.form != nil },
        set: { if !$0 { store.send(.dismissed) } }
      )
    ) {
      FeedbackSheet(store: store)
    }
  }
}

struct FeedbackSheet: View {
  let store: StoreOf<FeedbackFeature>
  @State private var picked: [PhotosPickerItem] = []
  @Environment(\.accessibilityReduceMotion) private var reducedMotion

  var body: some View {
    NavigationStack {
      Group {
        if let form = store.form {
          if case let .sent(emailPending) = form.phase {
            FeedbackThanks(emailPending: emailPending, wasAnonymous: form.draft.isAnonymous) { store.send(.doneTapped) }
          } else {
            fields(form)
          }
        }
      }
      .navigationTitle("Send Feedback")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        if let form = store.form, !form.phase.isSent {
          ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") { store.send(.cancelTapped) }
              .accessibilityIdentifier("feedback-cancel")
          }
          // In the bar, where the keyboard never covers it.
          ToolbarItem(placement: .confirmationAction) {
            if form.phase == .sending {
              ProgressView()
                .accessibilityLabel("Sending")
                .accessibilityIdentifier("feedback-sending")
            } else {
              Button("Send") { store.send(.sendTapped) }
                .disabled(!form.canSend)
                .accessibilityIdentifier("feedback-send")
            }
          }
        }
      }
    }
    .screenName("Send Feedback")
    .interactiveDismissDisabled(store.form?.phase == .sending)
    .accessibilityIdentifier("feedback-sheet")
  }

  private func fields(_ form: FeedbackFeature.Form) -> some View {
    let sending = form.phase == .sending
    return ScrollViewReader { proxy in
    Form {
      if case let .failed(message) = form.phase {
        Section {
          Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(.subheadline)
            .accessibilityIdentifier("feedback-error")
        }
        .id(Self.errorID)
      }
      Section {
        Picker("Category", selection: draft(\.category)) {
          ForEach(FeedbackCategory.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .accessibilityIdentifier("feedback-category")
      }
      Section {
        TextField("Subject (optional)", text: draft(\.subject))
          .accessibilityIdentifier("feedback-subject")
        TextField("What happened, or what would you like?", text: draft(\.message), axis: .vertical)
          .lineLimit(5...12)
          .accessibilityIdentifier("feedback-message")
      }
      Section {
        FeedbackPictures(
          images: form.images,
          remaining: form.remainingImages,
          isAdding: form.isAddingImages,
          picked: $picked
        ) { store.send(.imageRemoved($0)) }
          .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
      } header: {
        Text("Screenshots")
      } footer: {
        Text("Up to \(FeedbackConfiguration.maxImages) images. Remove any you don’t want to send.")
      }
      Section {
        TextField("Email (optional)", text: draft(\.email))
          .keyboardType(.emailAddress)
          .textContentType(.emailAddress)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .accessibilityIdentifier("feedback-email")
      } footer: {
        Text(form.draft.isAnonymous
          ? "Without an email, this is sent anonymously and the team can’t reply. Your message, images, app version and device model are still sent."
          : "The team can reply to this address. Your app version, device model, the screen you were on and your server’s name are sent with it.")
          .accessibilityIdentifier("feedback-email-footer")
      }
    }
    .disabled(sending)
    .scrollDismissesKeyboard(.interactively)
    .onChange(of: picked) { _, items in
      guard !items.isEmpty else { return }
      store.send(.photosPicked(items))
      picked = []
    }
    // The reason a send failed sits at the top: bring it into view.
    .onChange(of: form.phase.isFailed) { _, failed in
      guard failed else { return }
      withAnimation(Motion.layout.animation(reduceMotion: reducedMotion)) { proxy.scrollTo(Self.errorID, anchor: .top) }
    }
    }
  }

  private static let errorID = "feedback-error"

  private func draft<Value>(_ keyPath: WritableKeyPath<FeedbackDraft, Value>) -> Binding<Value> {
    Binding(
      get: { (store.form?.draft ?? FeedbackDraft())[keyPath: keyPath] },
      set: { value in
        guard var draft = store.form?.draft else { return }
        draft[keyPath: keyPath] = value
        store.send(.draftChanged(draft))
      }
    )
  }
}

extension FeedbackFeature.Phase {
  var isSent: Bool {
    if case .sent = self { true } else { false }
  }

  var isFailed: Bool {
    if case .failed = self { true } else { false }
  }
}

/// The form's images in a row, each with its remove button, then Add.
private struct FeedbackPictures: View {
  let images: [FeedbackFeature.Picture]
  let remaining: Int
  let isAdding: Bool
  @Binding var picked: [PhotosPickerItem]
  let remove: (UUID) -> Void

  nonisolated static let height: CGFloat = 132
  nonisolated static let width: CGFloat = 76

  var body: some View {
    ScrollView(.horizontal) {
      HStack(spacing: 12) {
        ForEach(images) { image in
          FeedbackThumbnail(picture: image)
            .equatable()
            .overlay(alignment: .topTrailing) {
              Button { remove(image.id) } label: {
                Image(systemName: "xmark.circle.fill")
                  .font(.title3)
                  .symbolRenderingMode(.palette)
                  .foregroundStyle(.white, .black.opacity(0.6))
              }
              .buttonStyle(.plain)
              .openCodeTapTarget()
              .offset(x: 14, y: -14)
              .accessibilityLabel("Remove Image")
              .accessibilityIdentifier("feedback-image-remove")
            }
        }
        if remaining > 0 {
          PhotosPicker(selection: $picked, maxSelectionCount: remaining, matching: .images) {
            VStack(spacing: 6) {
              if isAdding { ProgressView() } else { Image(systemName: "plus").font(.title3) }
              Text("Add").font(.footnote)
            }
            .foregroundStyle(.secondary)
            .frame(width: Self.width, height: Self.height)
            .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 10))
            .contentShape(.rect)
          }
          .buttonStyle(.plain)
          .disabled(isAdding)
          .accessibilityLabel("Add Image")
          .accessibilityIdentifier("feedback-image-add")
        }
      }
      .padding(.top, 8)
      .padding(.trailing, 8)
    }
    .scrollIndicators(.hidden)
    .scrollClipDisabled()
  }
}

/// Decodes once per image: the form's body runs on every keystroke.
private struct FeedbackThumbnail: View, Equatable {
  let picture: FeedbackFeature.Picture
  @State private var image: UIImage?

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.picture.id == rhs.picture.id }

  var body: some View {
    ZStack {
      Color(.tertiarySystemFill)
      if let image {
        Image(uiImage: image)
          .resizable()
          .scaledToFill()
      }
    }
    .frame(width: FeedbackPictures.width, height: FeedbackPictures.height)
    .clipShape(.rect(cornerRadius: 10))
    .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color(.separator), lineWidth: 0.5) }
    .accessibilityLabel("Screenshot")
    .task(id: picture.id) {
      let side = FeedbackPictures.height * 3
      image = await UIImage(data: picture.jpeg)?.byPreparingThumbnail(ofSize: CGSize(width: side, height: side))
    }
  }
}

private struct FeedbackThanks: View {
  let emailPending: Bool
  let wasAnonymous: Bool
  let done: () -> Void

  private var detail: String {
    if emailPending {
      "If the team replies, you’ll get an email. You’ll need to confirm your address once."
    } else if wasAnonymous {
      "It was sent anonymously, so the team can’t reply."
    } else {
      "The team reads everything that comes in."
    }
  }

  var body: some View {
    VStack(spacing: 12) {
      Spacer()
      Image(systemName: "checkmark.circle.fill")
        .font(.system(size: 52))
        .foregroundStyle(.green)
        .accessibilityHidden(true)
      Text("Thanks for the Feedback")
        .font(.title3.weight(.semibold))
        .accessibilityAddTraits(.isHeader)
      Text(detail)
        .font(.body)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .accessibilityIdentifier("feedback-thanks-detail")
      Spacer()
      Button(action: done) {
        Text("Done").font(.headline).frame(maxWidth: .infinity)
      }
      .openCodeSecondaryButton()
      .accessibilityIdentifier("feedback-done")
    }
    .padding(.horizontal, 24)
    .padding(.bottom, 24)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}
