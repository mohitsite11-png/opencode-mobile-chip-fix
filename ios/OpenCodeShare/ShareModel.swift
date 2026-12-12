import Foundation
import Observation
import UIKit
import UniformTypeIdentifiers

@MainActor @Observable
final class ShareModel {
  struct SharedImage: Identifiable {
    let id: UUID
    let jpeg: Data
    let preview: UIImage
  }

  enum Phase: Equatable {
    case composing
    case sending
    case sent
    /// Didn't go: the problem, with Try Again (when worth it) and Send Later.
    case failed(ShareComposition.Problem)
    /// Saved for the app; opening it is under way.
    case continuing
    /// Saved for the app, but it couldn't be opened from here.
    case continueManually
  }

  typealias Destination = ShareComposition.Destination

  let targets: ShareTargets?
  private let credentials: ShareCredentials?
  private let store: ShareHandoffStore?
  private let sender: (OpenCodeServer) -> ShareSender
  var images: [SharedImage] = []
  var files: [ComposerStagedFile] = []
  /// Shared text and links, in the order they were shared.
  var sharedText: [String] = []
  var message = ""
  var destination: Destination?
  var phase = Phase.composing
  var isLoading = true
  var skippedImageCount = 0
  var skippedFileCount = 0
  var saveError: String?
  /// One ID per message and destination: Try Again sends it again under the
  /// same ones; choosing another session makes new ones.
  private var messageID = ShareSendRequest.newMessageID()
  private var newSessionID = ServerID.newSessionID()
  /// Set once a send may have reached the server, so Send Later's send
  /// can't land twice.
  private var mayHaveReachedServer = false

  init(
    targets: ShareTargets?,
    credentials: ShareCredentials?,
    store: ShareHandoffStore?,
    conversation: String? = nil,
    sender: @escaping (OpenCodeServer) -> ShareSender = { ShareSender(server: $0) }
  ) {
    self.targets = targets
    // Credentials for another server than the sessions offered never send.
    self.credentials = credentials.flatMap { $0.serverID == targets?.serverID ? $0 : nil }
    self.store = store
    self.sender = sender
    destination = targets.flatMap { ShareComposition.initialDestination($0, conversation: conversation) }
  }

  var serverName: String { targets?.serverName ?? "your server" }

  var hasContent: Bool {
    !images.isEmpty || !files.isEmpty || !composedText.isEmpty
  }

  var isBusy: Bool {
    switch phase {
    case .sending, .sent, .continuing: true
    default: false
    }
  }

  /// Saved for the app: only Done (or Cancel) is left.
  private var isSaved: Bool { phase == .continueManually }

  var canSend: Bool {
    !isLoading && hasContent && destination != nil && !isBusy && !isSaved
  }

  var canContinue: Bool {
    !isLoading && destination != nil && store != nil && !isBusy && !isSaved
  }

  var composedText: String {
    ShareComposition.text(message: message, shared: sharedText)
  }

  /// Chips: New Session, then pinned and recent sessions.
  var sessions: [ShareTargets.Session] { targets?.sessions ?? [] }
  var projects: [ShareTargets.Project] { targets?.newSessionProjects ?? [] }

  func choose(_ destination: Destination) {
    guard !isBusy, destination != self.destination else { return }
    self.destination = destination
    // What a failed try may have left on the server belongs to the old
    // destination; this one gets its own IDs.
    messageID = ShareSendRequest.newMessageID()
    newSessionID = ServerID.newSessionID()
    mayHaveReachedServer = false
    if case .failed = phase { phase = .composing }
  }

  func load(_ providers: [NSItemProvider]) async {
    defer { isLoading = false }
    for provider in providers {
      switch await SharedItemLoader.load(
        provider,
        canAddImage: images.count < ShareHandoff.maximumImages,
        canAddFile: files.count < ShareHandoff.maximumFiles
      ) {
      case let .image(image?):
        images.append(SharedImage(id: UUID(), jpeg: image.jpeg, preview: image.preview))
      case .image(nil):
        skippedImageCount += 1
      case let .file(file?):
        files.append(file)
      case .file(nil):
        skippedFileCount += 1
      case let .text(text?):
        appendText(text)
      case .text(nil), nil:
        break
      }
    }
  }

  private func appendText(_ text: String) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    // Safari shares a page as both its link and the same text.
    guard !trimmed.isEmpty, !sharedText.contains(trimmed) else { return }
    sharedText.append(trimmed)
  }

  /// Removes this extension's temporary copies; a handoff has its own.
  func discardFiles() {
    for file in files { ComposerFileStaging.discard(file.url) }
  }

  // MARK: Send

  /// Sends from the sheet; on success, returns the session it went to.
  func send() async -> (serverKey: String, sessionID: String, title: String)? {
    guard canSend, let targets, let destination else { return nil }
    phase = .sending
    let text = composedText
    guard let credentials,
          let request = ShareComposition.request(
            to: destination, messageID: messageID, newSessionID: newSessionID, text: text,
            images: images.map { .init(data: $0.jpeg, mime: SharedImageEncoder.mime) },
            files: files, callbackURL: credentials.callbackURL
          )
    else {
      phase = .failed(ShareComposition.problem(nil, serverName: serverName))
      return nil
    }
    let started = ContinuousClock.now
    do throws(ShareSendFailure) {
      let sessionID = try await sender(credentials.server).send(request)
      // A fast send still shows the spinner for a beat before the checkmark.
      let remaining = ShareComposition.SendMotion.remainingSending(after: ContinuousClock.now - started)
      if remaining > .zero { try? await Task.sleep(for: remaining) }
      phase = .sent
      let title = if case .session = destination { destination.title } else { "New Session · \(destination.projectName)" }
      return (ShareConversation.serverKey(for: targets.serverID), sessionID, title)
    } catch {
      // Anything but a size refusal sent something: Send Later reuses the
      // IDs, which the server dedupes, so nothing lands twice.
      if error != .tooLarge { mayHaveReachedServer = true }
      phase = .failed(ShareComposition.problem(error, serverName: serverName))
      return nil
    }
  }

  // MARK: Hand to the app

  /// Send Later: the app sends it on its next return to the foreground.
  func sendLater() -> Bool {
    save(.send)
  }

  /// Continue in OpenCode: the session's draft, opened in the app.
  func saveToContinue() -> Bool {
    guard canContinue, save(.openInComposer) else { return false }
    phase = .continuing
    return true
  }

  private func save(_ delivery: ShareHandoff.Delivery) -> Bool {
    guard let targets, let store, let destination else { return false }
    let handoff = ShareComposition.handoff(
      targets: targets, destination: destination, text: composedText,
      imageIDs: images.map(\.id), files: files, delivery: delivery,
      messageID: delivery == .send && mayHaveReachedServer ? messageID : nil,
      newSessionID: delivery == .send && mayHaveReachedServer ? newSessionID : nil
    )
    do {
      try store.save(handoff, images: images.map(\.jpeg), files: files.map(\.url))
      discardFiles()
      return true
    } catch {
      saveError = "Try again. If it keeps happening, free up some storage on this iPhone."
      return false
    }
  }
}
