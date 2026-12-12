import SwiftUI

extension View {
  /// What a transcript row's links do, for replies and sent messages alike.
  /// File paths in rendered Markdown carry a private link and open the file;
  /// session links (`SessionLink`) open their session through the store, and
  /// public web links open in the in-app browser when it's on, in Safari
  /// otherwise. With Open Links in Apps, the store first offers a public link
  /// to the app that claims it.
  func transcriptRowActions(
    server: OpenCodeServer,
    directory: String?,
    send: @escaping (SessionFeature.Action) -> Void,
    onOpenFile: @escaping (AgentFileReference) -> Void
  ) -> some View {
    environment(\.openURL, OpenURLAction { url in
      if let file = AgentFileReference(linkURL: url) {
        onOpenFile(file)
      } else {
        send(.linkTapped(url))
      }
      return .handled
    })
    .environment(\.linkMenu, LinkMenuHandler { action, url in
      send(.linkMenu(action, url))
      if action == .share { LinkShareSheet.present(url) }
    })
    .environment(\.transcriptDragContext, TranscriptDragContext(server: server, directory: directory))
  }
}
