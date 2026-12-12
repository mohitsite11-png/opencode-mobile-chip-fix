import ComposableArchitecture
import Foundation

extension SessionFeature {
  nonisolated struct AuthoritativeRefresh: Equatable, Sendable {
    var observed: OpenCodeSession
    var items: [OpenCodeTranscriptItem]
    var scope: Scope
    var context: OpenCodeContextReading = .inconclusive
    /// `observed` was read now; otherwise it's the copy the refresh started
    /// from, which may predate a model this screen has since applied.
    var observedIsRead = false
    /// When the transcript window was decoded from a `/message` response,
    /// `pageCursor` carries the server's `cursor.next` (`nil` when exhausted).
    /// `nil` when `transcript` was stubbed without wire decoding.
    var pageCursor: PageCursor? = nil

    struct PageCursor: Equatable, Sendable {
      var next: String?
    }

    enum Scope: Equatable, Sendable {
      case page
      case message(String)
    }
  }

  enum SendTarget {
    case existing(sessionID: String)
    case newSession(directory: String)
  }
}

extension SessionFeature.Action.AllCasePaths {
  var dictationReady: AnyCasePath<SessionFeature.Action, Void> {
    dictation.ready
  }
  var dictationUpdated: AnyCasePath<SessionFeature.Action, (String, recording: Int)> {
    dictation.updated
  }
  var dictationStopped: AnyCasePath<SessionFeature.Action, (errorMessage: String?, recording: Int)> {
    dictation.stopped
  }
  var requestsAutoRetry: AnyCasePath<SessionFeature.Action, Void> {
    requestDock.autoRetry
  }
  var requestBarSent: AnyCasePath<SessionFeature.Action, String> {
    requestDock.barSent
  }
  var requestResponseFinished: AnyCasePath<SessionFeature.Action, (sessionID: String, requestID: String, OpenCodeClientError?, dismissal: Bool)> {
    requestDock.responseFinished
  }
  var fileUploadFinished: AnyCasePath<SessionFeature.Action, (id: UUID, Result<String, OpenCodeClientError>)> {
    composerAttachments.fileUploadFinished
  }
  var locationResponse: AnyCasePath<SessionFeature.Action, Result<SharedLocation, LocationClientError>> {
    composerAttachments.locationResponse
  }
}
