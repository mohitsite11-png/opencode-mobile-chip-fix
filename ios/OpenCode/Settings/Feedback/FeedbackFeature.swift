import ComposableArchitecture
import Foundation
import PhotosUI
import Sharing
import SwiftUI

/// Send Feedback (docs/drawer-and-settings.md#send-feedback): a short form
/// that posts to the team's inbox. Home keeps one, and presents its sheet
/// while `form` is set.
@Reducer
struct FeedbackFeature {
  @ObservableState
  struct State: Equatable {
    var form: Form?
  }

  struct Form: Equatable {
    var context: FeedbackContext
    var draft = FeedbackDraft()
    var images: [Picture] = []
    var isAddingImages = false
    var phase = Phase.composing
    /// The last send, kept while nothing it sent has changed: Try Again
    /// repeats it under the same key.
    var request: FeedbackRequest?

    var canSend: Bool { !draft.trimmedMessage.isEmpty && phase != .sending && !isAddingImages }
    var remainingImages: Int { max(0, FeedbackConfiguration.maxImages - images.count) }
  }

  struct Picture: Equatable, Identifiable {
    var id: UUID
    var jpeg: Data
  }

  enum Phase: Equatable {
    case composing
    case sending
    case failed(String)
    case sent(emailPending: Bool)
  }

  enum Action: Equatable {
    /// Send Feedback was chosen: the window is captured, then the form opens.
    case requested(FeedbackContext)
    case opened(FeedbackContext, FeedbackCaptureClient.Capture)
    case draftChanged(FeedbackDraft)
    case photosPicked([PhotosPickerItem])
    case photosPrepared([Data])
    case imageRemoved(UUID)
    case sendTapped
    case sendFinished(Result<FeedbackReceipt, FeedbackFailure>)
    case cancelTapped
    case doneTapped
    case dismissed
  }

  nonisolated enum CancelID: Hashable, Sendable { case send, photos }

  @Dependency(\.feedback) var feedback
  @Dependency(\.feedbackCapture) var capture
  @Dependency(\.haptics) var haptics
  @Dependency(\.uuid) var uuid

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case let .requested(context):
        guard state.form == nil, feedback.isAvailable() else { return .none }
        return .run { [capture] send in
          await send(.opened(context, await capture.capture()))
        }

      case let .opened(context, captured):
        guard state.form == nil else { return .none }
        var form = Form(context: context)
        if let screen = captured.screen { form.context.screen = screen }
        if let screenshot = captured.screenshot { form.images = [Picture(id: uuid(), jpeg: screenshot)] }
        state.form = form
        return .none

      case let .draftChanged(draft):
        guard state.form != nil, state.form?.phase != .sending, state.form?.draft != draft else { return .none }
        state.form?.draft = draft
        state.form?.edited()
        return .none

      case let .photosPicked(items):
        guard let form = state.form, form.phase != .sending, !items.isEmpty else { return .none }
        let items = Array(items.prefix(form.remainingImages))
        guard !items.isEmpty else { return .none }
        state.form?.isAddingImages = true
        return .run { [capture] send in
          var prepared: [Data] = []
          for item in items {
            guard let data = try? await item.loadTransferable(type: Data.self),
                  let jpeg = await capture.prepare(data) else { continue }
            prepared.append(jpeg)
          }
          await send(.photosPrepared(prepared))
        }
        .cancellable(id: CancelID.photos, cancelInFlight: true)

      case let .photosPrepared(images):
        guard let form = state.form else { return .none }
        state.form?.isAddingImages = false
        let added = images.prefix(form.remainingImages).map { Picture(id: uuid(), jpeg: $0) }
        guard !added.isEmpty else { return .none }
        state.form?.images += added
        state.form?.edited()
        return .none

      case let .imageRemoved(id):
        guard state.form?.phase != .sending, state.form?.images.contains(where: { $0.id == id }) == true else { return .none }
        state.form?.images.removeAll { $0.id == id }
        state.form?.edited()
        return .none

      case .sendTapped:
        guard let form = state.form, form.canSend else { return .none }
        guard form.draft.hasValidEmail else {
          haptics.play(.warning)
          state.form?.phase = .failed("That email address doesn’t look right. Fix it, or clear it to send without one.")
          return .none
        }
        guard let request = form.request ?? makeRequest(form) else {
          state.form?.phase = .failed(FeedbackFailure.rejected.message)
          return .none
        }
        haptics.play(.confirm)
        state.form?.request = request
        state.form?.phase = .sending
        return .run { [feedback] send in
          await send(.sendFinished(await feedback.send(request)))
        }
        .cancellable(id: CancelID.send, cancelInFlight: true)

      case let .sendFinished(.success(receipt)):
        guard state.form?.phase == .sending else { return .none }
        haptics.play(.success)
        state.form?.request = nil
        state.form?.phase = .sent(emailPending: receipt.emailPending)
        return .none

      case let .sendFinished(.failure(failure)):
        guard state.form?.phase == .sending else { return .none }
        haptics.play(.error)
        state.form?.phase = .failed(failure.message)
        return .none

      case .cancelTapped, .doneTapped, .dismissed:
        guard state.form != nil else { return .none }
        state.form = nil
        return .merge(.cancel(id: CancelID.send), .cancel(id: CancelID.photos))
      }
    }
  }

  /// The request for this draft, with the install's ID when it has an email.
  private func makeRequest(_ form: Form) -> FeedbackRequest? {
    var installID: String?
    if !form.draft.isAnonymous {
      @Shared(.feedbackInstallID) var saved
      if saved.isEmpty {
        let made = uuid().uuidString.lowercased()
        $saved.withLock { $0 = made }
      }
      installID = saved
    }
    let payload = FeedbackPayload(draft: form.draft, context: form.context, environment: feedback.environment(), installID: installID)
    return try? FeedbackRequest(payload: payload, images: form.images.map(\.jpeg), id: uuid())
  }
}

extension FeedbackFeature.Form {
  /// Something the send carries changed: the next Send is a new one.
  fileprivate mutating func edited() {
    request = nil
    if case .failed = phase { phase = .composing }
  }
}

extension HomeFeature.State {
  /// Where a session's Send Feedback was chosen. The screen's own name
  /// (`.screenName`) replaces `screen` when the form opens.
  var feedbackContext: FeedbackContext {
    let detail = topDetail
    return FeedbackContext(
      screen: detail?.session == nil ? "New Session" : "Session",
      instance: server.friendlyName,
      model: detail?.currentModel.map { "\($0.providerID)/\($0.id)" },
      agent: detail?.session?.agent ?? detail?.sendAgent
    )
  }
}
