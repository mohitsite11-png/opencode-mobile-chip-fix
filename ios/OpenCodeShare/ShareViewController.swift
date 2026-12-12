import Intents
import SwiftUI
import UIKit

/// The share sheet's principal class: hosts `ShareView`, sends from here
/// (`ShareSender`), and hands the rest to the app (ShareHandoff.swift).
final class ShareViewController: UIViewController {
  private var model: ShareModel?
  private var loading: Task<Void, Never>?

  override func viewDidLoad() {
    super.viewDidLoad()
    // A Share Sheet suggestion names its session (`ShareSuggestion`).
    let conversation = (extensionContext?.intent as? INSendMessageIntent)?.conversationIdentifier
    let model = ShareModel(
      targets: ShareTargets.load(),
      credentials: ShareCredentialStore.live.load(),
      store: ShareHandoffStore.live,
      conversation: conversation
    )
    self.model = model
    let host = UIHostingController(rootView: ShareView(
      model: model,
      onCancel: { [weak self] in
        // From Send until it closes, the sheet is the send's to end.
        guard !model.isBusy, let self, !self.completed else { return }
        self.completed = true
        model.discardFiles()
        self.extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
      },
      onSend: { [weak self] in self?.send() },
      onSendLater: { [weak self] in
        if model.sendLater() { self?.finish() }
      },
      onContinue: { [weak self] in self?.continueInApp() },
      onDone: { [weak self] in self?.finish() }
    ))
    addChild(host)
    host.view.frame = view.bounds
    host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(host.view)
    host.didMove(toParent: self)

    let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
      .flatMap { $0.attachments ?? [] }
    loading = Task { await model.load(providers) }
  }

  /// However the sheet goes (a swipe down included), its own copies of
  /// shared files go with it; a saved share keeps its own.
  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    loading?.cancel()
    model?.discardFiles()
  }

  /// The request completes or cancels once.
  private var completed = false

  private func finish() {
    guard !completed else { return }
    completed = true
    extensionContext?.completeRequest(returningItems: nil)
  }

  /// Waits for the server to take it, shows the checkmark, then goes.
  private func send() {
    guard let model, model.canSend else { return }
    Task {
      let images = model.images.count, files = model.files.count, text = model.composedText
      guard let sent = await model.send() else { return }
      model.discardFiles()
      // The suggestion and the notification go, side by side and off the
      // main actor, while the checkmark lands; the sheet closes once both
      // have, or a second after the checkmark at most.
      let body = ShareComposition.notificationBody(text: text, images: images, files: files)
      let followUp = Task.detached {
        async let donated: Void = ShareSuggestion.donate(serverKey: sent.serverKey, sessionID: sent.sessionID, title: sent.title)
        async let notified: Void = ShareNotifier.sent(
          title: sent.title, body: body, serverKey: sent.serverKey, sessionID: sent.sessionID
        )
        _ = await (donated, notified)
      }
      try? await Task.sleep(for: ShareComposition.SendMotion.closeDelay)
      await Self.first(of: followUp, orAfter: .milliseconds(720))
      finish()
    }
  }

  /// Returns when `task` ends or `limit` passes, whichever is first; the
  /// task carries on either way.
  private static func first(of task: Task<Void, Never>, orAfter limit: Duration) async {
    let (ended, continuation) = AsyncStream<Void>.makeStream()
    let waiter = Task { await task.value; continuation.finish() }
    let timer = Task { try? await Task.sleep(for: limit); continuation.finish() }
    for await _ in ended {}
    waiter.cancel()
    timer.cancel()
  }

  /// Saves the share as the session's draft, then opens the app on it. A
  /// share extension has no API to open its app: like Telegram's Share to
  /// Story and Bluesky's extension, it asks the `UIApplication` found up the
  /// responder chain. Apple may close that path, so a notification to tap
  /// stands in when the app doesn't open.
  private func continueInApp() {
    guard let model, model.saveToContinue() else { return }
    let title = model.destination?.title ?? "OpenCode"
    openApp(ShareConversation.continueURL) { [weak self] opened in
      Task { @MainActor in
        if opened {
          self?.finish()
        } else if await ShareNotifier.continueInApp(title: title) {
          self?.finish()
        } else {
          model.phase = .continueManually
        }
      }
    }
  }

  private func openApp(_ url: URL, completion: @escaping @Sendable (Bool) -> Void) {
#if APP_STORE
    // The App Store build skips the responder-chain open: the notification opens the app.
    completion(false)
#else
    var responder: UIResponder? = self
    while let current = responder {
      if let application = current as? UIApplication {
        application.open(url, options: [:], completionHandler: completion)
        return
      }
      responder = current.next
    }
    completion(false)
#endif
  }
}
