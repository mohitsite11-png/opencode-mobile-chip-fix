import UIKit

/// Text fields in alerts (Rename Session, Rename Server) show the system
/// clear button while editing. SwiftUI's `TextField` has no clear-button
/// modifier, and its alerts are `UIAlertController`s, so this scopes one
/// appearance rule to them. Installed once at launch. `clearButtonMode`
/// isn't marked `UI_APPEARANCE_SELECTOR` but the proxy applies it;
/// `SessionSheetTests` taps the button, so a UIKit change fails loudly.
enum AlertTextFields {
  @MainActor static func install() {
    UITextField.appearance(whenContainedInInstancesOf: [UIAlertController.self]).clearButtonMode = .whileEditing
  }
}
