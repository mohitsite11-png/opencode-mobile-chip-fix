import Foundation
import Keel

public enum DiagnosticSeverity: String, Sendable, Codable, Equatable {
    case error
    case warning
}

public struct Diagnostic: Sendable, Codable, Equatable, CustomStringConvertible {
    public var severity: DiagnosticSeverity
    public var code: String
    public var target: String?
    public var message: String
    public var hint: String?

    public init(
        severity: DiagnosticSeverity = .error,
        code: String,
        target: String? = nil,
        message: String,
        hint: String? = nil
    ) {
        self.severity = severity
        self.code = code
        self.target = target
        self.message = message
        self.hint = hint
    }

    public var description: String {
        let scope = target.map { "[\($0)] " } ?? ""
        let base = "\(severity.rawValue): (\(code)) \(scope)\(message)"
        if let hint {
            return "\(base)\n  hint: \(hint)"
        }
        return base
    }
}

/// Total static validator over `Project` + `ProjectScan`.
///
/// Catches cross-file Apple platform mistakes at generation/check time instead of letting
/// `xcodebuild`, `installd`, or App Store Connect fail 10 minutes into an archive.
public enum Validator {
    public static func validate(project: Project, scan: ProjectScan, root: URL) -> [Diagnostic] {
        let fm = FileManager.default
        var diags: [Diagnostic] = []

        // 1. Unique target names
        var targetsByName: [String: TargetSpec] = [:]
        for target in project.targets {
            if targetsByName[target.name] != nil {
                diags.append(Diagnostic(
                    code: "duplicate-target",
                    target: target.name,
                    message: "Target '\(target.name)' is declared more than once."
                ))
            }
            targetsByName[target.name] = target
        }

        // 2. Unique bundle IDs across non-test targets (and overall)
        var bundleOwners: [String: String] = [:]
        for target in project.targets {
            let effectiveBundleID = target.bundleID ?? "\(project.bundleIDPrefix).\(target.name)"
            if let existing = bundleOwners[effectiveBundleID] {
                diags.append(Diagnostic(
                    code: "duplicate-bundle-id",
                    target: target.name,
                    message: "Bundle identifier '\(effectiveBundleID)' is shared by '\(existing)' and '\(target.name)'."
                ))
            } else {
                bundleOwners[effectiveBundleID] = target.name
            }
        }

        // 3. Local Swift packages must exist on disk with a `Package.swift`
        for pkg in project.packages {
            if case let .local(relPath) = pkg.source {
                let pkgDir = relPath.hasPrefix("/") ? URL(fileURLWithPath: relPath) : root.appendingPathComponent(relPath)
                let manifest = pkgDir.appendingPathComponent("Package.swift")
                if !fm.fileExists(atPath: manifest.path) {
                    diags.append(Diagnostic(
                        code: "missing-local-package",
                        message: "Local Swift package '\(pkg.name)' has no Package.swift at '\(relPath)/Package.swift'."
                    ))
                }
            }
        }

        // 4. Dependency graph acyclicity + target existence
        for target in project.targets {
            for dep in target.targetDependencies where targetsByName[dep] == nil {
                diags.append(Diagnostic(
                    code: "unknown-target-dependency",
                    target: target.name,
                    message: "Target '\(target.name)' depends on unknown target '\(dep)'."
                ))
            }
        }
        detectCycles(targets: targetsByName, into: &diags)

        // 5. Extension embedding + bundle-ID prefix invariants
        var embeddedInApp: [String: String] = [:]
        for target in project.targets where target.role == .application {
            let hostBundleID = target.bundleID ?? "\(project.bundleIDPrefix).\(target.name)"
            for extName in target.embeddedExtensions {
                guard let ext = targetsByName[extName] else {
                    diags.append(Diagnostic(
                        code: "unknown-embedded-extension",
                        target: target.name,
                        message: "App '\(target.name)' embeds unknown extension '\(extName)'."
                    ))
                    continue
                }
                embeddedInApp[extName] = target.name
                let extBundleID = ext.bundleID ?? "\(project.bundleIDPrefix).\(ext.name)"
                if !extBundleID.hasPrefix(hostBundleID + ".") {
                    diags.append(Diagnostic(
                        code: "extension-bundle-id-prefix",
                        target: ext.name,
                        message: "Extension '\(ext.name)' bundle ID '\(extBundleID)' must start with host app '\(target.name)' bundle ID '\(hostBundleID).'.",
                        hint: "Apple's installd and TestFlight reject app extensions whose CFBundleIdentifier is not strictly nested under their host app."
                    ))
                }
            }
        }

        for target in project.targets where target.role == .appExtension {
            if embeddedInApp[target.name] == nil {
                diags.append(Diagnostic(
                    severity: .error,
                    code: "orphan-extension",
                    target: target.name,
                    message: "App extension '\(target.name)' is not embedded in any AppTarget.",
                    hint: "Pass `embed: [\(target.name)]` to its host App(...)."
                ))
            }
        }

        // 6. Per-target settings, generated sources, Info.plist, entitlements, and bridging headers
        for target in project.targets {
            let combinedSettings = target.entitlements.capabilities.map(\.impliedSettings).combined() <> target.settings
            let resolved = SettingsResolver.resolve(defaults: [:], settings: combinedSettings)
            for conflict in resolved.conflicts {
                let scopeName = conflict.scope?.name ?? "base"
                diags.append(Diagnostic(
                    code: "conflicting-setting",
                    target: target.name,
                    message: "Conflicting values for '\(conflict.key)' in \(scopeName) (\(conflict.firstOrigin) vs \(conflict.secondOrigin)).",
                    hint: "Use `Settings.set(\"\(conflict.key)\", ..., override: true)` when intentionally overriding a scalar setting."
                ))
            }

            if let tScan = scan.targets[target.name] {
                for missing in tScan.missingPaths {
                    diags.append(Diagnostic(
                        code: "missing-source-path",
                        target: target.name,
                        message: "Referenced source/resource path '\(missing)' does not exist on disk."
                    ))
                }
                if tScan.sourcesPhase.isEmpty {
                    diags.append(Diagnostic(
                        code: "empty-sources",
                        target: target.name,
                        message: "Target '\(target.name)' resolves zero source files to compile."
                    ))
                }
            }

            // Check `.generated(path)` sources match a `preBuildScripts` output on this target or a transitive target dependency!
            let reachableTargets = transitiveTargets(from: target.name, targets: targetsByName)
            let declaredOutputs = Set(
                reachableTargets
                    .compactMap { targetsByName[$0] }
                    .flatMap(\.preBuildScripts)
                    .flatMap(\.outputs)
                    .map {
                        $0.replacingOccurrences(of: "$(SRCROOT)/", with: "")
                            .replacingOccurrences(of: "${SRCROOT}/", with: "")
                    }
            )
            for query in target.sources {
                if case let .generated(rawPath) = query {
                    let norm = FileScanner.normalizeRel(rawPath)
                    if !declaredOutputs.contains(norm) {
                        diags.append(Diagnostic(
                            code: "unproduced-generated-source",
                            target: target.name,
                            message: "Generated source '\(norm)' is not listed in any preBuildScripts.outputs on '\(target.name)'.",
                            hint: "Add '$(SRCROOT)/\(norm)' to the producing BuildScript's `outputs`."
                        ))
                    }
                }
            }

            // Info.plist checks
            switch target.infoPlist {
            case let .file(plistRel):
                let plistURL = root.appendingPathComponent(plistRel)
                if !fm.fileExists(atPath: plistURL.path) {
                    diags.append(Diagnostic(
                        code: "missing-infoplist",
                        target: target.name,
                        message: "Info.plist file '\(plistRel)' does not exist."
                    ))
                } else if let plistDict = try? PlistCodec.parseFile(at: plistURL) {
                    if target.role == .appExtension {
                        if case let .dict(nsExt)? = plistDict["NSExtension"],
                           case let .string(pt)? = nsExt["NSExtensionPointIdentifier"],
                           !pt.isEmpty {
                            // Valid extension point
                        } else {
                            diags.append(Diagnostic(
                                code: "missing-extension-point",
                                target: target.name,
                                message: "Extension Info.plist '\(plistRel)' has no NSExtension.NSExtensionPointIdentifier."
                            ))
                        }
                    }
                }
                // Catch Xcode's silent `INFOPLIST_KEY_*` ignore bug when using a custom Info.plist!
                for assign in combinedSettings.assignments where assign.key.hasPrefix("INFOPLIST_KEY_") {
                    diags.append(Diagnostic(
                        code: "ignored-infoplist-key",
                        target: target.name,
                        message: "Build setting '\(assign.key)' is silently ignored by Xcode because '\(target.name)' uses custom Info.plist '\(plistRel)' (GENERATE_INFOPLIST_FILE = NO).",
                        hint: "Move the key into '\(plistRel)' or switch `infoPlist` to `.synthesized` / `.generated(...)`."
                    ))
                }
            case let .generated(props):
                if target.role == .appExtension {
                    if case let .dict(nsExt)? = props["NSExtension"],
                       case .string? = nsExt["NSExtensionPointIdentifier"] {
                    } else {
                        diags.append(Diagnostic(
                            code: "missing-extension-point",
                            target: target.name,
                            message: "Generated Info.plist for extension '\(target.name)' must define NSExtension.NSExtensionPointIdentifier."
                        ))
                    }
                }
            case .synthesized:
                break
            }

            // Bridging header existence check
            for (_, cfgMap) in resolved.byConfig {
                if case let .scalar(header)? = cfgMap["SWIFT_OBJC_BRIDGING_HEADER"], !header.isEmpty {
                    let clean = header.replacingOccurrences(of: "$(SRCROOT)/", with: "")
                    if !fm.fileExists(atPath: root.appendingPathComponent(clean).path) {
                        diags.append(Diagnostic(
                            code: "missing-bridging-header",
                            target: target.name,
                            message: "SWIFT_OBJC_BRIDGING_HEADER '\(header)' does not exist on disk."
                        ))
                        break
                    }
                }
            }

            // Entitlements checks
            validateEntitlements(target: target, resolvedSettings: resolved, root: root, into: &diags)
        }

        // 7. Scheme & TestPlan existence checks
        let allSchemes: [(String, [TestPlanRef])] =
            project.targets.compactMap { t in t.defaultScheme.map { (t.name, $0.testPlans) } }
            + project.schemes.map { ($0.name, $0.testPlans) }
        for (schemeName, plans) in allSchemes {
            let defaults = plans.filter(\.isDefault)
            if defaults.count > 1 {
                diags.append(Diagnostic(
                    code: "multiple-default-testplans",
                    message: "Scheme '\(schemeName)' marks \(defaults.count) test plans as default; at most one can be default."
                ))
            }
            for plan in plans {
                if !fm.fileExists(atPath: root.appendingPathComponent(plan.path).path) {
                    diags.append(Diagnostic(
                        code: "missing-testplan",
                        message: "Scheme '\(schemeName)' references missing test plan '\(plan.path)'."
                    ))
                }
            }
        }

        return diags
    }

    private static func validateEntitlements(
        target: TargetSpec,
        resolvedSettings: ResolvedConfigSettings,
        root: URL,
        into diags: inout [Diagnostic]
    ) {
        let fm = FileManager.default
        let effectiveDict: [String: PlistValue]?

        switch target.entitlements {
        case .none:
            effectiveDict = nil
        case let .generated(caps, extra):
            effectiveDict = Capability.mergeEntitlements(caps, extra: extra)
        case let .file(entRel, assertedCaps):
            let entURL = root.appendingPathComponent(entRel)
            guard fm.fileExists(atPath: entURL.path) else {
                diags.append(Diagnostic(
                    code: "missing-entitlements",
                    target: target.name,
                    message: "Entitlements file '\(entRel)' does not exist."
                ))
                return
            }
            guard let parsed = try? PlistCodec.parseFile(at: entURL) else {
                diags.append(Diagnostic(
                    code: "invalid-entitlements",
                    target: target.name,
                    message: "Entitlements file '\(entRel)' could not be parsed as a valid XML property list."
                ))
                return
            }
            effectiveDict = parsed

            // Verify every asserted capability in `Project.swift` is present in `entRel`!
            if !assertedCaps.isEmpty {
                let expected = Capability.mergeEntitlements(assertedCaps)
                for (key, expVal) in expected.sorted(by: { $0.key < $1.key }) {
                    guard let actualVal = parsed[key] else {
                        diags.append(Diagnostic(
                            code: "entitlement-drift",
                            target: target.name,
                            message: "Entitlements file '\(entRel)' is missing asserted key '\(key)'."
                        ))
                        continue
                    }
                    if case let (.array(expArr), .array(actArr)) = (expVal, actualVal) {
                        for item in expArr where !actArr.contains(item) {
                            diags.append(Diagnostic(
                                code: "entitlement-drift",
                                target: target.name,
                                message: "Entitlements file '\(entRel)' key '\(key)' does not contain asserted value \(item)."
                            ))
                        }
                    } else if expVal != actualVal {
                        diags.append(Diagnostic(
                            code: "entitlement-drift",
                            target: target.name,
                            message: "Entitlements file '\(entRel)' key '\(key)' has \(actualVal), expected \(expVal)."
                        ))
                    }
                }
            }
        }

        // Check `$(APNS_ENVIRONMENT)` in entitlements has Debug & Release build settings!
        if let dict = effectiveDict,
           case let .string(aps)? = dict["aps-environment"],
           aps.contains("APNS_ENVIRONMENT") {
            for cfg in [BuildConfig.debug, BuildConfig.release] {
                if resolvedSettings.byConfig[cfg]?["APNS_ENVIRONMENT"] == nil {
                    diags.append(Diagnostic(
                        code: "missing-apns-environment",
                        target: target.name,
                        message: "Entitlements reference '$(APNS_ENVIRONMENT)', but build setting 'APNS_ENVIRONMENT' is missing in \(cfg.name).",
                        hint: "Add `.pushNotifications` to Capabilities or set `APNS_ENVIRONMENT` in Debug and Release."
                    ))
                }
            }
        }
    }

    private static func detectCycles(targets: [String: TargetSpec], into diags: inout [Diagnostic]) {
        enum VisitState { case visiting, visited }
        var state: [String: VisitState] = [:]

        func dfs(_ name: String, stack: [String]) {
            state[name] = .visiting
            for dep in (targets[name]?.targetDependencies ?? []).sorted() where targets[dep] != nil {
                if state[dep] == .visiting {
                    let cycle = (stack + [dep]).joined(separator: " -> ")
                    diags.append(Diagnostic(
                        code: "dependency-cycle",
                        target: name,
                        message: "Target dependency cycle detected: \(cycle)"
                    ))
                } else if state[dep] == nil {
                    dfs(dep, stack: stack + [dep])
                }
            }
            state[name] = .visited
        }

        for name in targets.keys.sorted() where state[name] == nil {
            dfs(name, stack: [name])
        }
    }

    private static func transitiveTargets(from start: String, targets: [String: TargetSpec]) -> Set<String> {
        var visited: Set<String> = []
        var stack: [String] = [start]
        while let curr = stack.popLast() {
            guard visited.insert(curr).inserted else { continue }
            for dep in targets[curr]?.targetDependencies ?? [] {
                stack.append(dep)
            }
        }
        return visited
    }
}
