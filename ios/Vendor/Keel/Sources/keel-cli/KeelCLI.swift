import Foundation
import Keel
import KeelCore

@main
enum KeelCLI {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        do {
            let code = try run(args: args)
            exit(code)
        } catch {
            fputs("\(error)\n", stderr)
            exit(1)
        }
    }

    private static func run(args: [String]) throws -> Int32 {
        guard let sub = args.first else {
            printUsage()
            return 64
        }
        let rest = Array(args.dropFirst())

        switch sub {
        case "-h", "--help", "help":
            printUsage()
            return 0

        case "generate", "gen":
            let opts = parseCommonFlags(rest)
            let rep = try ProjectEngine.generate(manifestURL: opts.specURL, root: opts.rootURL)
            for d in rep.diagnostics {
                fputs("\(d)\n", stderr)
            }
            if !opts.quiet {
                print(String(
                    format: "keel: generated %@.xcodeproj (%d files updated, %.1f ms)",
                    rep.projectName,
                    rep.filesWritten,
                    rep.elapsedMilliseconds
                ))
            }
            return 0

        case "ensure":
            let opts = parseCommonFlags(rest)
            let rep = try ProjectEngine.ensure(manifestURL: opts.specURL, root: opts.rootURL)
            for d in rep.diagnostics {
                fputs("\(d)\n", stderr)
            }
            if !opts.quiet {
                switch rep.outcome {
                case .upToDate:
                    print(String(format: "keel: %@.xcodeproj up to date (%.2f ms)", rep.projectName, rep.elapsedMilliseconds))
                case .regeneratedFromCachedIR:
                    print(String(
                        format: "keel: refreshed %@.xcodeproj from cached IR (%d files updated, %.1f ms)",
                        rep.projectName,
                        rep.filesWritten,
                        rep.elapsedMilliseconds
                    ))
                case .regeneratedFull:
                    print(String(
                        format: "keel: generated %@.xcodeproj (%d files updated, %.1f ms)",
                        rep.projectName,
                        rep.filesWritten,
                        rep.elapsedMilliseconds
                    ))
                }
            }
            return 0

        case "check", "validate":
            let opts = parseCommonFlags(rest)
            let diags = try ProjectEngine.check(manifestURL: opts.specURL, root: opts.rootURL)
            for d in diags {
                fputs("\(d)\n", stderr)
            }
            let errors = diags.filter { $0.severity == .error }
            if errors.isEmpty {
                if !opts.quiet {
                    print("keel: Project.swift passed all validation checks")
                }
                return 0
            }
            return 1

        case "dump-ir":
            let opts = parseCommonFlags(rest)
            let (project, _) = try ManifestEvaluator.evaluate(manifestURL: opts.specURL)
            let enc = JSONEncoder()
            enc.outputFormatting = [.sortedKeys, .prettyPrinted]
            let data = try enc.encode(project)
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
            return 0

        case "target-id":
            guard let targetName = rest.first(where: { !$0.hasPrefix("-") }) else {
                fputs("keel target-id: missing <TargetName>\n", stderr)
                return 64
            }
            let opts = parseCommonFlags(rest.filter { $0 != targetName })
            var pinned: [String: String] = [:]
            if FileManager.default.fileExists(atPath: opts.specURL.path),
               let (proj, _) = try? ManifestEvaluator.evaluate(manifestURL: opts.specURL) {
                pinned = proj.pinnedTargetIDs
            }
            print(DeterministicIDTable.nativeTargetID(targetName, pinned: pinned))
            return 0

        case "migrate":
            var ymlPath = "project.yml"
            var outPath: String? = nil
            var writeFiles = false
            var preserveIDs = false
            var i = 0
            while i < rest.count {
                switch rest[i] {
                case "--write", "-w":
                    writeFiles = true
                case "--preserve-target-ids":
                    preserveIDs = true
                case "--out", "-o":
                    i += 1
                    if i < rest.count { outPath = rest[i] }
                default:
                    if !rest[i].hasPrefix("-") {
                        ymlPath = rest[i]
                    }
                }
                i += 1
            }
            let ymlURL = URL(fileURLWithPath: ymlPath).standardizedFileURL
            let res = try YAMLConverter.migrate(projectYMLURL: ymlURL, preserveTargetIDsFromPBXProj: preserveIDs)
            if writeFiles || outPath != nil {
                let rootDir = ymlURL.deletingLastPathComponent()
                let destURL = outPath.map { URL(fileURLWithPath: $0).standardizedFileURL }
                    ?? rootDir.appendingPathComponent("Project.swift")
                try res.swiftSource.write(to: destURL, atomically: true, encoding: .utf8)
                if writeFiles, let lockSrc = res.liftedLockfileFrom {
                    let rootLock = rootDir.appendingPathComponent("Package.resolved")
                    if !FileManager.default.fileExists(atPath: rootLock.path) {
                        try FileManager.default.copyItem(atPath: lockSrc, toPath: rootLock.path)
                        print("keel: lifted Package.resolved to \(rootLock.path)")
                    }
                }
                print("keel: wrote \(destURL.path)")
            } else {
                FileHandle.standardOutput.write(Data(res.swiftSource.utf8))
            }
            return 0

        default:
            fputs("keel: unknown command '\(sub)'\n", stderr)
            printUsage()
            return 64
        }
    }

    private struct CommonFlags {
        var specURL: URL
        var rootURL: URL?
        var quiet: Bool
    }

    private static func parseCommonFlags(_ args: [String]) -> CommonFlags {
        var spec = "Project.swift"
        var root: String? = nil
        var quiet = false
        var i = 0
        while i < args.count {
            switch args[i] {
            case "-q", "--quiet":
                quiet = true
            case "-s", "--spec", "--manifest":
                i += 1
                if i < args.count { spec = args[i] }
            case "-r", "--root":
                i += 1
                if i < args.count { root = args[i] }
            default:
                break
            }
            i += 1
        }
        let specURL = URL(fileURLWithPath: spec).standardizedFileURL
        let rootURL = root.map { URL(fileURLWithPath: $0).standardizedFileURL }
        return CommonFlags(specURL: specURL, rootURL: rootURL, quiet: quiet)
    }

    private static func printUsage() {
        let text = """
        keel — Principled declarative Xcode project compiler

        USAGE:
          keel ensure   [-s Project.swift] [-q]   Fast (~2ms) staleness check; regenerate only if stale
          keel generate [-s Project.swift] [-q]   Evaluate Project.swift, validate, and emit .xcodeproj
          keel check    [-s Project.swift]        Validate Project.swift, plists, entitlements & paths
          keel migrate  [project.yml] [--write]   Convert XcodeGen project.yml (+ includes) to Project.swift
          keel target-id <TargetName>             Print deterministic 24-hex PBXNativeTarget UUID
          keel dump-ir  [-s Project.swift]        Print canonical evaluated Project IR JSON
        """
        print(text)
    }
}
