import ComposableArchitecture
import Foundation

/// The in-app browser (Experimental → In-App Browser): a web page pushed
/// onto the session's stack like a detail screen (D-40, Push In). Its glass
/// bar goes back and forward through the page's history, shares it, opens it
/// in Safari, and asks about it: the question goes to the session with the
/// page attached, and a capsule says when the reply is ready. Going back from
/// the first page (the back button, the edge swipe, VoiceOver's escape)
/// closes it. The web view itself lives in `BrowserWebViews`, keyed by
/// `pageID`.
@Reducer
struct BrowserFeature {
  @ObservableState
  struct State: Equatable {
    /// One browser visit's web view. A new link starts a new one.
    var pageID: UUID?
    /// The link that opened this visit, and where the page is now.
    var openedURL: URL?
    var url: URL?
    var title = ""
    var canGoBack = false
    var canGoForward = false
    var isLoading = false
    /// The Ask composer over the bar, and what's typed in it.
    var isAsking = false
    var askDraft = ""
    /// Scene hosting the open page's window, so external opens stay with it.
    var sceneID: String?
    /// The last question asked from this page; its reply shows in the capsule.
    var peekMessageID: String?

    var isOpen: Bool { pageID != nil }

    /// Whether `url` is this visit's page, compared without tracking
    /// parameters, fragments, or a trailing slash.
    func shows(_ url: URL) -> Bool {
      let key = LinkPreviewPolicy.normalized(url) ?? url
      return [openedURL, self.url].contains { $0.map { LinkPreviewPolicy.normalized($0) ?? $0 } == key }
    }
    var host: String { url.flatMap(BrowserLinkPolicy.displayHost) ?? "" }
    /// The title the bar shows: the page's, or its host while loading.
    var displayTitle: String {
      title.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? host
    }

    /// What a question from here asks the page reader for.
    var shareRequest: PageShareRequest? {
      guard let pageID, let url else { return nil }
      return PageShareRequest(pageID: pageID, url: url, title: displayTitle)
    }

    /// What the voice agent is told you're looking at.
    var viewing: VoiceViewingPage? {
      guard let url, pageID != nil else { return nil }
      return VoiceViewingPage(url: url, title: displayTitle, isOpen: true)
    }

    var canSendAsk: Bool {
      !askDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    struct Snapshot: Equatable {
      var pageID: UUID
      var openedURL: URL
      var url: URL
      var displayTitle: String
      var host: String
      var isLoading: Bool
      var canGoBack: Bool
      var canGoForward: Bool
      var isAsking: Bool
      var askDraft: String

      var canSendAsk: Bool {
        !askDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      }

      /// Active snapshot while open, or `closing` while a closed page slides off the stack.
      static func displayed(live: Self?, closing: Self?) -> Self? {
        live ?? closing
      }
    }

    var snapshot: Snapshot? {
      guard let pageID, let url else { return nil }
      return Snapshot(
        pageID: pageID,
        openedURL: openedURL ?? url,
        url: url,
        displayTitle: displayTitle,
        host: host,
        isLoading: isLoading,
        canGoBack: canGoBack,
        canGoForward: canGoForward,
        isAsking: isAsking,
        askDraft: askDraft
      )
    }

    /// Starts a visit for `url` and returns any prior `pageID` to discard.
    @discardableResult
    mutating func open(_ url: URL, id: UUID) -> UUID? {
      let previous = pageID
      self = State(pageID: id, openedURL: url, url: url, isLoading: true)
      return previous
    }

    /// Closes the visit and returns any open `pageID` to discard.
    @discardableResult
    mutating func close() -> UUID? {
      let previous = pageID
      self = State()
      return previous
    }

    /// Consumes the Ask draft for submission against the open page, recording
    /// `messageID` so the reply capsule tracks its answer.
    mutating func takeAsk(
      messageID: @autoclosure () -> String
    ) -> (text: String, page: PageShareRequest, messageID: String)? {
      let text = askDraft.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty, let page = shareRequest else { return nil }
      let id = messageID()
      askDraft = ""
      isAsking = false
      peekMessageID = id
      return (text, page, id)
    }
  }

  enum Action: Equatable {
    /// A public web link tapped in a reply.
    case open(URL)
    /// Back from the first page: the page leaves the stack.
    case closeTapped
    case backTapped
    case forwardTapped
    case addressTapped
    case safariTapped
    case askTapped
    case askDismissed
    case askDraftChanged(String)
    /// Ask's Send. `SessionFeature` sends the draft with the page attached.
    case askSent
    case navigated(url: URL, title: String)
    case titleChanged(String)
    case loadingChanged(Bool)
    case canGoBackChanged(Bool)
    case canGoForwardChanged(Bool)
    case sceneChanged(String?)
    case externalURLRequested(URL, sceneID: String?)
    case pairingLinkTapped(URL)
    case linkMenu(LinkMenuAction, URL)
  }

  @Dependency(\.uuid) var uuid
  @Dependency(\.sceneWindow) var sceneWindow
  @Dependency(\.pageReader) var pageReader

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case let .open(url):
        // The same page (a link card or the link again) is already on top.
        if state.isOpen, state.shows(url) { return .none }
        return discard(state.open(url, id: uuid()))

      case .closeTapped:
        return discard(state.close())

      case .backTapped:
        guard let id = state.pageID, state.canGoBack else { return .none }
        return .run { _ in await pageReader.goBack(id) }

      case .forwardTapped:
        guard let id = state.pageID, state.canGoForward else { return .none }
        return .run { _ in await pageReader.goForward(id) }

      case .addressTapped:
        guard let id = state.pageID else { return .none }
        return .run { _ in await pageReader.scrollToTop(id) }

      case .safariTapped:
        guard state.isOpen, let url = state.url, !OpenCodePairingLink.shouldHandleOpenURL(url) else { return .none }
        let openExternal = pageReader.openExternal
        let sceneID = state.sceneID ?? sceneWindow.sceneID
        return .run { _ in await openExternal(url, sceneID) }

      case .askTapped:
        guard state.isOpen else { return .none }
        state.isAsking = true
        return .none

      case .askDismissed:
        guard state.isOpen else { return .none }
        state.isAsking = false
        return .none

      case let .askDraftChanged(text):
        guard state.isOpen else { return .none }
        state.askDraft = text
        return .none

      case .askSent:
        return .none

      case let .navigated(url, title):
        guard state.isOpen else { return .none }
        state.url = url
        state.title = title
        return .none

      case let .titleChanged(title):
        guard state.isOpen else { return .none }
        state.title = title
        return .none

      case let .loadingChanged(loading):
        guard state.isOpen else { return .none }
        state.isLoading = loading
        return .none

      case let .canGoBackChanged(canGoBack):
        guard state.isOpen else { return .none }
        state.canGoBack = canGoBack
        return .none

      case let .canGoForwardChanged(canGoForward):
        guard state.isOpen else { return .none }
        state.canGoForward = canGoForward
        return .none

      case let .sceneChanged(sceneID):
        guard state.isOpen, state.sceneID != sceneID else { return .none }
        state.sceneID = sceneID
        return .none

      case let .externalURLRequested(url, sceneID):
        guard state.isOpen, !OpenCodePairingLink.shouldHandleOpenURL(url) else { return .none }
        let openExternal = pageReader.openExternal
        let origin = sceneID ?? state.sceneID ?? sceneWindow.sceneID
        return .run { _ in await openExternal(url, origin) }

      case .pairingLinkTapped, .linkMenu:
        return .none
      }
    }
  }

  private func discard(_ id: UUID?) -> Effect<Action> {
    guard let id else { return .none }
    return .run { _ in await pageReader.discard(id) }
  }
}

/// Status of the session reply for the last question asked from an open page.
nonisolated enum BrowserReplyStatus: Equatable, Sendable {
  case working
  case needsInput
  case ready

  var goesBack: Bool { self != .working }
}

/// What a send asks of the open page.
nonisolated struct PageShareRequest: Equatable, Sendable {
  var pageID: UUID
  var url: URL
  var title: String
}

/// The page the voice agent hears about.
nonisolated struct VoiceViewingPage: Equatable, Sendable {
  var url: URL
  var title: String
  var isOpen: Bool
}
