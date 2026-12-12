import CryptoKit
import Foundation
import Keel

public enum EnsureOutcome: String, Sendable, Equatable {
    /// Fingerprint matched in ~2ms; zero files touched.
    case upToDate
    /// Source folders changed while `Project.swift` + `Env` stayed identical; regenerated from cached IR without invoking `swiftc`!
    case regeneratedFromCachedIR
    /// `Project.swift` or recorded `Env` changed (or cold build); evaluated `Project.swift` and regenerated `.xcodeproj`.
    case regeneratedFull
}

public struct GenerationReport: Sendable, Equatable {
    public var projectName: String
    public var xcodeprojPath: String
    public var outcome: EnsureOutcome
    public var filesWritten: Int
    public var targetIDs: [String: String]
    public var diagnostics: [Diagnostic]
    public var elapsedMilliseconds: Double
}

private struct StampFile: Codable, Equatable {
    static let currentFormatVersion = 1

    var formatVersion: Int
    var manifestRelativePath: String
    var manifestSHA256: String
    var recordedEnv: [String: String?]
    var watchedDirectories: [String]
    var treeFingerprint: String
    var rootLockfileSHA256: String?
    var outputHashes: [String: String] // relative inside `<Name>.xcodeproj` -> sha256
    var cachedProject: Project
}

public enum ProjectEngineError: Error, CustomStringConvertible {
    case validationFailed([Diagnostic])
    case conflictingLockfiles(rootPath: String, workspacePath: String)

    public var description: String {
        switch self {
        case let .validationFailed(diags):
            diags.map(\.description).joined(separator: "\n")
        case let .conflictingLockfiles(rootPath, workspacePath):
            "keel: error: conflicting Package.resolved changes in both \(rootPath) and \(workspacePath). Keep the version you want in \(rootPath) (or remove the generated .xcodeproj) and re-run keel."
        }
    }
}

/// Orchestrates `generate`, `ensure`, and `check`.
public enum ProjectEngine {
    private static let workspaceLockRelativePath = "project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
    public static func generate(
        manifestURL: URL,
        root: URL? = nil,
        cacheRoot: URL? = nil
    ) throws -> GenerationReport {
        let start = DispatchTime.now().uptimeNanoseconds
        let projectRoot = (root ?? manifestURL.deletingLastPathComponent()).standardizedFileURL
        let (project, manifestSHA) = try ManifestEvaluator.evaluate(manifestURL: manifestURL, cacheRoot: cacheRoot)

        return try materialize(
            project: project,
            manifestURL: manifestURL,
            manifestSHA: manifestSHA,
            projectRoot: projectRoot,
            outcome: .regeneratedFull,
            startNs: start
        )
    }

    public static func ensure(
        manifestURL: URL,
        root: URL? = nil,
        cacheRoot: URL? = nil
    ) throws -> GenerationReport {
        let start = DispatchTime.now().uptimeNanoseconds
        let fm = FileManager.default
        let projectRoot = (root ?? manifestURL.deletingLastPathComponent()).standardizedFileURL
        guard fm.fileExists(atPath: manifestURL.path) else {
            throw ManifestError.missingManifest(manifestURL)
        }

        let manifestData = try Data(contentsOf: manifestURL)
        let manifestSHA = ManifestEvaluator.sha256Hex(manifestData)

        // Locate any existing `.keel-stamp.json` inside `*.xcodeproj/`
        let existing = loadExistingStamp(in: projectRoot)
        if let (xcodeprojURL, stamp) = existing,
           stamp.formatVersion == StampFile.currentFormatVersion {
            try reconcileLockfile(
                projectRoot: projectRoot,
                xcodeprojURL: xcodeprojURL,
                existingStamp: stamp
            )
        }

        if let (xcodeprojURL, stamp) = existing,
           stamp.formatVersion == StampFile.currentFormatVersion,
           stamp.manifestSHA256 == manifestSHA,
           envMatches(recorded: stamp.recordedEnv) {
            let currentTreeHash = FileScanner.computeDirectoryFingerprint(
                watchedDirectories: stamp.watchedDirectories,
                root: projectRoot
            )
            let currentLockSHA = lockfileSHA256(in: projectRoot)

            if currentTreeHash == stamp.treeFingerprint,
               currentLockSHA == stamp.rootLockfileSHA256,
               outputsIntact(xcodeprojURL: xcodeprojURL, expectedHashes: stamp.outputHashes) {
                let targetIDs = Dictionary(
                    uniqueKeysWithValues: stamp.cachedProject.targets.map { t in
                        (t.name, DeterministicIDTable.nativeTargetID(t.name, pinned: stamp.cachedProject.pinnedTargetIDs))
                    }
                )
                let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0
                return GenerationReport(
                    projectName: stamp.cachedProject.name,
                    xcodeprojPath: xcodeprojURL.path,
                    outcome: .upToDate,
                    filesWritten: 0,
                    targetIDs: targetIDs,
                    diagnostics: [],
                    elapsedMilliseconds: elapsedMs
                )
            }

            // `Project.swift` and `Env` are completely unchanged — skip `swiftc` and regenerate directly from `stamp.cachedProject`!
            return try materialize(
                project: stamp.cachedProject,
                manifestURL: manifestURL,
                manifestSHA: manifestSHA,
                projectRoot: projectRoot,
                outcome: .regeneratedFromCachedIR,
                startNs: start
            )
        }

        // Cold or modified `Project.swift` / `Env`: run Stage 1 + Stage 2
        let (project, _) = try ManifestEvaluator.evaluate(manifestURL: manifestURL, cacheRoot: cacheRoot)
        return try materialize(
            project: project,
            manifestURL: manifestURL,
            manifestSHA: manifestSHA,
            projectRoot: projectRoot,
            outcome: .regeneratedFull,
            startNs: start
        )
    }

    public static func check(
        manifestURL: URL,
        root: URL? = nil,
        cacheRoot: URL? = nil
    ) throws -> [Diagnostic] {
        let projectRoot = (root ?? manifestURL.deletingLastPathComponent()).standardizedFileURL
        let (project, _) = try ManifestEvaluator.evaluate(manifestURL: manifestURL, cacheRoot: cacheRoot)
        let scan = FileScanner.scan(project: project, root: projectRoot)
        return Validator.validate(project: project, scan: scan, root: projectRoot)
    }

    public static func materializeProjectValue(
        _ project: Project,
        projectRoot: URL,
        manifestRelativePath: String = "Project.swift",
        manifestSHA: String = "in-memory"
    ) throws -> GenerationReport {
        let start = DispatchTime.now().uptimeNanoseconds
        let manifestURL = projectRoot.appendingPathComponent(manifestRelativePath)
        return try materialize(
            project: project,
            manifestURL: manifestURL,
            manifestSHA: manifestSHA,
            projectRoot: projectRoot,
            outcome: .regeneratedFull,
            startNs: start
        )
    }

    // MARK: - Internal Materializer

    private static func materialize(
        project: Project,
        manifestURL: URL,
        manifestSHA: String,
        projectRoot: URL,
        outcome: EnsureOutcome,
        startNs: UInt64
    ) throws -> GenerationReport {
        let scan = FileScanner.scan(project: project, root: projectRoot)
        let diags = Validator.validate(project: project, scan: scan, root: projectRoot)
        let errors = diags.filter { $0.severity == .error }
        if !errors.isEmpty {
            throw ProjectEngineError.validationFailed(diags)
        }

        let lowered = PBXProjEmitter.lower(project: project, scan: scan)
        var allArtifacts: [GeneratedArtifact] = [
            GeneratedArtifact(relativePath: "project.pbxproj", contents: lowered.pbxproj),
            SchemeEmitter.emitWorkspaceData(projectName: project.name),
        ]
        allArtifacts.append(contentsOf: lowered.generatedFiles)
        allArtifacts.append(contentsOf: SchemeEmitter.emitSchemes(project: project, targetIDs: lowered.targetIDs))
        if let cloud = project.xcodeCloud {
            allArtifacts.append(SchemeEmitter.emitXcodeCloudManifest(cloud))
        }

        let xcodeprojURL = projectRoot.appendingPathComponent("\(project.name).xcodeproj", isDirectory: true)
        try reconcileLockfile(
            projectRoot: projectRoot,
            xcodeprojURL: xcodeprojURL,
            existingStamp: loadStamp(in: xcodeprojURL)
        )

        // Materialize root `Package.resolved` into `<Project>.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`
        let rootLockURL = projectRoot.appendingPathComponent("Package.resolved")
        let workspaceLockURL = xcodeprojURL.appendingPathComponent(workspaceLockRelativePath)
        var rootLockHash: String? = nil
        if let lockBytes = try? Data(contentsOf: rootLockURL),
           let lockText = String(data: lockBytes, encoding: .utf8) {
            rootLockHash = ManifestEvaluator.sha256Hex(lockBytes)
            allArtifacts.append(GeneratedArtifact(
                relativePath: workspaceLockRelativePath,
                contents: lockText
            ))
        } else if FileManager.default.fileExists(atPath: workspaceLockURL.path) {
            try? FileManager.default.removeItem(at: workspaceLockURL)
        }

        var outputHashes: [String: String] = [:]
        var writtenCount = 0

        for artifact in allArtifacts.sorted(by: { $0.relativePath < $1.relativePath }) {
            let dest = xcodeprojURL.appendingPathComponent(artifact.relativePath)
            let data = Data(artifact.contents.utf8)
            outputHashes[artifact.relativePath] = ManifestEvaluator.sha256Hex(data)
            if writeIfChanged(data: data, to: dest) {
                writtenCount += 1
            }
        }

        let stamp = StampFile(
            formatVersion: StampFile.currentFormatVersion,
            manifestRelativePath: manifestURL.lastPathComponent,
            manifestSHA256: manifestSHA,
            recordedEnv: project.recordedEnv,
            watchedDirectories: scan.watchedDirectories,
            treeFingerprint: scan.treeFingerprint,
            rootLockfileSHA256: rootLockHash,
            outputHashes: outputHashes,
            cachedProject: project
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let stampData = try encoder.encode(stamp)
        _ = writeIfChanged(data: stampData, to: xcodeprojURL.appendingPathComponent(".keel-stamp.json"))

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
        return GenerationReport(
            projectName: project.name,
            xcodeprojPath: xcodeprojURL.path,
            outcome: outcome,
            filesWritten: writtenCount,
            targetIDs: lowered.targetIDs,
            diagnostics: diags,
            elapsedMilliseconds: elapsedMs
        )
    }

    private static func writeIfChanged(data: Data, to url: URL) -> Bool {
        let fm = FileManager.default
        if let existing = try? Data(contentsOf: url), existing == data {
            return false
        }
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp-\(ProcessInfo.processInfo.processIdentifier)")
        try? data.write(to: tmp, options: .atomic)
        if fm.fileExists(atPath: url.path) {
            _ = try? fm.replaceItemAt(url, withItemAt: tmp)
        } else {
            try? fm.moveItem(at: tmp, to: url)
        }
        return true
    }

    private static func loadStamp(in xcodeprojURL: URL) -> StampFile? {
        let stampURL = xcodeprojURL.appendingPathComponent(".keel-stamp.json")
        guard let data = try? Data(contentsOf: stampURL),
              let stamp = try? JSONDecoder().decode(StampFile.self, from: data),
              stamp.formatVersion == StampFile.currentFormatVersion
        else {
            return nil
        }
        return stamp
    }

    private static func loadExistingStamp(in projectRoot: URL) -> (URL, StampFile)? {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: projectRoot.path) else { return nil }
        for name in entries.sorted() where name.hasSuffix(".xcodeproj") {
            let xcp = projectRoot.appendingPathComponent(name, isDirectory: true)
            if let stamp = loadStamp(in: xcp) {
                return (xcp, stamp)
            }
        }
        return nil
    }

    /// Reconcile root `Package.resolved` and `<Project>.xcodeproj/.../Package.resolved` against `.keel-stamp.json`.
    /// Promotes workspace-only package updates (written by Xcode) to the git-tracked root `Package.resolved`,
    /// preserves root-only updates (from git), and fails explicitly if both diverged since the last generation.
    private static func reconcileLockfile(
        projectRoot: URL,
        xcodeprojURL: URL,
        existingStamp: StampFile?
    ) throws {
        let rootLockURL = projectRoot.appendingPathComponent("Package.resolved")
        let workspaceLockURL = xcodeprojURL.appendingPathComponent(workspaceLockRelativePath)

        let rootData = try? Data(contentsOf: rootLockURL)
        let workspaceData = try? Data(contentsOf: workspaceLockURL)
        let rootSHA = rootData.map(ManifestEvaluator.sha256Hex)
        let workspaceSHA = workspaceData.map(ManifestEvaluator.sha256Hex)

        guard rootSHA != workspaceSHA else {
            return
        }

        if let stamp = existingStamp {
            let baseSHA = stamp.rootLockfileSHA256
            let rootChanged = (rootSHA != baseSHA)
            let workspaceChanged = (workspaceSHA != baseSHA)

            if rootChanged && workspaceChanged {
                if workspaceData != nil {
                    throw ProjectEngineError.conflictingLockfiles(
                        rootPath: rootLockURL.path,
                        workspacePath: workspaceLockURL.path
                    )
                }
                return
            }

            if !rootChanged && workspaceChanged, let workspaceData {
                try writeAtomically(data: workspaceData, to: rootLockURL)
            }
            return
        }

        if let workspaceData {
            if rootData == nil {
                try writeAtomically(data: workspaceData, to: rootLockURL)
            } else {
                throw ProjectEngineError.conflictingLockfiles(
                    rootPath: rootLockURL.path,
                    workspacePath: workspaceLockURL.path
                )
            }
        }
    }

    private static func writeAtomically(data: Data, to url: URL) throws {
        let fm = FileManager.default
        if let existing = try? Data(contentsOf: url), existing == data {
            return
        }
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)")
        try data.write(to: tmp, options: .atomic)
        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: url)
        }
    }

    private static func envMatches(recorded: [String: String?]) -> Bool {
        let currentEnv = ProcessInfo.processInfo.environment
        for (key, recordedVal) in recorded {
            let nowVal = currentEnv[key]
            if nowVal != recordedVal {
                return false
            }
        }
        return true
    }

    private static func lockfileSHA256(in projectRoot: URL) -> String? {
        let url = projectRoot.appendingPathComponent("Package.resolved")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return ManifestEvaluator.sha256Hex(data)
    }

    private static func outputsIntact(xcodeprojURL: URL, expectedHashes: [String: String]) -> Bool {
        for (rel, expHash) in expectedHashes {
            let url = xcodeprojURL.appendingPathComponent(rel)
            guard let data = try? Data(contentsOf: url),
                  ManifestEvaluator.sha256Hex(data) == expHash
            else {
                return false
            }
        }
        return true
    }
}
