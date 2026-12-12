import ComposableArchitecture
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Sends feedback to Bellhop, and says what the form opens with.
nonisolated struct FeedbackClient: Sendable {
  var isAvailable: @Sendable () -> Bool = { false }
  var environment: @Sendable () -> FeedbackEnvironment = { .current }
  var send: @Sendable (FeedbackRequest) async -> Result<FeedbackReceipt, FeedbackFailure> = { _ in .failure(.unavailable) }
}

nonisolated extension FeedbackClient: DependencyKey {
  static let liveValue = Self(
    isAvailable: { FeedbackConfiguration.isAvailable },
    environment: { .current },
    send: { request in
      guard let key = FeedbackConfiguration.reportKey else { return .failure(.unavailable) }
      let session = URLSession(configuration: .ephemeral)
      defer { session.finishTasksAndInvalidate() }
      return await FeedbackSender.send(request.urlRequest(key: key)) { urlRequest in
        let (data, response) = try await session.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
      } sleep: { seconds in
        try? await Task.sleep(for: .seconds(seconds))
      }
    }
  )
  static let testValue = Self()
}

nonisolated extension DependencyValues {
  var feedback: FeedbackClient {
    get { self[FeedbackClient.self] }
    set { self[FeedbackClient.self] = newValue }
  }
}

/// The send's retries (Bellhop's checklist): network failures and 5xx a few
/// times with backoff; `409 request_pending` and `429` after `Retry-After`;
/// no other 4xx. Every attempt is the same request, key included.
nonisolated enum FeedbackSender {
  static let attempts = 4
  /// A longer wait than this isn't worth holding the form for.
  static let longestWait = 20.0

  static func send(
    _ request: URLRequest,
    transport: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse),
    sleep: @Sendable (Double) async -> Void
  ) async -> Result<FeedbackReceipt, FeedbackFailure> {
    var failure = FeedbackFailure.offline
    for attempt in 1...attempts {
      if Task.isCancelled { return .failure(failure) }
      let backoff = Double(1 << (attempt - 1))
      do {
        let (data, response) = try await transport(request)
        switch response.statusCode {
        case 200..<300:
          guard let receipt = try? JSONDecoder().decode(FeedbackReceipt.self, from: data) else { return .failure(.server) }
          AppLog.network.notice("Feedback sent status=\(response.statusCode) attempt=\(attempt)")
          return .success(receipt)
        case 409, 429:
          failure = response.statusCode == 429 ? .rateLimited : .server
          let wait = response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? backoff
          AppLog.network.notice("Feedback asked to wait status=\(response.statusCode) seconds=\(Int(wait))")
          guard attempt < attempts, wait <= longestWait else { return .failure(failure) }
          await sleep(max(wait, 1))
        case 500...:
          failure = .server
          AppLog.network.notice("Feedback server error status=\(response.statusCode) attempt=\(attempt)")
          if attempt < attempts { await sleep(backoff) }
        default:
          let code = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error.code ?? "unknown"
          AppLog.network.error("Feedback refused status=\(response.statusCode) code=\(code)")
          switch response.statusCode {
          case 413: return .failure(.tooLarge)
          case 415: return .failure(.badImage)
          case 401, 403, 404: return .failure(.unavailable)
          default: return .failure(.rejected)
          }
        }
      } catch {
        failure = .offline
        AppLog.network.notice("Feedback send failed attempt=\(attempt) error=\((error as? URLError)?.code.rawValue ?? 0)")
        if attempt < attempts { await sleep(backoff) }
      }
    }
    return .failure(failure)
  }

  private struct ErrorBody: Decodable {
    struct Detail: Decodable { var code: String }
    var error: Detail
  }
}

/// The form's pictures: the app's own window as the form opens, and photos
/// the person adds. Every image leaves as a JPEG at 80%, at most 2048 px on
/// its longest side.
nonisolated struct FeedbackCaptureClient: Sendable {
  struct Capture: Equatable, Sendable {
    var screenshot: Data?
    /// The screen on top (`.screenName`), when one named itself.
    var screen: String?
  }

  var capture: @MainActor @Sendable () -> Capture = { Capture() }
  /// A picked photo, re-encoded; nil when it isn't an image.
  var prepare: @Sendable (Data) async -> Data? = { _ in nil }
}

nonisolated extension FeedbackCaptureClient: DependencyKey {
  static let liveValue = Self(
    capture: {
      let screen = VisibleScreen.current
      let screenshot = ScreenCaptureFeedback.capture(in: WindowSnapshot.keyWindow?.windowScene, optional: { FeedbackImage.windowJPEG() })
      return Capture(screenshot: screenshot, screen: screen)
    },
    prepare: { FeedbackImage.jpeg(from: $0) }
  )
  static let testValue = Self()
}

nonisolated extension DependencyValues {
  var feedbackCapture: FeedbackCaptureClient {
    get { self[FeedbackCaptureClient.self] }
    set { self[FeedbackCaptureClient.self] = newValue }
  }
}

nonisolated enum FeedbackImage {
  static let longestSide: CGFloat = 2048
  static let quality: CGFloat = 0.8

  /// The window in use, never the device's screen. Refused where problem
  /// reports' screenshots are (`ScreenshotPolicy.problemReport`): in the
  /// background, on Settings and other marked screens, and over a password.
  @MainActor
  static func windowJPEG() -> Data? {
    guard let window = WindowSnapshot.keyWindow, window.bounds.width > 0, window.bounds.height > 0,
          WindowSnapshot.isAllowed(
            applicationState: UIApplication.shared.applicationState,
            credentialSurfaces: ScreenshotPolicy.problemReport.markedSurfaces(CredentialSurface.marks),
            firstResponder: window.firstResponder
          ),
          !ScreenshotPolicy.problemReport.refusesFields(in: window)
    else { return nil }
    let target = window.rootViewController?.view ?? window
    let bounds = target.bounds.width > 0 && target.bounds.height > 0 ? target.bounds : window.bounds
    let format = UIGraphicsImageRendererFormat(for: window.traitCollection)
    format.scale = min(window.traitCollection.displayScale, longestSide / max(bounds.width, bounds.height))
    format.opaque = true
    let image = UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
      target.drawHierarchy(in: bounds, afterScreenUpdates: false)
    }
    return image.jpegData(compressionQuality: quality)
  }

  /// Any image the system reads (HEIC included), turned upright and
  /// re-encoded, so nothing but a complete JPEG is sent.
  static func jpeg(from data: Data) -> Data? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: longestSide,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    return CGImageDestinationFinalize(destination) ? output as Data : nil
  }
}
