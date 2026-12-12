import SwiftUI

struct RequestOptionRow: View {
  let title: String
  var description: String?
  let selected: Bool
  let multiple: Bool
  let action: () -> Void

  /// Hairlines start at the titles.
  static var divider: some View {
    Divider().padding(.leading, SelectionMark.width + 12)
  }

  var body: some View {
    Button(action: action) {
      HStack(alignment: .firstTextBaseline, spacing: 12) {
        SelectionMark(selected: selected, multiple: multiple)
        VStack(alignment: .leading, spacing: 1) {
          Text(title).font(.body).foregroundStyle(.primary)
          if let description = description?.nonEmpty {
            Text(description).font(.footnote).foregroundStyle(.secondary)
          }
        }
        .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
      }
      .padding(.vertical, 11)
      .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

/// The empty or filled mark beside a choice: a circle for one answer, a
/// rounded square for several. Filled is the cue beyond color.
struct SelectionMark: View {
  static let width: CGFloat = 22
  let selected: Bool
  let multiple: Bool
  @Environment(\.accessibilityReduceMotion) private var reducedMotion

  var body: some View {
    Image(systemName: selected
      ? (multiple ? "checkmark.square.fill" : "checkmark.circle.fill")
      : (multiple ? "square" : "circle"))
      .font(.title3)
      .foregroundStyle(selected ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
      .contentTransition(reducedMotion ? .identity : .symbolEffect(.replace))
      .frame(width: Self.width)
      .accessibilityHidden(true)
  }
}

/// One quiet line in the panel's footnote size: "Couldn’t send answer",
/// with the server's reason after it unless it only says the server
/// couldn't be reached (Retry says as much).
struct RequestErrorLine: View {
  let text: String
  var detail: String?

  init(_ text: String, detail: String? = nil) {
    self.text = text
    self.detail = detail.flatMap { $0 == OpenCodeClientError.unreachableMessage || $0 == text ? nil : Self.brief($0) }
  }

  /// The server's reason short enough to fit the line: “The server returned
  /// HTTP 500.” reads “HTTP 500”.
  nonisolated static func brief(_ detail: String) -> String {
    var brief = detail.trimmingCharacters(in: .whitespacesAndNewlines)
    if brief.hasPrefix("The server returned HTTP ") { brief.removeFirst("The server returned ".count) }
    if brief.hasSuffix(".") { brief.removeLast() }
    return brief
  }

  var body: some View {
    Label {
      Text(detail.map { "\(text) · \($0)" } ?? text).lineLimit(1)
    } icon: {
      Image(systemName: "exclamationmark.circle")
    }
    .font(.footnote)
    .foregroundStyle(.secondary)
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }
}
