import AppIntents
import SwiftUI
import WidgetKit

/// Control Center, Lock Screen and Action button controls. Each opens the
/// app, which runs the intent (see ControlIntents.swift). Start Call and
/// Open Session are set up for a session, Last Viewed Session by default.
/// Names, symbols and descriptions come from `OpenCodeControlInfo`, which
/// Settings › Controls & Shortcuts lists too.
struct StartCallControl: ControlWidget {
  private let info = OpenCodeControlInfo.startCall

  var body: some ControlWidgetConfiguration {
    AppIntentControlConfiguration(kind: info.id, provider: SessionControlProvider()) { value in
      ControlWidgetButton(action: StartCallControlIntent(target: value.targetID)) {
        Label(String(localized: info.title), systemImage: info.symbol)
        Text(value.title)
      }
    }
    .displayName(info.title)
    .description(info.summary)
  }
}

struct OpenSessionControl: ControlWidget {
  private let info = OpenCodeControlInfo.openSession

  var body: some ControlWidgetConfiguration {
    AppIntentControlConfiguration(kind: info.id, provider: SessionControlProvider()) { value in
      ControlWidgetButton(action: OpenSessionControlIntent(target: value.targetID)) {
        Label(value.title, systemImage: value.isNewSession ? OpenCodeControlInfo.newSession.symbol : info.symbol)
        if let detail = value.detail { Text(detail) }
      }
    }
    .displayName(info.title)
    .description(info.summary)
    .promptsForUserConfiguration()
  }
}

struct NewSessionControl: ControlWidget {
  private let info = OpenCodeControlInfo.newSession

  var body: some ControlWidgetConfiguration {
    StaticControlConfiguration(kind: info.id) {
      ControlWidgetButton(action: NewSessionControlIntent()) {
        Label(String(localized: info.title), systemImage: info.symbol)
      }
    }
    .displayName(info.title)
    .description(info.summary)
  }
}

/// Names the chosen session from the controls' copy of the directory, so a
/// rename shows without setting the control up again.
nonisolated struct SessionControlProvider: AppIntentControlValueProvider {
  func previewValue(configuration: SessionControlConfiguration) -> SessionControlValue {
    SessionControlValue(configuration.session, in: SessionDirectory())
  }

  func currentValue(configuration: SessionControlConfiguration) async throws -> SessionControlValue {
    SessionControlValue(configuration.session, in: SessionDirectory.forQueries())
  }
}
