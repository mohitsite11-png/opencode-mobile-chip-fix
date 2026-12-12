import SwiftUI
import WidgetKit

@main
struct OpenCodeWidgetsBundle: WidgetBundle {
  var body: some Widget {
    VoiceCallLiveActivity()
    StartCallControl()
    OpenSessionControl()
    NewSessionControl()
    DictationLiveActivity()
    SessionRunLiveActivity()
  }
}
