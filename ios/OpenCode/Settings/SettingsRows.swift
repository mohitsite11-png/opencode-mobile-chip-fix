import SwiftUI

/// A settings row: a tinted symbol tile, the title, and a quiet value.
struct SettingsRow: View {
  let title: String
  let symbol: String
  let color: Color
  var value: String?

  init(_ title: String, symbol: String, color: Color, value: String? = nil) {
    self.title = title
    self.symbol = symbol
    self.color = color
    self.value = value
  }

  var body: some View {
    LabeledContent {
      if let value { Text(value) }
    } label: {
      label
    }
  }

  /// Picker labels use the same icon without nesting another LabeledContent.
  var label: some View {
    Label {
      Text(title)
    } icon: {
      SettingsIcon(symbol: symbol, color: color)
    }
  }
}

/// A choice in a Settings list, as native Settings shows one: the title, then
/// the value in the secondary colour with an up-and-down chevron. The whole
/// row opens the menu.
struct SettingsMenuRow<Selection: Hashable, Options: View>: View {
  let title: String
  let value: String
  @Binding var selection: Selection
  @ViewBuilder var options: () -> Options
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  init(
    _ title: String,
    value: String,
    selection: Binding<Selection>,
    @ViewBuilder options: @escaping () -> Options
  ) {
    self.title = title
    self.value = value
    _selection = selection
    self.options = options
  }

  var body: some View {
    Menu {
      Picker(title, selection: $selection, content: options)
    } label: {
      Group {
        if dynamicTypeSize.isAccessibilitySize {
          VStack(alignment: .leading, spacing: 4) {
            label
            valueLabel
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        } else {
          HStack(spacing: 8) {
            label
            Spacer(minLength: 8)
            valueLabel
          }
        }
      }
      .frame(minHeight: 28)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityLabel(title)
    .accessibilityValue(value)
  }

  private var label: some View {
    Text(title)
      .foregroundStyle(.primary)
  }

  private var valueLabel: some View {
    HStack(spacing: 5) {
      Text(value)
        .foregroundStyle(.secondary)
        .lineLimit(1)
      Image(systemName: "chevron.up.chevron.down")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.tertiary)
        .accessibilityHidden(true)
    }
  }
}

/// The tinted rounded tile in front of a settings row, as in system Settings.
struct SettingsIcon: View {
  let symbol: String
  let color: Color

  var body: some View {
    Image(systemName: symbol)
      .font(.system(size: 14, weight: .semibold))
      .foregroundStyle(.white)
      .frame(width: 29, height: 29)
      .background(color.gradient, in: .rect(cornerRadius: 7))
      .accessibilityHidden(true)
  }
}
