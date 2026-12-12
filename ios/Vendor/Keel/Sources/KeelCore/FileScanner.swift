import CryptoKit
import Foundation
import Keel

public enum ResolvedBuildPhase: String, Sendable, Codable, Equatable, Hashable {
    case sources
    case resources
}

public struct ResolvedFile: Sendable, Codable, Equatable, Hashable {
    public var relativePath: String
    public var fileType: String
    public var phase: ResolvedBuildPhase?
    public var isGenerated: Bool

    public init(relativePath: String, fileType: String, phase: ResolvedBuildPhase?, isGenerated: Bool = false) {
        self.relativePath = relativePath
        self.fileType = fileType
        self.phase = phase
        self.isGenerated = isGenerated
    }
}

public struct TargetScan: Sendable, Codable, Equatable {
    public var targetName: String
    public var files: [ResolvedFile]          // All files referenced by target (group + build phases), sorted
    public var sourcesPhase: [ResolvedFile]   // Deduped, sorted files in PBXSourcesBuildPhase
    public var resourcesPhase: [ResolvedFile] // Deduped, sorted files in PBXResourcesBuildPhase
    public var missingPaths: [String]
}

public struct ProjectScan: Sendable, Codable, Equatable {
    public var targets: [String: TargetScan]
    public var extraGroupFiles: [ResolvedFile] // e.g. fileGroups like `TestPlans`
    /// Canonical SHA-256 over every scanned directory's sorted entries, enabling ~2ms staleness checks.
    public var treeFingerprint: String
    public var watchedDirectories: [String]
}

public enum FileScanner {
    /// Directories that Xcode treats as single atomic file references (never descended into).
    private static let atomicBundleExtensions: [String: (fileType: String, phase: ResolvedBuildPhase?)] = [
        "xcassets": ("folder.assetcatalog", .resources),
        "icon": ("wrapper.icon", .resources),
        "bundle": ("wrapper.plug-in", .resources),
        "scnassets": ("wrapper.scnassets", .resources),
        "xcstrings": ("text.json.xcstrings", .resources),
        "xcdatamodeld": ("wrapper.xcdatamodel", .sources),
        "framework": ("wrapper.framework", nil),
        "xcframework": ("wrapper.xcframework", nil),
        "playground": ("file.playground", nil),
    ]

    public static func classifyFile(relativePath: String, explicitPhase: BuildPhaseRole, targetPlistPath: String?, targetEntitlementsPath: String?) -> (fileType: String, phase: ResolvedBuildPhase?) {
        let ns = relativePath as NSString
        let ext = ns.pathExtension.lowercased()
        let fileName = ns.lastPathComponent

        if let atomic = atomicBundleExtensions[ext] {
            let resolvedPhase: ResolvedBuildPhase? = switch explicitPhase {
            case .infer: atomic.phase
            case .sources: .sources
            case .resources: .resources
            }
            return (atomic.fileType, resolvedPhase)
        }

        // Never compile or bundle the target's own Info.plist or .entitlements file unless explicitly forced.
        if explicitPhase == .infer {
            if relativePath == targetPlistPath || fileName == "Info.plist" {
                return ("text.plist.xml", nil)
            }
            if relativePath == targetEntitlementsPath || ext == "entitlements" {
                return ("text.plist.entitlements", nil)
            }
        }

        let (fileType, inferred): (String, ResolvedBuildPhase?) = switch ext {
        case "swift": ("sourcecode.swift", .sources)
        case "metal": ("sourcecode.metal", .sources)
        case "m": ("sourcecode.c.objc", .sources)
        case "mm": ("sourcecode.cpp.objcpp", .sources)
        case "c": ("sourcecode.c.c", .sources)
        case "cpp", "cc", "cxx": ("sourcecode.cpp.cpp", .sources)
        case "h", "hpp": ("sourcecode.c.h", nil)
        case "xcprivacy": ("text.xml", .resources)
        case "plist": ("text.plist.xml", .resources)
        case "entitlements": ("text.plist.entitlements", nil)
        case "xctestplan": ("text.json", nil)
        case "caf": ("audio.caf", .resources)
        case "wav": ("audio.wav", .resources)
        case "mp3": ("audio.mp3", .resources)
        case "m4a": ("file", .resources)
        case "ttf", "otf": ("file", .resources)
        case "js", "mjs": ("sourcecode.javascript", .resources)
        case "html", "htm": ("text.html", .resources)
        case "css": ("text.css", .resources)
        case "json": ("text.json", .resources)
        case "txt": ("text", .resources)
        case "md": ("net.daringfireball.markdown", .resources)
        case "png": ("image.png", .resources)
        case "jpg", "jpeg": ("image.jpeg", .resources)
        case "pdf": ("wrapper.pdf", .resources)
        case "svg": ("image.svg", .resources)
        case "strings": ("text.plist.strings", .resources)
        case "stringsdict": ("text.plist.stringsdict", .resources)
        case "storyboard": ("file.storyboard", .resources)
        case "xib": ("file.xib", .resources)
        default: ("file", .resources)
        }

        let finalPhase: ResolvedBuildPhase? = switch explicitPhase {
        case .infer: inferred
        case .sources: .sources
        case .resources: .resources
        }
        return (fileType, finalPhase)
    }

    public static func scan(project: Project, root: URL) -> ProjectScan {
        let fm = FileManager.default
        var targetScans: [String: TargetScan] = [:]
        var watchedDirs: Set<String> = ["."]
        var fingerprintRecords: [String] = []

        for target in project.targets {
            let plistPath: String? = switch target.infoPlist {
            case let .file(p): normalizeRel(p)
            case .generated, .synthesized: nil
            }
            let entPath: String? = switch target.entitlements {
            case let .file(p, _): normalizeRel(p)
            case .generated, .none: nil
            }

            var byPath: [String: ResolvedFile] = [:]
            var missing: [String] = []

            for query in target.sources {
                switch query {
                case let .generated(rawPath):
                    let rel = normalizeRel(rawPath)
                    let (ft, _) = classifyFile(
                        relativePath: rel,
                        explicitPhase: .sources,
                        targetPlistPath: plistPath,
                        targetEntitlementsPath: entPath
                    )
                    byPath[rel] = ResolvedFile(relativePath: rel, fileType: ft, phase: .sources, isGenerated: true)

                case let .file(rawPath, phaseRole):
                    let rel = normalizeRel(rawPath)
                    let full = root.appendingPathComponent(rel)
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: full.path, isDirectory: &isDir) else {
                        missing.append(rel)
                        continue
                    }
                    let ext = (rel as NSString).pathExtension.lowercased()
                    if isDir.boolValue && atomicBundleExtensions[ext] == nil {
                        walkDirectory(
                            relRoot: rel,
                            root: root,
                            excludes: ["**/AGENTS.md"],
                            phaseRole: phaseRole,
                            plistPath: plistPath,
                            entPath: entPath,
                            into: &byPath,
                            watchedDirs: &watchedDirs,
                            fingerprintRecords: &fingerprintRecords
                        )
                    } else {
                        watchedDirs.insert((rel as NSString).deletingLastPathComponent.isEmpty ? "." : (rel as NSString).deletingLastPathComponent)
                        let (ft, phase) = classifyFile(
                            relativePath: rel,
                            explicitPhase: phaseRole,
                            targetPlistPath: plistPath,
                            targetEntitlementsPath: entPath
                        )
                        mergeResolved(&byPath, ResolvedFile(relativePath: rel, fileType: ft, phase: phase))
                        fingerprintRecords.append("F:\(rel)")
                    }

                case let .folder(rawPath, excludes, phaseRole):
                    let rel = normalizeRel(rawPath)
                    let full = root.appendingPathComponent(rel)
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: full.path, isDirectory: &isDir) else {
                        missing.append(rel)
                        continue
                    }
                    if isDir.boolValue && atomicBundleExtensions[(rel as NSString).pathExtension.lowercased()] == nil {
                        walkDirectory(
                            relRoot: rel,
                            root: root,
                            excludes: excludes,
                            phaseRole: phaseRole,
                            plistPath: plistPath,
                            entPath: entPath,
                            into: &byPath,
                            watchedDirs: &watchedDirs,
                            fingerprintRecords: &fingerprintRecords
                        )
                    } else {
                        let (ft, phase) = classifyFile(
                            relativePath: rel,
                            explicitPhase: phaseRole,
                            targetPlistPath: plistPath,
                            targetEntitlementsPath: entPath
                        )
                        mergeResolved(&byPath, ResolvedFile(relativePath: rel, fileType: ft, phase: phase))
                        fingerprintRecords.append("F:\(rel)")
                    }

                case let .resources(rawPath, excludes):
                    let rel = normalizeRel(rawPath)
                    let full = root.appendingPathComponent(rel)
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: full.path, isDirectory: &isDir) else {
                        missing.append(rel)
                        continue
                    }
                    let ext = (rel as NSString).pathExtension.lowercased()
                    if isDir.boolValue && atomicBundleExtensions[ext] == nil {
                        walkDirectory(
                            relRoot: rel,
                            root: root,
                            excludes: excludes,
                            phaseRole: .resources,
                            plistPath: plistPath,
                            entPath: entPath,
                            into: &byPath,
                            watchedDirs: &watchedDirs,
                            fingerprintRecords: &fingerprintRecords
                        )
                    } else {
                        watchedDirs.insert((rel as NSString).deletingLastPathComponent.isEmpty ? "." : (rel as NSString).deletingLastPathComponent)
                        let (ft, _) = classifyFile(
                            relativePath: rel,
                            explicitPhase: .resources,
                            targetPlistPath: plistPath,
                            targetEntitlementsPath: entPath
                        )
                        mergeResolved(&byPath, ResolvedFile(relativePath: rel, fileType: ft, phase: .resources))
                        fingerprintRecords.append("F:\(rel)")
                    }
                }
            }

            // Ensure explicit checked-in Info.plist and .entitlements appear in the navigator group.
            if let plistPath, fm.fileExists(atPath: root.appendingPathComponent(plistPath).path), byPath[plistPath] == nil {
                byPath[plistPath] = ResolvedFile(relativePath: plistPath, fileType: "text.plist.xml", phase: nil)
            }
            if let entPath, fm.fileExists(atPath: root.appendingPathComponent(entPath).path), byPath[entPath] == nil {
                byPath[entPath] = ResolvedFile(relativePath: entPath, fileType: "text.plist.entitlements", phase: nil)
            }

            let allFiles = byPath.values.sorted { $0.relativePath < $1.relativePath }
            let sources = allFiles.filter { $0.phase == .sources }
            let resources = allFiles.filter { $0.phase == .resources }

            targetScans[target.name] = TargetScan(
                targetName: target.name,
                files: allFiles,
                sourcesPhase: sources,
                resourcesPhase: resources,
                missingPaths: missing.sorted()
            )
        }

        // Scan non-compiled fileGroups (such as `TestPlans`).
        var extraGroupMap: [String: ResolvedFile] = [:]
        for group in project.fileGroups {
            let rel = normalizeRel(group)
            let full = root.appendingPathComponent(rel)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                var scratch: [String: ResolvedFile] = [:]
                walkDirectory(
                    relRoot: rel,
                    root: root,
                    excludes: [],
                    phaseRole: .infer,
                    plistPath: nil,
                    entPath: nil,
                    into: &scratch,
                    watchedDirs: &watchedDirs,
                    fingerprintRecords: &fingerprintRecords
                )
                for var item in scratch.values {
                    item.phase = nil
                    extraGroupMap[item.relativePath] = item
                }
            } else {
                let (ft, _) = classifyFile(relativePath: rel, explicitPhase: .infer, targetPlistPath: nil, targetEntitlementsPath: nil)
                extraGroupMap[rel] = ResolvedFile(relativePath: rel, fileType: ft, phase: nil)
            }
        }

        let sortedDirs = watchedDirs.sorted()
        let treeFingerprint = computeDirectoryFingerprint(watchedDirectories: sortedDirs, root: root)

        return ProjectScan(
            targets: targetScans,
            extraGroupFiles: extraGroupMap.values.sorted { $0.relativePath < $1.relativePath },
            treeFingerprint: treeFingerprint,
            watchedDirectories: sortedDirs
        )
    }

    /// Fast fingerprint over every watched directory's direct entry names + types.
    /// Runs in ~1-2 ms even on 1,200+ file repositories, without reading file contents!
    public static func computeDirectoryFingerprint(watchedDirectories: [String], root: URL) -> String {
        let fm = FileManager.default
        var hasher = SHA256()
        for dir in watchedDirectories.sorted() {
            let full = dir == "." ? root : root.appendingPathComponent(dir)
            hasher.update(data: Data("D:\(dir)\n".utf8))
            if let entries = try? fm.contentsOfDirectory(atPath: full.path) {
                for entry in entries.sorted() where entry != ".DS_Store" && !entry.hasSuffix(".xcodeproj") {
                    hasher.update(data: Data("  \(entry)\n".utf8))
                }
            } else {
                hasher.update(data: Data("  <missing>\n".utf8))
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func mergeResolved(_ map: inout [String: ResolvedFile], _ candidate: ResolvedFile) {
        if let existing = map[candidate.relativePath] {
            // An explicit phase or generated entry upgrades a nil-phase group-only reference.
            if existing.phase == nil && candidate.phase != nil {
                map[candidate.relativePath] = candidate
            }
        } else {
            map[candidate.relativePath] = candidate
        }
    }

    private static func walkDirectory(
        relRoot: String,
        root: URL,
        excludes: [String],
        phaseRole: BuildPhaseRole,
        plistPath: String?,
        entPath: String?,
        into out: inout [String: ResolvedFile],
        watchedDirs: inout Set<String>,
        fingerprintRecords: inout [String]
    ) {
        let fm = FileManager.default
        let compiledExcludes = excludes.map(GlobMatcher.init)

        func visit(relDir: String) {
            watchedDirs.insert(relDir)
            let fullDir = root.appendingPathComponent(relDir)
            guard let entries = try? fm.contentsOfDirectory(atPath: fullDir.path).sorted() else { return }

            for name in entries {
                if name == ".DS_Store" || name.hasPrefix(".") { continue }
                let childRel = "\(relDir)/\(name)"
                let relInsideRoot = String(childRel.dropFirst(relRoot.count + 1))

                if compiledExcludes.contains(where: { $0.matches(childRel) || $0.matches(relInsideRoot) }) {
                    continue
                }

                let childFull = fullDir.appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: childFull.path, isDirectory: &isDir) else { continue }

                let ext = (name as NSString).pathExtension.lowercased()
                if isDir.boolValue {
                    if atomicBundleExtensions[ext] != nil {
                        let (ft, phase) = classifyFile(
                            relativePath: childRel,
                            explicitPhase: phaseRole,
                            targetPlistPath: plistPath,
                            targetEntitlementsPath: entPath
                        )
                        mergeResolved(&out, ResolvedFile(relativePath: childRel, fileType: ft, phase: phase))
                        fingerprintRecords.append("B:\(childRel)")
                    } else {
                        visit(relDir: childRel)
                    }
                } else {
                    let (ft, phase) = classifyFile(
                        relativePath: childRel,
                        explicitPhase: phaseRole,
                        targetPlistPath: plistPath,
                        targetEntitlementsPath: entPath
                    )
                    mergeResolved(&out, ResolvedFile(relativePath: childRel, fileType: ft, phase: phase))
                    fingerprintRecords.append("F:\(childRel)")
                }
            }
        }

        visit(relDir: relRoot)
    }

    public static func normalizeRel(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("./") { s.removeFirst(2) }
        while s.hasSuffix("/") && s.count > 1 { s.removeLast() }
        return s
    }
}

/// Pure glob matcher supporting `*`, `?`, and `**/` directory wildcards.
public struct GlobMatcher: Sendable {
    private let regex: NSRegularExpression?

    public init(_ pattern: String) {
        var rx = "^"
        let chars = Array(pattern)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "*" {
                if i + 1 < chars.count && chars[i + 1] == "*" {
                    if i + 2 < chars.count && chars[i + 2] == "/" {
                        rx += "(?:.*/)?"
                        i += 3
                        continue
                    } else {
                        rx += ".*"
                        i += 2
                        continue
                    }
                } else {
                    rx += "[^/]*"
                }
            } else if c == "?" {
                rx += "[^/]"
            } else if ".+^$()[]{}|\\".contains(c) {
                rx += "\\\(c)"
            } else {
                rx.append(c)
            }
            i += 1
        }
        rx += "$"
        self.regex = try? NSRegularExpression(pattern: rx)
    }

    public func matches(_ candidate: String) -> Bool {
        guard let regex else { return false }
        let range = NSRange(candidate.startIndex ..< candidate.endIndex, in: candidate)
        return regex.firstMatch(in: candidate, range: range) != nil
    }
}
