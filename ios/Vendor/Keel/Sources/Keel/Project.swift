import Foundation

/// Pure recorded environment reader for `Project.swift`.
///
/// Every key read via `Env` is recorded into `Project.recordedEnv` so `keel ensure` knows
/// the exact closed set of environment variables that can change `Project.swift`'s evaluation!
/// Reading `ProcessInfo.processInfo.environment` directly is unnecessary: `Env.flag("HOT_RELOAD")`
/// makes conditional overlays total, inspectable, and cache-sound.
public enum Env {
    private static let recorder = EnvRecorder()

    public static func flag(_ name: String) -> Bool {
        guard let raw = recorder.read(name)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty
        else {
            return false
        }
        return !["0", "false", "no", "off"].contains(raw)
    }

    public static func string(_ name: String) -> String? {
        guard let raw = recorder.read(name), !raw.isEmpty else {
            return nil
        }
        return raw
    }

    public static func string(_ name: String, default defaultValue: String) -> String {
        string(name) ?? defaultValue
    }

    public static func snapshot() -> [String: String?] {
        recorder.snapshot()
    }
}

private final class EnvRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var reads: [String: String?] = [:]

    func read(_ key: String) -> String? {
        let value = ProcessInfo.processInfo.environment[key]
        lock.lock()
        reads[key] = value
        lock.unlock()
        return value
    }

    func snapshot() -> [String: String?] {
        lock.lock()
        defer { lock.unlock() }
        return reads
    }
}

/// Root algebraic representation of an Xcode project (`Project.swift`).
public struct Project: Sendable, Codable, Equatable {
    public var name: String
    public var bundleIDPrefix: String
    public var defaultPlatform: Platform
    public var fileGroups: [String]
    public var packages: [PackageRef]
    public var targets: [TargetSpec]
    public var schemes: [Scheme]
    public var projectSettings: Settings
    public var xcodeCloud: XcodeCloudManifest?
    public var pinnedTargetIDs: [String: String]
    public var recordedEnv: [String: String?]

    public init(
        _ name: String,
        bundleIDPrefix: String,
        defaultPlatform: Platform,
        fileGroups: [String] = [],
        packages: [PackageRef] = [],
        projectSettings: Settings = .empty,
        targets: [any TargetConvertible],
        schemes: [Scheme] = [],
        xcodeCloud: XcodeCloudManifest? = nil,
        pinnedTargetIDs: [String: String] = [:]
    ) {
        self.name = name
        self.bundleIDPrefix = bundleIDPrefix
        self.defaultPlatform = defaultPlatform
        self.fileGroups = fileGroups
        // Automatically union explicitly declared packages with packages referenced by targets, preserving order.
        var allPackages: [PackageRef] = packages
        for target in targets {
            for prod in target.spec.packages where !allPackages.contains(where: { $0.name == prod.package.name }) {
                allPackages.append(prod.package)
            }
        }
        self.packages = allPackages
        self.projectSettings = projectSettings
        self.targets = targets.map(\.spec)
        self.schemes = schemes
        self.xcodeCloud = xcodeCloud
        self.pinnedTargetIDs = pinnedTargetIDs
        self.recordedEnv = Env.snapshot()
    }
}

/// Emit `Project` as canonical JSON when `Project.swift` is evaluated by `keel`.
public func keelExport(_ project: Project) {
    var exported = project
    exported.recordedEnv = Env.snapshot()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
    do {
        let data = try encoder.encode(exported)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    } catch {
        FileHandle.standardError.write(Data("keel: failed to encode Project IR: \(error)\n".utf8))
        exit(1)
    }
}
