import Foundation

public enum BuildPhaseRole: String, Sendable, Codable, Equatable, Hashable {
    case infer
    case sources
    case resources
}

/// Declarative source/resource tree query.
///
/// Pure data: evaluated during `KeelCore`'s bounded filesystem scan, never via side-effecting globs
/// inside `Project.swift`. Adding or renaming a Swift file inside a `.folder(...)` never edits
/// `Project.swift` or any shared git-tracked file.
public enum SourceQuery: Sendable, Codable, Equatable, Hashable {
    /// Recursively scan a directory, inferring `Sources` vs `Resources` by file extension and
    /// skipping target metadata files (`Info.plist`, `*.entitlements`, `*.h`, `**/AGENTS.md`).
    case folder(String, excludes: [String] = ["**/AGENTS.md"], phase: BuildPhaseRole = .infer)
    /// Bundle a file or every file in a directory into `PBXResourcesBuildPhase` (e.g. `AppIcon.icon`, `Vendor/Mermaid`).
    case resources(String, excludes: [String] = ["**/AGENTS.md"])
    /// Compile or bundle an explicit file or directory (used for Foundation-only cross-target slices).
    case file(String, phase: BuildPhaseRole = .infer)
    /// A `.swift` file written at build time by a `PreBuildScript` (e.g. `WhatsNewList.generated.swift`).
    /// Emitted into `PBXSourcesBuildPhase` even before the first build, and statically verified against
    /// `preBuildScripts.outputs` by `keel check`!
    case generated(String)

    public static func shared(_ paths: [String]) -> [SourceQuery] {
        paths.map { .file($0, phase: .infer) }
    }
}

/// Build script phase (`PBXShellScriptBuildPhase`).
public struct BuildScript: Sendable, Codable, Equatable, Hashable {
    public var name: String
    public var shell: String
    public var script: String
    public var inputs: [String]
    public var outputs: [String]
    public var basedOnDependencyAnalysis: Bool

    public init(
        _ name: String,
        shell: String = "/bin/sh",
        basedOnDependencyAnalysis: Bool = false,
        inputs: [String] = [],
        outputs: [String] = [],
        script: String
    ) {
        self.name = name
        self.shell = shell
        self.basedOnDependencyAnalysis = basedOnDependencyAnalysis
        self.inputs = inputs
        self.outputs = outputs
        self.script = script
    }
}
