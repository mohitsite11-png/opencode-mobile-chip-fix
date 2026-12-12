import SwiftUI

extension Text {
  /// `parts` joined in order, as one `Text`. Concatenation nests: SwiftUI
  /// resolves `Text("\(a)\(b)")` by recursing into `a`, so folding a long list
  /// one part at a time builds a chain as deep as the list. A reply with ~70
  /// inline links went ~200 levels deep and overflowed the 1 MB main-thread
  /// stack while measuring its row (TestFlight 735). Pairing neighbours keeps
  /// the depth at log2 of the count.
  static func concatenated(_ parts: [Text]) -> Text {
    guard !parts.isEmpty else { return Text(verbatim: "") }
    var level = parts
    while level.count > 1 {
      var next: [Text] = []
      next.reserveCapacity((level.count + 1) / 2)
      var index = level.startIndex
      while index < level.endIndex {
        let after = level.index(after: index)
        next.append(after < level.endIndex ? Text("\(level[index])\(level[after])") : level[index])
        index = level.index(index, offsetBy: 2, limitedBy: level.endIndex) ?? level.endIndex
      }
      level = next
    }
    return level[0]
  }
}
