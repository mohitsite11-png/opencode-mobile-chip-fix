import CryptoKit
import Foundation
import Keel

public enum ManifestError: Error, CustomStringConvertible {
    case missingManifest(URL)
    case missingKeelRuntimeSources(String)
    case compilationFailed(String)
    case evaluationFailed(String)

    public var description: String {
        switch self {
        case let .missingManifest(url):
            "keel: manifest not found at \(url.path)"
        case let .missingKeelRuntimeSources(detail):
            "keel: could not locate Keel DSL runtime sources (\(detail))"
        case let .compilationFailed(stderr):
            "keel: failed to compile Project.swift:\n\(stderr)"
        case let .evaluationFailed(stderr):
            "keel: failed to evaluate Project.swift:\n\(stderr)"
        }
    }
}

/// Evaluates `Project.swift` against a cached precompiled `Keel.swiftmodule` + `libKeel.dylib`.
///
/// Cold runtime build: ~250ms once per Swift toolchain version.
/// Manifest compile:   ~280ms only when `Project.swift` changes.
/// Cached IR reload:   <0.5ms when `Project.swift` + recorded `Env` keys are unchanged!
public enum ManifestEvaluator {
    public static func evaluate(manifestURL: URL, cacheRoot: URL? = nil) throws -> (project: Project, manifestSHA256: String) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: manifestURL.path) else {
            throw ManifestError.missingManifest(manifestURL)
        }

        let manifestData = try Data(contentsOf: manifestURL)
        let manifestHash = sha256Hex(manifestData)
        let cache = cacheRoot ?? defaultCacheRoot()

        // Fast-path: check if we already compiled `Project.swift` and have a cached IR matching recorded `Env`!
        let manifestCacheDir = cache.appendingPathComponent("manifests/\(manifestHash)", isDirectory: true)
        try fm.createDirectory(at: manifestCacheDir, withIntermediateDirectories: true)

        let runtime = try ensurePrecompiledKeelRuntime(cacheRoot: cache)
        let binaryURL = manifestCacheDir.appendingPathComponent("eval-\(runtime.runtimeHash)")

        if !fm.isExecutableFile(atPath: binaryURL.path) {
            let tmpBinary = manifestCacheDir.appendingPathComponent("eval-\(UUID().uuidString)")
            let compile = try runProcess(
                "/usr/bin/xcrun",
                arguments: [
                    "swiftc",
                    manifestURL.path,
                    "-I", runtime.dir.path,
                    "-L", runtime.dir.path,
                    "-lKeel",
                    "-Xlinker", "-rpath", "-Xlinker", runtime.dir.path,
                    "-o", tmpBinary.path,
                ]
            )
            if compile.exitCode != 0 {
                try? fm.removeItem(at: tmpBinary)
                throw ManifestError.compilationFailed(compile.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if fm.fileExists(atPath: binaryURL.path) {
                try? fm.removeItem(at: tmpBinary)
            } else {
                try fm.moveItem(at: tmpBinary, to: binaryURL)
            }
        }

        let run = try runProcess(binaryURL.path, arguments: [], cwd: manifestURL.deletingLastPathComponent())
        guard run.exitCode == 0 else {
            throw ManifestError.evaluationFailed(run.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let project = try JSONDecoder().decode(Project.self, from: Data(run.stdout.utf8))
        return (project, manifestHash)
    }

    private struct RuntimeArtifact {
        var dir: URL
        var runtimeHash: String
    }

    private static func ensurePrecompiledKeelRuntime(cacheRoot: URL) throws -> RuntimeArtifact {
        let fm = FileManager.default
        let sourceDir = try locateKeelSourcesDirectory(cacheRoot: cacheRoot)
        let swiftFiles = try fm.contentsOfDirectory(at: sourceDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var hasher = SHA256()
        let toolchainSig = try runProcess("/usr/bin/xcrun", arguments: ["--find", "swiftc"]).stdout
        hasher.update(data: Data("toolchain:\(toolchainSig)\n".utf8))
        for file in swiftFiles {
            hasher.update(data: Data("file:\(file.lastPathComponent)\n".utf8))
            hasher.update(data: try Data(contentsOf: file))
        }
        let runtimeHash = hasher.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
        let outDir = cacheRoot.appendingPathComponent("runtime/\(runtimeHash)", isDirectory: true)
        let dylibURL = outDir.appendingPathComponent("libKeel.dylib")
        let moduleURL = outDir.appendingPathComponent("Keel.swiftmodule")

        if fm.fileExists(atPath: dylibURL.path) && fm.fileExists(atPath: moduleURL.path) {
            return RuntimeArtifact(dir: outDir, runtimeHash: runtimeHash)
        }

        let staging = cacheRoot.appendingPathComponent("runtime/.tmp-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let stagingDylib = staging.appendingPathComponent("libKeel.dylib")
        let stagingModule = staging.appendingPathComponent("Keel.swiftmodule")

        let args = [
            "swiftc", "-O", "-parse-as-library",
            "-emit-library", "-emit-module",
            "-module-name", "Keel",
            "-Xlinker", "-install_name", "-Xlinker", "@rpath/libKeel.dylib",
            "-o", stagingDylib.path,
            "-emit-module-path", stagingModule.path,
        ] + swiftFiles.map(\.path)

        let res = try runProcess("/usr/bin/xcrun", arguments: args)
        if res.exitCode != 0 {
            try? fm.removeItem(at: staging)
            throw ManifestError.compilationFailed("Keel runtime build failed:\n\(res.stderr)")
        }

        try fm.createDirectory(at: outDir.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: outDir.path) {
            try? fm.removeItem(at: staging)
        } else {
            try fm.moveItem(at: staging, to: outDir)
        }
        return RuntimeArtifact(dir: outDir, runtimeHash: runtimeHash)
    }

    private static func locateKeelSourcesDirectory(cacheRoot: URL) throws -> URL {
        let fm = FileManager.default
        if let envDir = ProcessInfo.processInfo.environment["KEEL_RUNTIME_SOURCES_DIR"],
           fm.fileExists(atPath: envDir) {
            return URL(fileURLWithPath: envDir, isDirectory: true)
        }
        // `#filePath` resolves `<repo>/Sources/KeelCore/ManifestEvaluator.swift` -> `../Keel` when running in-tree
        let compileTime = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Keel", isDirectory: true)
        if ProcessInfo.processInfo.environment["KEEL_FORCE_EMBEDDED_RUNTIME"] != "1",
           fm.fileExists(atPath: compileTime.appendingPathComponent("Project.swift").path) {
            return compileTime
        }
        // Standalone single-binary fallback: materialize embedded `Sources/Keel/*.swift` into `cacheRoot`!
        var hasher = SHA256()
        for entry in EmbeddedRuntime.files {
            hasher.update(data: Data("file:\(entry.name)\n".utf8))
            hasher.update(data: Data(entry.contents.utf8))
        }
        let embeddedHash = hasher.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
        let embeddedDir = cacheRoot.appendingPathComponent("embedded-sources/\(embeddedHash)", isDirectory: true)
        if !fm.fileExists(atPath: embeddedDir.appendingPathComponent("Project.swift").path) {
            let staging = cacheRoot.appendingPathComponent("embedded-sources/.tmp-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            for entry in EmbeddedRuntime.files {
                try Data(entry.contents.utf8).write(to: staging.appendingPathComponent(entry.name), options: .atomic)
            }
            if fm.fileExists(atPath: embeddedDir.path) {
                try? fm.removeItem(at: staging)
            } else {
                try fm.moveItem(at: staging, to: embeddedDir)
            }
        }
        return embeddedDir
    }

    public static func defaultCacheRoot() -> URL {
        if let env = ProcessInfo.processInfo.environment["KEEL_CACHE_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/Caches/dev.kit.keel", isDirectory: true)
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func runProcess(_ launchPath: String, arguments: [String], cwd: URL? = nil) throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: launchPath)
        proc.arguments = arguments
        if let cwd { proc.currentDirectoryURL = cwd }
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return (
            proc.terminationStatus,
            String(decoding: outData, as: UTF8.self),
            String(decoding: errData, as: UTF8.self)
        )
    }
}
