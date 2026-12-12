import ComposableArchitecture
import SwiftUI

/// The fallback for a form too large for the dock (several fields, or an
/// external step). Questions and permissions answer in the dock.
struct RequestReviewView: View {
  @Bindable var store: StoreOf<SessionFeature>
  @State private var detent: PresentationDetent = .medium
  @FocusState private var answerFocused: Bool
  /// Numeric answers exactly as typed, keyed by form and field. Showing the
  /// parsed value instead would reformat "1." to "1" mid-entry.
  @State private var numberDrafts: [String: String] = [:]
  @Dependency(\.haptics) private var haptics

  private var id: String? { store.selectedRequestID }
  private var form: OpenCodeFormRequest? { store.formRequests.first { $0.id == id } }
  private var responding: Bool { id.map { store.respondingRequestIDs.contains($0) } ?? false }
  private var fields: [OpenCodeFormField] { form?.activeFields(answers: store.formAnswers[id ?? ""] ?? [:]) ?? [] }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          if let form {
            ForEach(fields) { field in formField(field, form: form) }
            if let origin = RequestDockAnswer.origin(for: form, currentSessionID: store.session?.id, familySessions: store.familySessions) {
              Text("Requested by \(origin)")
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
          }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .defaultScrollAnchor(.top, for: .alignment)
      .scrollDismissesKeyboard(.interactively)
      .background(Color(.systemBackground))
      .safeAreaInset(edge: .bottom, spacing: 0) { actions }
      .navigationTitle(form?.title ?? "")
      .screenName("Request Review")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarLeading) {
          Button { store.activePicker = nil } label: {
            Image(systemName: "xmark")
          }
          .accessibilityLabel("Close")
          .accessibilityIdentifier("request-review-close")
        }
      }
      .onChange(of: id) { _, _ in
        answerFocused = false
        detent = .medium
      }
    }
    .font(.body)
    .presentationDetents([.medium, .large], selection: $detent)
    .presentationBackground(Color(.systemBackground))
    .presentationContentInteraction(.scrolls)
    .presentationDragIndicator(.visible)
  }

  private func formField(_ field: OpenCodeFormField, form: OpenCodeFormRequest) -> some View {
    let answers = store.formAnswers[form.id] ?? [:]
    let options = RequestDockAnswer.options(for: field)
    return VStack(alignment: .leading, spacing: 0) {
      if let title = field.title, !title.isEmpty {
        Text(title).font(.headline)
      } else if field.description?.isEmpty != false { Text(field.key).font(.headline) }
      if let description = field.description {
        Text(description).font(.body).foregroundStyle(.secondary).padding(.top, 4).padding(.bottom, 6)
      }
      switch field.type {
      case .boolean:
        optionRows(options, field: field, formID: form.id, current: answers[field.key])
      case .external:
        if let url = field.url { Link("Open Step", destination: url).openCodeSecondaryButton() }
        Toggle("Completed", isOn: Binding(get: { answers[field.key] == .boolean(true) }, set: { set(form.id, field.key, .boolean($0)) }))
      case .multiselect:
        Text("Choose one or more").font(.footnote).foregroundStyle(.secondary)
        optionRows(options, field: field, formID: form.id, current: answers[field.key])
        if field.custom == true {
          answerField(hasOptions: !options.isEmpty, multiple: true, text: Binding(
            get: { RequestDockAnswer.customText(answers[field.key], options: options) },
            set: { text in
              let values = RequestDockAnswer.knownValues(store.formAnswers[form.id]?[field.key], for: field)
                + (text.isEmpty ? [] : [text])
              set(form.id, field.key, .strings(values))
            }
          ))
        }
      case .string, .number, .integer:
        optionRows(options, field: field, formID: form.id, current: answers[field.key])
        if options.isEmpty || field.custom == true {
          let draftKey = "\(form.id)/\(field.key)"
          answerField(hasOptions: !options.isEmpty, text: Binding(
            get: {
              switch answers[field.key] {
              case .string: RequestDockAnswer.customText(answers[field.key], options: options)
              case let .number(value): numberDrafts[draftKey] ?? value.formatted()
              default: numberDrafts[draftKey] ?? ""
              }
            },
            set: { text in
              if field.type == .string {
                set(form.id, field.key, .string(text))
              } else {
                numberDrafts[draftKey] = text
                set(form.id, field.key, .typedNumber(text))
              }
            }
          ))
          .keyboardType(field.type == .string ? .default : .decimalPad)
        }
      }
      if let value = answers[field.key], let error = field.validationError(value: value) {
        Text(error).font(.footnote).foregroundStyle(.red)
      }
    }
    .disabled(responding)
  }

  private func optionRows(
    _ options: [OpenCodeFormOption],
    field: OpenCodeFormField,
    formID: String,
    current: OpenCodeFormValue?
  ) -> some View {
    let multiple = field.type == .multiselect
    return ForEach(Array(options.enumerated()), id: \.offset) { index, option in
      if index > 0 { RequestOptionRow.divider }
      choice(
        option.label,
        description: option.description,
        selected: RequestDockAnswer.isSelected(option.value, in: current),
        multiple: multiple
      ) {
        let latest = store.formAnswers[formID]?[field.key]
        set(formID, field.key, RequestDockAnswer.pickedValue(option.value, for: field, current: latest))
      }
    }
  }

  private func set(_ id: String, _ key: String, _ value: OpenCodeFormValue?) {
    store.send(.formValueChanged(formID: id, key: key, value: value))
  }

  /// The dock's own rows: a monochrome mark on the title's baseline.
  private func choice(_ title: String, description: String? = nil, selected: Bool, multiple: Bool = false, action: @escaping () -> Void) -> some View {
    RequestOptionRow(title: title, description: description, selected: selected, multiple: multiple) {
      // Re-choosing a single choice changes nothing.
      if multiple || !selected { haptics.play(.selection) }
      action()
    }
  }

  /// Your own answer, in the dock's words.
  private func answerField(hasOptions: Bool, multiple: Bool = false, text: Binding<String>) -> some View {
    TextField(hasOptions ? (multiple ? "Add your own" : "Answer in your own words") : "Your answer", text: text, axis: .vertical)
      .font(.body)
      .lineLimit(1...4)
      .focused($answerFocused)
      .padding(.vertical, 11)
      .frame(minHeight: 44)
      .overlay(alignment: .top) { Divider() }
      .accessibilityLabel("Your answer")
  }

  @ViewBuilder private var actions: some View {
    if let id, form != nil {
      VStack(spacing: 12) {
        if let error = store.requestErrors[id] {
          let title = store.requestDock.replyFailureTitle(id, isForm: true)
          RequestErrorLine(title ?? error, detail: title == nil ? nil : error)
        }
        HStack(spacing: 12) {
          Button("Dismiss") {
            answerFocused = false
            // What the composer's row holds goes with it, as with the panel's ×.
            store.send(.formCancelTapped(id, message: store.isAnsweringRequest ? store.draft : nil))
          }
          .openCodeSecondaryButton()
          .accessibilityIdentifier("request-sheet-dismiss")
          Spacer(minLength: 0)
          Button {
            answerFocused = false
            store.send(.formSubmitTapped(id))
          } label: {
            if responding { ProgressView() } else { Text("Send") }
          }
          .openCodePrimaryButton()
          .tint(Color(.label))
          .foregroundStyle(Color(.systemBackground))
          .accessibilityLabel("Send")
          .accessibilityIdentifier("request-send")
        }
        .controlSize(.large)
        .lineLimit(1)
        .disabled(responding)
      }
      .font(.subheadline.weight(.medium))
      .padding(.horizontal, 20)
      .padding(.vertical, 12)
      .background(Color(.systemBackground))
    }
  }
}
