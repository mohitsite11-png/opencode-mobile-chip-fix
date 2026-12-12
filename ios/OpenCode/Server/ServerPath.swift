import Foundation

/// A folder path on the connected server's disk. A Windows server answers
/// with drive (`C:\Users\kit`) or UNC (`\\host\share`) paths, which the
/// POSIX path APIs read as one relative component under `/`. Those keep
/// their own root and backslashes here; every other path goes through
/// `URL` as before.
nonisolated enum ServerPath {
  static func isWindows(_ path: String) -> Bool {
    path.range(of: #"^[A-Za-z]:([\\/]|$)"#, options: .regularExpression) != nil || path.hasPrefix(#"\\"#)
  }

  /// `relative` resolved against the folder `base`, standardized.
  static func resolve(_ relative: String, against base: String) -> String {
    guard isWindows(base) || isWindows(relative) else {
      let url = relative.hasPrefix("/")
        ? URL(fileURLWithPath: relative)
        : URL(fileURLWithPath: relative, relativeTo: URL(fileURLWithPath: base, isDirectory: true))
      return url.standardizedFileURL.path
    }
    if isWindows(relative) { return windows(relative).path }
    let parsed = windows(base)
    // `\Temp` is the root of the base's drive.
    if relative.hasPrefix("\\") || relative.hasPrefix("/") { return windows(parsed.root + relative).path }
    return windows(parsed.path + "\\" + relative).path
  }

  /// The folder holding `path`; nil at a root.
  static func parent(of path: String) -> String? {
    guard isWindows(path) else {
      guard path != "/", !path.isEmpty else { return nil }
      let parent = (path as NSString).deletingLastPathComponent
      return parent.isEmpty || parent == path ? nil : parent
    }
    let parsed = windows(path)
    guard !parsed.components.isEmpty else { return nil }
    return Windows(root: parsed.root, components: Array(parsed.components.dropLast())).path
  }

  /// The last component, or the whole path at a root.
  static func name(of path: String) -> String {
    let name = isWindows(path) ? windows(path).components.last ?? "" : (path as NSString).lastPathComponent
    return name.isEmpty ? path : name
  }

  private struct Windows {
    /// `C:\`, or `\\host\share`.
    var root: String
    var components: [String]

    var path: String {
      guard !components.isEmpty else { return root }
      return (root.hasSuffix("\\") ? root : root + "\\") + components.joined(separator: "\\")
    }
  }

  private static func windows(_ path: String) -> Windows {
    var parts = path.split(whereSeparator: { $0 == "\\" || $0 == "/" }).map(String.init)
    let root: String
    if path.hasPrefix(#"\\"#) {
      let share = parts.prefix(2)
      parts.removeFirst(share.count)
      root = #"\\"# + share.joined(separator: "\\")
    } else {
      root = parts.removeFirst() + "\\"
    }
    var components: [String] = []
    for part in parts {
      switch part {
      case ".": continue
      case "..": if !components.isEmpty { components.removeLast() }
      default: components.append(part)
      }
    }
    return Windows(root: root, components: components)
  }
}
