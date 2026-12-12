import Intents
import UIKit

/// Recent sessions in the system Share Sheet's top row. Each session the app
/// opens or sends to, and each one the share sheet sends to, is donated as an
/// outgoing `INSendMessageIntent` whose conversation is the session
/// (`ShareConversation.identifier`); the share extension declares the intent
/// (`IntentsSupported`), so choosing a suggestion opens it pointed there.
/// Compiled into the app and the share extension.
nonisolated enum ShareSuggestion {
  static func intent(serverKey: String, sessionID: String, title: String) -> INSendMessageIntent {
    let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let intent = INSendMessageIntent(
      recipients: nil,
      outgoingMessageType: .outgoingMessageText,
      content: nil,
      speakableGroupName: INSpeakableString(spokenPhrase: name.isEmpty ? "New session" : name),
      conversationIdentifier: ShareConversation.identifier(serverKey: serverKey, sessionID: sessionID),
      serviceName: nil,
      sender: nil,
      attachments: nil
    )
    if let image = monogram(for: name) {
      intent.setImage(image, forParameterNamed: \.speakableGroupName)
    }
    return intent
  }

  static func donate(serverKey: String, sessionID: String, title: String) async {
    let interaction = INInteraction(intent: intent(serverKey: serverKey, sessionID: sessionID, title: title), response: nil)
    interaction.direction = .outgoing
    interaction.groupIdentifier = ShareConversation.identifier(serverKey: serverKey, sessionID: sessionID)
    try? await interaction.donate()
  }

  /// Takes deleted sessions out of the suggestions.
  static func remove(serverKey: String, sessionIDs: [String]) async {
    guard !sessionIDs.isEmpty else { return }
    try? await INInteraction.delete(with: sessionIDs.map { ShareConversation.identifier(serverKey: serverKey, sessionID: $0) })
  }

  /// The session's initials on a quiet circle; the system badges it with the
  /// app's icon.
  static func monogram(for title: String) -> INImage? {
    let letters = title.split(whereSeparator: \.isWhitespace)
      .compactMap { $0.first(where: \.isLetter) }
      .prefix(2)
      .map { String($0).uppercased() }
      .joined()
    let side: CGFloat = 120
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
      UIColor(white: 0.42, alpha: 1).setFill()
      context.cgContext.fillEllipse(in: CGRect(x: 0, y: 0, width: side, height: side))
      let text = (letters.isEmpty ? "OC" : letters) as NSString
      let attributes: [NSAttributedString.Key: Any] = [
        .font: UIFont.systemFont(ofSize: side * 0.4, weight: .semibold),
        .foregroundColor: UIColor.white,
      ]
      let size = text.size(withAttributes: attributes)
      text.draw(at: CGPoint(x: (side - size.width) / 2, y: (side - size.height) / 2), withAttributes: attributes)
    }
    return image.pngData().map { INImage(imageData: $0) }
  }
}
