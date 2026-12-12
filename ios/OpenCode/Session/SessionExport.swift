import Dependencies
import Foundation

/// Turns `GET /api/experimental/session/{id}/export` into a shareable file.
/// Markdown follows the TUI's `formatSessionTranscript` (tools, no thinking);
/// JSON is the server's `SessionTransfer` data, which `opencode import` reads.
nonisolated enum SessionExport {
  struct Failure: Error, Equatable {}

  static func content(_ body: Data, format: OpenCodeExportFormat) throws(Failure) -> Data {
    guard let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
          let transfer = root["data"] as? [String: Any],
          let info = transfer["info"] as? [String: Any],
          let messages = transfer["messages"] as? [[String: Any]] else { throw Failure() }
    switch format {
    case .json:
      guard let data = try? JSONSerialization.data(
        withJSONObject: transfer, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
      ) else { throw Failure() }
      return data + Data("\n".utf8)
    case .markdown:
      return Data(markdown(info: info, messages: messages).utf8)
    }
  }

  /// A file name for the share sheet: the title without path separators.
  static func fileName(title: String, format: OpenCodeExportFormat) -> String {
    let cleaned = title
      .components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.whitespacesAndNewlines).union(.controlCharacters))
      .filter { !$0.isEmpty }
      .joined(separator: " ")
    let base = cleaned.isEmpty ? "Session" : String(cleaned.prefix(80))
    return "\(base).\(format.fileExtension)"
  }

  static func markdown(info: [String: Any], messages: [[String: Any]]) -> String {
    let body = messages.compactMap { message -> String? in
      switch message["type"] as? String {
      case "user":
        return "## User\n\n\(message["text"] as? String ?? "")"
      case "shell":
        let output = (message["output"] as? [String: Any])?["output"] as? String ?? ""
        return "## Shell\n\n```\n$ \(message["command"] as? String ?? "")\n\(output)\n```"
      case "assistant":
        let parts = (message["content"] as? [[String: Any]] ?? []).compactMap(assistantPart)
        return parts.isEmpty ? nil : "## Assistant\n\n" + parts.joined(separator: "\n\n")
      default:
        return nil
      }
    }
    let title = (info["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Session"
    var header = "# \(title)\n\n**Session ID:** \(info["id"] as? String ?? "")"
    let time = info["time"] as? [String: Any]
    for (label, key) in [("Created", "created"), ("Updated", "updated")] {
      guard let milliseconds = time?[key] as? Double else { continue }
      let date = Date(timeIntervalSince1970: milliseconds / 1_000)
      header += "\n**\(label):** \(date.formatted(date: .abbreviated, time: .shortened))"
    }
    return header + "\n\n---\n\n" + body.joined(separator: "\n\n---\n\n") + "\n"
  }

  private static func assistantPart(_ part: [String: Any]) -> String? {
    switch part["type"] as? String {
    case "text":
      return part["text"] as? String
    case "tool":
      let state = part["state"] as? [String: Any] ?? [:]
      let input: String
      if let string = state["input"] as? String {
        input = string
      } else if let value = state["input"], JSONSerialization.isValidJSONObject(value),
                let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) {
        input = String(decoding: data, as: UTF8.self)
      } else {
        input = "{}"
      }
      let output: String
      switch state["status"] as? String {
      case "error":
        output = (state["error"] as? [String: Any])?["message"] as? String ?? ""
      case "streaming":
        output = ""
      default:
        output = (state["content"] as? [[String: Any]] ?? []).compactMap { entry in
          entry["type"] as? String == "text" ? entry["text"] as? String : (entry["name"] ?? entry["uri"]) as? String
        }.joined(separator: "\n")
      }
      return "**Tool: \(part["name"] as? String ?? "tool")**\n\n**Input:**\n```json\n\(input)\n```\n\n\(output)"
    default:
      return nil
    }
  }
}

nonisolated struct SessionExportClient: Sendable {
  var write: @Sendable (_ body: Data, _ format: OpenCodeExportFormat, _ title: String, _ id: UUID) throws -> URL
  var remove: @Sendable (_ fileURL: URL) -> Void
}

nonisolated extension SessionExportClient: DependencyKey {
  static let liveValue = Self(
    write: { body, format, title, id in
      let content = try SessionExport.content(body, format: format)
      let directory = FileManager.default.temporaryDirectory
        .appending(path: "Exports", directoryHint: .isDirectory)
        .appending(path: id.uuidString, directoryHint: .isDirectory)
      let url = directory.appending(path: SessionExport.fileName(title: title, format: format))
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try content.write(to: url, options: .atomic)
      return url
    },
    remove: { url in
      try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
  )
  static let testValue = liveValue
}

nonisolated extension DependencyValues {
  var sessionExport: SessionExportClient {
    get { self[SessionExportClient.self] }
    set { self[SessionExportClient.self] = newValue }
  }
}
