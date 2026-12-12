import Foundation
import SwiftUI

enum RequestDockAnswer {
  static func caption(
    _ caption: String,
    sessionID: String,
    mcpServer: String? = nil,
    currentSessionID: String?,
    familySessions: [OpenCodeSession]
  ) -> String {
    guard let owner = origin(
      sessionID: sessionID,
      mcpServer: mcpServer,
      currentSessionID: currentSessionID,
      familySessions: familySessions
    ) else { return caption }
    if caption.isEmpty { return owner }
    if sessionID == "global", caption.localizedCaseInsensitiveContains(owner) { return caption }
    return "\(owner) · \(caption)"
  }

  static func origin(
    for form: OpenCodeFormRequest,
    currentSessionID: String?,
    familySessions: [OpenCodeSession]
  ) -> String? {
    origin(
      sessionID: form.sessionID,
      mcpServer: form.mcpServer,
      currentSessionID: currentSessionID,
      familySessions: familySessions
    )
  }

  private static func origin(
    sessionID: String,
    mcpServer: String?,
    currentSessionID: String?,
    familySessions: [OpenCodeSession]
  ) -> String? {
    guard sessionID != currentSessionID else { return nil }
    if sessionID == "global" {
      return mcpServer?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
    }
    let owner = familySessions.first { $0.id == sessionID }
    return owner?.title ?? AgentDisplayName.of(owner?.agent) ?? TranscriptNoticeKind.Source.subagent.title
  }

  static func options(for field: OpenCodeFormField) -> [OpenCodeFormOption] {
    if field.type == .boolean {
      return [.init(value: "true", label: "Yes"), .init(value: "false", label: "No")]
    }
    return field.options ?? []
  }

  /// The question for a question form; the field's own title otherwise.
  static func prompt(for field: OpenCodeFormField, in form: OpenCodeFormRequest) -> String {
    if form.isQuestion { return field.description?.nonEmpty ?? field.title?.nonEmpty ?? field.key }
    return field.title?.nonEmpty ?? field.description?.nonEmpty ?? form.title
  }

  static func values(_ value: OpenCodeFormValue?) -> [String] {
    if case let .strings(values) = value { return values }
    return []
  }

  static func knownValues(_ value: OpenCodeFormValue?, for field: OpenCodeFormField) -> [String] {
    let known = Set(options(for: field).map(\.value))
    return values(value).filter(known.contains)
  }

  static func toggling(_ option: String, in value: OpenCodeFormValue?) -> OpenCodeFormValue {
    var current = values(value)
    if let index = current.firstIndex(of: option) { current.remove(at: index) } else { current.append(option) }
    return .strings(current)
  }

  static func pickedValue(
    _ option: String,
    for field: OpenCodeFormField,
    current: OpenCodeFormValue?
  ) -> OpenCodeFormValue {
    switch field.type {
    case .multiselect: toggling(option, in: current)
    case .boolean: .boolean(option == "true")
    default: .string(option)
    }
  }

  static func isSelected(_ option: String, in value: OpenCodeFormValue?) -> Bool {
    switch value {
    case let .string(text): text == option
    case let .strings(values): values.contains(option)
    case let .boolean(flag): String(flag) == option
    default: false
    }
  }

  /// What was written under Other: the answer that matches no option.
  static func customText(_ value: OpenCodeFormValue?, options: [OpenCodeFormOption]) -> String {
    let known = Set(options.map(\.value))
    switch value {
    case let .string(text): return known.contains(text) ? "" : text
    case let .strings(values): return values.filter { !known.contains($0) }.joined(separator: ", ")
    default: return ""
    }
  }

  static func hasAnswer(_ value: OpenCodeFormValue?) -> Bool {
    switch value {
    case let .string(text): !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case let .strings(values): values.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    case .number, .boolean: true
    case nil: false
    }
  }
}

extension OpenCodeFormRequest {
  /// Questions dock, as does a form with one simple field; anything else
  /// opens the request sheet from the dock. Decided by the form alone, so
  /// answering never moves it between the two.
  var fitsDock: Bool {
    isQuestion || (fields.count == 1 && fields[0].type != .external)
  }
}
