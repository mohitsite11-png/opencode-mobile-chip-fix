import Foundation
import Synchronization
import Darwin

/// Display/share-only evidence. Never interpolate this value into AppLog.
nonisolated struct ConnectionFailureDetail: Equatable, Sendable {
  let endpoint: String
  let host: String
  let urlErrorCode: Int?
  let statusCode: Int?
  let addresses: [String]

  init(url: URL, error: any Error, addresses: [String] = []) {
    let host = url.host() ?? ""
    self.host = host
    let scheme = url.scheme?.lowercased() ?? "https"
    let port = url.port ?? (scheme == "https" ? 443 : 80)
    endpoint = "\(scheme)://\(host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host):\(port)"
    let nsError = error as NSError
    urlErrorCode = (error as? OpenCodeClientError)?.urlErrorCode
      ?? (nsError.domain == NSURLErrorDomain ? nsError.code : nil)
    statusCode = (error as? OpenCodeClientError)?.statusCode
    self.addresses = addresses.sorted()
  }

  static func isTailnetAddress(_ address: String) -> Bool {
    HostAddress(host: address)?.route == .tailscale
  }

  var hasTailnetDNSMismatch: Bool {
    host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")).hasSuffix(".ts.net")
      && !addresses.isEmpty && !addresses.contains(where: Self.isTailnetAddress)
  }

  var errorLabel: String {
    if let statusCode { return "HTTP \(statusCode)" }
    guard let code = urlErrorCode else { return "Connection failed" }
    let name: String = switch URLError.Code(rawValue: code) {
    case .timedOut: "timedOut"
    case .cannotFindHost: "cannotFindHost"
    case .cannotConnectToHost: "cannotConnectToHost"
    case .dnsLookupFailed: "dnsLookupFailed"
    case .networkConnectionLost: "networkConnectionLost"
    case .notConnectedToInternet: "notConnectedToInternet"
    case .secureConnectionFailed: "secureConnectionFailed"
    case .serverCertificateUntrusted: "serverCertificateUntrusted"
    case .serverCertificateHasBadDate: "serverCertificateHasBadDate"
    case .serverCertificateHasUnknownRoot: "serverCertificateHasUnknownRoot"
    case .serverCertificateNotYetValid: "serverCertificateNotYetValid"
    case .appTransportSecurityRequiresSecureConnection: "appTransportSecurityRequiresSecureConnection"
    case .cancelled: "cancelled"
    case .badURL: "badURL"
    case .unsupportedURL: "unsupportedURL"
    case .resourceUnavailable: "resourceUnavailable"
    case .httpTooManyRedirects: "httpTooManyRedirects"
    case .redirectToNonExistentLocation: "redirectToNonExistentLocation"
    case .badServerResponse: "badServerResponse"
    case .userAuthenticationRequired: "userAuthenticationRequired"
    case .userCancelledAuthentication: "userCancelledAuthentication"
    case .clientCertificateRejected: "clientCertificateRejected"
    case .clientCertificateRequired: "clientCertificateRequired"
    case .internationalRoamingOff: "internationalRoamingOff"
    case .callIsActive: "callIsActive"
    case .dataNotAllowed: "dataNotAllowed"
    case .cannotLoadFromNetwork: "cannotLoadFromNetwork"
    default: "urlLoadingFailed"
    }
    return "URLError \(code) \(name)"
  }

  var text: String {
    var lines = ["\(errorLabel) · \(endpoint)",
      addresses.isEmpty ? "Resolved address: Unknown" : "Resolved address (lookup after failure): \(addresses.joined(separator: ", "))"]
    if hasTailnetDNSMismatch {
      lines.append("This tailnet name resolved to an address outside Tailscale’s range, so Tailscale DNS may not be in use. In the Tailscale app, turn on Use Tailscale DNS settings, and turn off iCloud Private Relay or any DNS profile.")
    }
    return lines.joined(separator: "\n")
  }

  /// The only projection allowed into the log: no names, URLs or addresses.
  var logSummary: String {
    "code=\(urlErrorCode.map(String.init) ?? "unknown") tailnetAddress=\(addresses.isEmpty ? "unknown" : String(addresses.allSatisfy(Self.isTailnetAddress)))"
  }

  /// Best-effort system DNS, only after a failed connection probe. A late lookup
  /// cannot hold the connection flow open or act on its result. No IP fallback.
  static func resolve(_ host: String) async -> [String] {
    let pending = Mutex<(finished: Bool, continuation: CheckedContinuation<[String], Never>?)>((false, nil))
    let finish: @Sendable ([String]) -> Void = { addresses in
      let continuation = pending.withLock { value in
        value.finished = true
        let saved = value.continuation
        value.continuation = nil
        return saved
      }
      continuation?.resume(returning: addresses)
    }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let cancelled = pending.withLock { value in
          if value.finished { return true }
          value.continuation = continuation
          return false
        }
        guard !cancelled else { continuation.resume(returning: []); return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { finish([]) }
        DispatchQueue.global(qos: .utility).async {
          var hints = addrinfo()
          hints.ai_family = AF_UNSPEC
          hints.ai_socktype = SOCK_STREAM
          var result: UnsafeMutablePointer<addrinfo>?
          guard getaddrinfo(host, nil, &hints, &result) == 0 else { finish([]); return }
          defer { if let result { freeaddrinfo(result) } }
          var addresses = Set<String>()
          var current = result
          while let item = current {
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(item.pointee.ai_addr, item.pointee.ai_addrlen, &buffer,
                           socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
              addresses.insert(String(cString: buffer))
            }
            current = item.pointee.ai_next
          }
          finish(addresses.sorted())
        }
      }
    } onCancel: {
      finish([])
    }
  }
}
