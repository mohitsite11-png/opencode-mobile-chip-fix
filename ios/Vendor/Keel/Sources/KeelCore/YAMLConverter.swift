import Foundation
import Keel

public struct YAMLMapEntry: Sendable, Equatable {
    public var key: String
    public var value: YAMLNode

    public init(_ key: String, _ value: YAMLNode) {
        self.key = key
        self.value = value
    }
}

public enum YAMLNode: Sendable, Equatable {
    case scalar(String)
    case map([YAMLMapEntry])
    case seq([YAMLNode])

    public subscript(_ key: String) -> YAMLNode? {
        guard case let .map(pairs) = self else { return nil }
        return pairs.first(where: { $0.key == key })?.value
    }

    public var stringValue: String? {
        guard case let .scalar(s) = self else { return nil }
        return s
    }

    public var boolValue: Bool? {
        guard let s = stringValue?.lowercased() else { return nil }
        if ["true", "yes"].contains(s) { return true }
        if ["false", "no"].contains(s) { return false }
        return nil
    }

    public var arrayValue: [YAMLNode]? {
        guard case let .seq(items) = self else { return nil }
        return items
    }

    public var mapPairs: [(String, YAMLNode)]? {
        guard case let .map(pairs) = self else { return nil }
        return pairs.map { ($0.key, $0.value) }
    }
}

/// Zero-dependency indentation-based YAML parser + `project.yml` -> idiomatic `Project.swift` compiler.
///
/// Supports every XcodeGen construct used across Kit's repositories: nested maps, object sequences,
/// multiline `|`/`|-` shell scripts, conditional `include` overlays (`enable: ${HOT_RELOAD}`),
/// inline `info.properties`, SwiftPM `traits`, `sdk` frameworks, and `xcodecloud/manifest.json`.
public enum YAMLConverter {
    public struct MigrationResult: Sendable {
        public var swiftSource: String
        public var liftedLockfileFrom: String?
        public var preservedXcodeCloudManifest: Bool
    }

    public static func migrate(
        projectYMLURL: URL,
        preserveTargetIDsFromPBXProj: Bool = false
    ) throws -> MigrationResult {
        let rootDir = projectYMLURL.deletingLastPathComponent()
        let rawYAML = try String(contentsOf: projectYMLURL, encoding: .utf8)
        let doc = try parseYAML(rawYAML)

        let projectName = doc["name"]?.stringValue ?? rootDir.lastPathComponent
        let bundlePrefix = doc["options"]?["bundleIdPrefix"]?.stringValue ?? "com.example"

        // Platform
        let defaultPlatform: (code: String, isMac: Bool)
        if let iosVer = doc["options"]?["deploymentTarget"]?["iOS"]?.stringValue {
            defaultPlatform = (".iOS(\(swiftStr(iosVer)))", false)
        } else if let macVer = doc["options"]?["deploymentTarget"]?["macOS"]?.stringValue {
            defaultPlatform = (".macOS(\(swiftStr(macVer)))", true)
        } else {
            defaultPlatform = (".iOS(\"26.0\")", false)
        }

        let fileGroups = doc["fileGroups"]?.arrayValue?.compactMap(\.stringValue) ?? []

        // Parse conditional includes (`enable: ${HOT_RELOAD}`)
        struct OverlaySpec {
            var envVar: String
            var identifier: String
            var node: YAMLNode
        }
        var overlays: [OverlaySpec] = []
        if let includes = doc["include"]?.arrayValue {
            for inc in includes {
                if let s = inc.stringValue {
                    let incURL = rootDir.appendingPathComponent(s)
                    if let text = try? String(contentsOf: incURL, encoding: .utf8),
                       let parsed = try? parseYAML(text) {
                        overlays.append(OverlaySpec(envVar: "", identifier: "overlay", node: parsed))
                    }
                } else if let path = inc["path"]?.stringValue {
                    let enableRaw = inc["enable"]?.stringValue ?? ""
                    let envVar = extractEnvVar(enableRaw) ?? "OVERLAY"
                    let incURL = rootDir.appendingPathComponent(path)
                    if let text = try? String(contentsOf: incURL, encoding: .utf8),
                       let parsed = try? parseYAML(text) {
                        overlays.append(OverlaySpec(
                            envVar: envVar,
                            identifier: camelIdent(envVar),
                            node: parsed
                        ))
                    }
                }
            }
        }

        // Preserve `xcshareddata/xcodecloud/manifest.json` if present inside existing `.xcodeproj`
        let fm = FileManager.default
        let existingXcodeproj = rootDir.appendingPathComponent("\(projectName).xcodeproj", isDirectory: true)
        let cloudManifestURL = existingXcodeproj.appendingPathComponent("xcshareddata/xcodecloud/manifest.json")
        var cloudManifestExpr: String? = nil
        var preservedCloud = false
        if let cloudData = try? Data(contentsOf: cloudManifestURL),
           let rawObj = try? JSONSerialization.jsonObject(with: cloudData) as? [String: Any],
           let cid = rawObj["id"] as? String,
           let ctargets = rawObj["targets"] as? [[String: Any]] {
            let tLines = ctargets.compactMap { entry -> String? in
                guard let tid = entry["id"] as? String, let tname = entry["name"] as? String else { return nil }
                return "        .init(id: \(swiftStr(tid)), name: \(swiftStr(tname)))"
            }.joined(separator: ",\n")
            cloudManifestExpr = """
            XcodeCloudManifest(
                id: \(swiftStr(cid)),
                targets: [
            \(tLines),
                ]
            )
            """
            preservedCloud = true
        }

        // Optional legacy target ID preservation
        var pinnedTargetIDs: [String: String] = [:]
        if preserveTargetIDsFromPBXProj,
           let pbx = try? String(contentsOf: existingXcodeproj.appendingPathComponent("project.pbxproj"), encoding: .utf8) {
            let rx = try NSRegularExpression(pattern: #"\n\t\t([0-9A-F]{24}) /\* ([^*]+?) \*/ = \{\n\t\t\tisa = PBXNativeTarget;"#)
            let ns = pbx as NSString
            for m in rx.matches(in: pbx, range: NSRange(location: 0, length: ns.length)) {
                let id = ns.substring(with: m.range(at: 1))
                let name = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces)
                pinnedTargetIDs[name] = id
            }
        }

        let lockInsideProj = existingXcodeproj.appendingPathComponent("project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
        let liftedLockFrom = fm.fileExists(atPath: lockInsideProj.path) ? lockInsideProj.path : nil

        // Emit idiomatic `Project.swift`
        var out: [String] = ["import Keel", ""]

        for ov in overlays where !ov.envVar.isEmpty {
            out.append("let \(ov.identifier) = Env.flag(\(swiftStr(ov.envVar)))")
        }
        if overlays.contains(where: { !$0.envVar.isEmpty }) {
            out.append("")
        }

        // Emit packages
        var packageVarByKey: [String: String] = [:]
        if let pkgPairs = doc["packages"]?.mapPairs, !pkgPairs.isEmpty {
            out.append("// MARK: - Packages")
            out.append("")
            for (pkgKey, pkgNode) in pkgPairs {
                let vName = packageVarName(pkgKey)
                packageVarByKey[pkgKey] = vName
                out.append(renderPackageDecl(varName: vName, pkgKey: pkgKey, node: pkgNode))
            }
            out.append("")
        }
        for ov in overlays {
            if let ovPkgs = ov.node["packages"]?.mapPairs {
                for (pkgKey, pkgNode) in ovPkgs where packageVarByKey[pkgKey] == nil {
                    let vName = packageVarName(pkgKey)
                    packageVarByKey[pkgKey] = vName
                    out.append(renderPackageDecl(varName: vName, pkgKey: pkgKey, node: pkgNode))
                }
            }
        }

        // Order targets topologically: extensions & frameworks first, apps second, unit/UI tests third!
        let targetPairs = doc["targets"]?.mapPairs ?? []
        let extensionsAndFrameworks = targetPairs.filter {
            let t = $0.1["type"]?.stringValue ?? ""
            return t == "app-extension" || t == "framework"
        }
        let apps = targetPairs.filter { ($0.1["type"]?.stringValue ?? "") == "application" }
        let tests = targetPairs.filter {
            let t = $0.1["type"]?.stringValue ?? ""
            return t.contains("test")
        }
        let others = targetPairs.filter { pair in
            !extensionsAndFrameworks.contains(where: { $0.0 == pair.0 })
                && !apps.contains(where: { $0.0 == pair.0 })
                && !tests.contains(where: { $0.0 == pair.0 })
        }

        // Notice unitTests referenced by an App's `scheme.testTargets`: if an App's scheme references a UnitTest,
        // emit the App first, then UnitTests, and wire `scheme` cleanly, OR construct `AppSchemeSpec` cleanly!
        // In Swift, `UnitTests("OpenCodeTests", testing: app)` needs `app` in scope, while `app`'s default scheme
        // can either be set on `app.spec.defaultScheme` or declared after `unitTests`!
        // Making `var app = App(...)` and `app.spec.defaultScheme = ...` (or passing `Scheme` in `Project(schemes:)`)
        // breaks any declaration cycle cleanly! Let's check: if `app` has a `scheme:` with `testTargets`, we can
        // simply emit `Scheme(appName, build: [app], launch: app, unitTests: [...], testPlans: [...])` in `schemes:`!
        // `SchemeEmitter` already checks `if customNames.contains(target.name) { continue }` and emits the exact same
        // `<AppName>.xcscheme`! Zero forward-reference issue!

        var targetVarByName: [String: (varName: String, role: String)] = [:]
        for (tName, tNode) in extensionsAndFrameworks + apps + tests + others {
            targetVarByName[tName] = (targetVarName(tName), tNode["type"]?.stringValue ?? "application")
        }

        out.append("// MARK: - Targets")
        out.append("")

        var deferredAppSchemes: [String] = []

        for (tName, tNode) in extensionsAndFrameworks + apps + tests + others {
            let info = targetVarByName[tName]!
            // Check if any overlay touches this target
            let matchingOverlays = overlays.compactMap { ov -> (OverlaySpec, YAMLNode)? in
                guard let ovT = ov.node["targets"]?[tName] else { return nil }
                return (ov, ovT)
            }
            let rendered = renderTargetDecl(
                targetName: tName,
                varName: info.varName,
                node: tNode,
                defaultPlatformCode: defaultPlatform.code,
                bundlePrefix: bundlePrefix,
                packageVarByKey: packageVarByKey,
                targetVarByName: targetVarByName,
                overlays: matchingOverlays,
                deferredAppSchemes: &deferredAppSchemes
            )
            out.append(rendered)
            out.append("")
        }

        // Schemes
        var schemeVars: [String] = deferredAppSchemes
        if let schemePairs = doc["schemes"]?.mapPairs {
            for (sName, sNode) in schemePairs {
                let sv = "\(camelIdent(sName))Scheme"
                out.append(renderSchemeDecl(varName: sv, schemeName: sName, node: sNode, targetVarByName: targetVarByName))
                out.append("")
                schemeVars.append(sv)
            }
        }

        // Emit `Project(...)`
        let orderedTargetVars = targetPairs.compactMap { targetVarByName[$0.0]?.varName }
        var projArgs: [String] = [
            "    \(swiftStr(projectName))",
            "    bundleIDPrefix: \(swiftStr(bundlePrefix))",
            "    defaultPlatform: \(defaultPlatform.code)",
        ]
        if !fileGroups.isEmpty {
            let fg = fileGroups.map(swiftStr).joined(separator: ", ")
            projArgs.append("    fileGroups: [\(fg)]")
        }
        projArgs.append("    targets: [\(orderedTargetVars.joined(separator: ", "))]")
        if !schemeVars.isEmpty {
            projArgs.append("    schemes: [\n" + schemeVars.map { "        \($0)," }.joined(separator: "\n") + "\n    ]")
        }
        if let cloudManifestExpr {
            let indented = cloudManifestExpr
                .split(separator: "\n", omittingEmptySubsequences: false)
                .enumerated()
                .map { idx, line in idx == 0 ? String(line) : "    \(line)" }
                .joined(separator: "\n")
            projArgs.append("    xcodeCloud: \(indented)")
        }
        if !pinnedTargetIDs.isEmpty {
            let entries = pinnedTargetIDs.keys.sorted().map { k in
                "        \(swiftStr(k)): \(swiftStr(pinnedTargetIDs[k]!)),"
            }.joined(separator: "\n")
            projArgs.append("    pinnedTargetIDs: [\n\(entries)\n    ]")
        }

        out.append("keelExport(")
        out.append("    Project(")
        out.append(projArgs.map { "    \($0)" }.joined(separator: ",\n"))
        out.append("    )")
        out.append(")")

        return MigrationResult(
            swiftSource: out.joined(separator: "\n") + "\n",
            liftedLockfileFrom: liftedLockFrom,
            preservedXcodeCloudManifest: preservedCloud
        )
    }

    // MARK: - Swift Code Emitters

    private static func renderPackageDecl(varName: String, pkgKey: String, node: YAMLNode) -> String {
        let traits = node["traits"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let traitsArg = traits.isEmpty ? "" : ", traits: [\(traits.map(swiftStr).joined(separator: ", "))]"

        if let localPath = node["path"]?.stringValue {
            return "let \(varName) = PackageRef(\(swiftStr(pkgKey)), path: \(swiftStr(localPath))\(traitsArg))"
        }
        let url = node["url"]?.stringValue ?? ""
        let reqCode: String
        if let exact = node["exactVersion"]?.stringValue {
            reqCode = ".exact(\(swiftStr(exact)))"
        } else if let from = node["from"]?.stringValue {
            reqCode = ".upToNextMajor(from: \(swiftStr(from)))"
        } else if let minor = node["minorVersion"]?.stringValue {
            reqCode = ".upToNextMinor(from: \(swiftStr(minor)))"
        } else if let branch = node["branch"]?.stringValue {
            reqCode = ".branch(\(swiftStr(branch)))"
        } else if let rev = node["revision"]?.stringValue {
            reqCode = ".revision(\(swiftStr(rev)))"
        } else {
            reqCode = ".upToNextMajor(from: \"1.0.0\")"
        }
        return "let \(varName) = PackageRef(\(swiftStr(pkgKey)), url: \(swiftStr(url)), \(reqCode)\(traitsArg))"
    }

    private static func renderTargetDecl(
        targetName: String,
        varName: String,
        node: YAMLNode,
        defaultPlatformCode: String,
        bundlePrefix: String,
        packageVarByKey: [String: String],
        targetVarByName: [String: (varName: String, role: String)],
        overlays: [( envSpec: Any, node: YAMLNode )],
        deferredAppSchemes: inout [String]
    ) -> String {
        // Unpack typed overlay tuples cleanly
        let typeStr = node["type"]?.stringValue ?? "application"
        let baseSettings = node["settings"]?["base"]?.mapPairs ?? []
        let debugSettings = node["settings"]?["configs"]?["Debug"]?.mapPairs ?? []
        let releaseSettings = node["settings"]?["configs"]?["Release"]?.mapPairs ?? []

        let baseDict = Dictionary(uniqueKeysWithValues: baseSettings)
        let bundleID = baseDict["PRODUCT_BUNDLE_IDENTIFIER"]?.stringValue

        // Platform & device family
        let platStr = node["platform"]?.stringValue
        let deviceFam = baseDict["TARGETED_DEVICE_FAMILY"]?.stringValue
        let platformExpr: String
        if platStr == "macOS" {
            let ver = baseDict["MACOSX_DEPLOYMENT_TARGET"]?.stringValue ?? "15.0"
            platformExpr = ".macOS(\(swiftStr(ver)))"
        } else if let deviceFam, deviceFam == "1" {
            let ver = baseDict["IPHONEOS_DEPLOYMENT_TARGET"]?.stringValue ?? extractVersion(defaultPlatformCode)
            platformExpr = ".iOS(\(swiftStr(ver)), devices: .iPhone)"
        } else if let deviceFam, deviceFam == "2" {
            let ver = baseDict["IPHONEOS_DEPLOYMENT_TARGET"]?.stringValue ?? extractVersion(defaultPlatformCode)
            platformExpr = ".iOS(\(swiftStr(ver)), devices: .iPad)"
        } else {
            platformExpr = defaultPlatformCode
        }

        // Info.plist & Entitlements
        let infoPlistExpr: String?
        if let inlineProps = node["info"]?["properties"] {
            let inlinePath = node["info"]?["path"]?.stringValue
            _ = inlinePath
            infoPlistExpr = ".generated(\(renderPlistValueLiteral(inlineProps, indent: "        ")))"
        } else if let plistFile = baseDict["INFOPLIST_FILE"]?.stringValue {
            infoPlistExpr = ".file(\(swiftStr(plistFile)))"
        } else if baseDict["GENERATE_INFOPLIST_FILE"]?.boolValue == true {
            infoPlistExpr = ".synthesized"
        } else {
            infoPlistExpr = nil
        }

        let entitlementsExpr: String? = baseDict["CODE_SIGN_ENTITLEMENTS"]?.stringValue.map {
            ".file(\(swiftStr($0)))"
        }

        // Sources & SharedSources
        var primaryQueries: [String] = []
        var sharedFiles: [String] = []
        if let srcItems = node["sources"]?.arrayValue {
            for item in srcItems {
                if let str = item.stringValue {
                    if str == targetName {
                        primaryQueries.append(".folder(\(swiftStr(str)))")
                    } else if typeStr == "app-extension" || typeStr.contains("test") {
                        sharedFiles.append(str)
                    } else {
                        primaryQueries.append(".file(\(swiftStr(str)))")
                    }
                } else if let path = item["path"]?.stringValue {
                    let optional = item["optional"]?.boolValue ?? false
                    let phase = item["buildPhase"]?.stringValue
                    let excludes = item["excludes"]?.arrayValue?.compactMap(\.stringValue) ?? ["**/AGENTS.md"]
                    if optional && path.hasSuffix(".swift") {
                        primaryQueries.append(".generated(\(swiftStr(path)))")
                    } else if phase == "resources" {
                        // Skip redundant `<Target>/PrivacyInfo.xcprivacy` when `.folder(<Target>)` is already present!
                        if path == "\(targetName)/PrivacyInfo.xcprivacy" && srcItems.contains(where: { $0["path"]?.stringValue == targetName || $0.stringValue == targetName }) {
                            continue
                        }
                        primaryQueries.append(".resources(\(swiftStr(path)))")
                    } else {
                        let exCode = excludes == ["**/AGENTS.md"]
                            ? ""
                            : ", excludes: [\(excludes.map(swiftStr).joined(separator: ", "))]"
                        primaryQueries.append(".folder(\(swiftStr(path))\(exCode))")
                    }
                }
            }
        }

        // Dependencies (packages, sdk frameworks, embedded extensions, host app)
        var pkgExprs: [String] = []
        var sdkExprs: [String] = []
        var embeddedExtVars: [String] = []
        var depFrameworkVars: [String] = []
        var hostAppVar: String? = nil

        if let deps = node["dependencies"]?.arrayValue {
            for dep in deps {
                if let pkgKey = dep["package"]?.stringValue, let pVar = packageVarByKey[pkgKey] {
                    let prod = dep["product"]?.stringValue ?? pkgKey
                    let link = dep["link"]?.boolValue ?? true
                    let prodArg = prod == pkgKey ? "" : swiftStr(prod)
                    if !link {
                        let firstArg = prodArg.isEmpty ? "" : "\(prodArg), "
                        pkgExprs.append("\(pVar).product(\(firstArg)link: false)")
                    } else {
                        pkgExprs.append("\(pVar).product(\(prodArg))")
                    }
                } else if let sdkName = dep["sdk"]?.stringValue {
                    let weak = dep["weak"]?.boolValue ?? false
                    let clean = sdkName.replacingOccurrences(of: ".framework", with: "")
                    sdkExprs.append(weak ? "SDKFramework(\(swiftStr(clean)), weak: true)" : "SDKFramework(\(swiftStr(clean)))")
                } else if let depTarget = dep["target"]?.stringValue, let tInfo = targetVarByName[depTarget] {
                    if dep["embed"]?.boolValue == true || tInfo.role == "app-extension" {
                        embeddedExtVars.append(tInfo.varName)
                    } else if tInfo.role == "application" {
                        hostAppVar = tInfo.varName
                    } else if tInfo.role == "framework" {
                        depFrameworkVars.append(tInfo.varName)
                    }
                }
            }
        }

        // Remaining explicit build settings (excluding keys already lifted to first-class target parameters!)
        let handledKeys: Set<String> = [
            "PRODUCT_BUNDLE_IDENTIFIER",
            "GENERATE_INFOPLIST_FILE",
            "INFOPLIST_FILE",
            "CODE_SIGN_ENTITLEMENTS",
            "SKIP_INSTALL",
            "TEST_TARGET_NAME",
            "TEST_HOST",
            "BUNDLE_LOADER",
            "TARGETED_DEVICE_FAMILY",
            "SDKROOT",
            "IPHONEOS_DEPLOYMENT_TARGET",
            "MACOSX_DEPLOYMENT_TARGET",
        ]

        let settingsChain = buildSettingsExpressions(
            base: baseSettings.filter { !handledKeys.contains($0.0) },
            debug: debugSettings,
            release: releaseSettings
        )

        let preScripts = renderScripts(node["preBuildScripts"])
        let postScripts = renderScripts(node["postBuildScripts"])

        // Check target-attached `scheme:`
        if let tScheme = node["scheme"] {
            let testNames = tScheme["testTargets"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let unitVars = testNames.compactMap { n -> String? in
                guard let info = targetVarByName[n], info.role.contains("unit") else { return nil }
                return info.varName
            }
            let uiVars = testNames.compactMap { n -> String? in
                guard let info = targetVarByName[n], info.role.contains("ui") else { return nil }
                return info.varName
            }
            let plans = renderTestPlanRefs(tScheme["testPlans"])
            var sArgs: [String] = [
                swiftStr(targetName),
                "build: [\(varName)]",
                "launch: \(varName)",
            ]
            if !unitVars.isEmpty { sArgs.append("unitTests: [\(unitVars.joined(separator: ", "))]") }
            if !uiVars.isEmpty { sArgs.append("uiTests: [\(uiVars.joined(separator: ", "))]") }
            if !plans.isEmpty { sArgs.append("testPlans: [\(plans.joined(separator: ", "))]") }
            deferredAppSchemes.append("Scheme(\(sArgs.joined(separator: ", ")))")
        }

        // Assemble constructor call
        var lines: [String] = []
        let hasOverlays = !overlays.isEmpty
        let keyword = hasOverlays ? "var" : "let"

        switch typeStr {
        case "application":
            lines.append("\(keyword) \(varName) = AppTarget(")
            var args: [String] = [
                "    \(swiftStr(targetName))",
                "    platform: \(platformExpr)",
                "    bundleID: \(swiftStr(bundleID ?? "\(bundlePrefix).\(targetName)"))",
            ]
            if primaryQueries != [".folder(\(swiftStr(targetName)))"] && !primaryQueries.isEmpty {
                args.append("    sources: [\n" + primaryQueries.map { "        \($0)," }.joined(separator: "\n") + "\n    ]")
            }
            if !pkgExprs.isEmpty {
                args.append("    packages: [\n" + pkgExprs.map { "        \($0)," }.joined(separator: "\n") + "\n    ]")
            }
            if !sdkExprs.isEmpty {
                args.append("    sdkFrameworks: [\(sdkExprs.joined(separator: ", "))]")
            }
            if !embeddedExtVars.isEmpty {
                args.append("    embed: [\(embeddedExtVars.joined(separator: ", "))]")
            }
            if !depFrameworkVars.isEmpty {
                args.append("    dependencies: [\(depFrameworkVars.joined(separator: ", "))]")
            }
            if let infoPlistExpr, infoPlistExpr != ".file(\(swiftStr("\(targetName)/Info.plist")))" {
                args.append("    infoPlist: \(infoPlistExpr)")
            }
            if let entitlementsExpr {
                args.append("    entitlements: \(entitlementsExpr)")
            }
            if !settingsChain.isEmpty {
                args.append("    settings: \(settingsChain.joined(separator: "\n        <> "))")
            }
            if !preScripts.isEmpty {
                args.append("    preBuildScripts: [\n" + preScripts.joined(separator: ",\n") + "\n    ]")
            }
            if !postScripts.isEmpty {
                args.append("    postBuildScripts: [\n" + postScripts.joined(separator: ",\n") + "\n    ]")
            }
            lines.append(args.joined(separator: ",\n"))
            lines.append(")")

        case "app-extension":
            lines.append("\(keyword) \(varName) = ExtensionTarget(")
            var args: [String] = [
                "    \(swiftStr(targetName))",
                "    platform: \(platformExpr)",
                "    bundleID: \(swiftStr(bundleID ?? "\(bundlePrefix).\(targetName)"))",
            ]
            if primaryQueries != [".folder(\(swiftStr(targetName)))"] && !primaryQueries.isEmpty {
                args.append("    sources: [\n" + primaryQueries.map { "        \($0)," }.joined(separator: "\n") + "\n    ]")
            }
            if !sharedFiles.isEmpty {
                args.append("    sharedSources: [\n" + sharedFiles.map { "        \(swiftStr($0))," }.joined(separator: "\n") + "\n    ]")
            }
            if !pkgExprs.isEmpty {
                args.append("    packages: [\(pkgExprs.joined(separator: ", "))]")
            }
            if !sdkExprs.isEmpty {
                args.append("    sdkFrameworks: [\(sdkExprs.joined(separator: ", "))]")
            }
            if let infoPlistExpr, infoPlistExpr != ".file(\(swiftStr("\(targetName)/Info.plist")))" {
                args.append("    infoPlist: \(infoPlistExpr)")
            }
            if let entitlementsExpr {
                args.append("    entitlements: \(entitlementsExpr)")
            }
            if !settingsChain.isEmpty {
                args.append("    settings: \(settingsChain.joined(separator: "\n        <> "))")
            }
            lines.append(args.joined(separator: ",\n"))
            lines.append(")")

        case "bundle.unit-test":
            lines.append("\(keyword) \(varName) = UnitTestTarget(")
            var args: [String] = [
                "    \(swiftStr(targetName))",
                "    testing: \(hostAppVar ?? "app")",
            ]
            if let bundleID {
                args.append("    bundleID: \(swiftStr(bundleID))")
            }
            if primaryQueries != [".folder(\(swiftStr(targetName)))"] && !primaryQueries.isEmpty {
                args.append("    sources: [\(primaryQueries.joined(separator: ", "))]")
            }
            if !sharedFiles.isEmpty {
                args.append("    sharedSources: [\n" + sharedFiles.map { "        \(swiftStr($0))," }.joined(separator: "\n") + "\n    ]")
            }
            if !settingsChain.isEmpty {
                args.append("    settings: \(settingsChain.joined(separator: "\n        <> "))")
            }
            lines.append(args.joined(separator: ",\n"))
            lines.append(")")

        case "bundle.ui-testing":
            lines.append("\(keyword) \(varName) = UITestTarget(")
            var args: [String] = [
                "    \(swiftStr(targetName))",
                "    testing: \(hostAppVar ?? "app")",
            ]
            if let bundleID {
                args.append("    bundleID: \(swiftStr(bundleID))")
            }
            if primaryQueries != [".folder(\(swiftStr(targetName)))"] && !primaryQueries.isEmpty {
                args.append("    sources: [\(primaryQueries.joined(separator: ", "))]")
            }
            if !sharedFiles.isEmpty {
                args.append("    sharedSources: [\n" + sharedFiles.map { "        \(swiftStr($0))," }.joined(separator: "\n") + "\n    ]")
            }
            if !settingsChain.isEmpty {
                args.append("    settings: \(settingsChain.joined(separator: "\n        <> "))")
            }
            lines.append(args.joined(separator: ",\n"))
            lines.append(")")

        default:
            lines.append("\(keyword) \(varName) = FrameworkTarget(")
            lines.append("    \(swiftStr(targetName)),")
            lines.append("    platform: \(platformExpr),")
            lines.append("    bundleID: \(swiftStr(bundleID ?? "\(bundlePrefix).\(targetName)"))")
            lines.append(")")
        }

        // Emit conditional overlay mutations monoidally!
        for (rawOv, ovNode) in overlays {
            // Re-extract identifier via reflection-free helper
            let mirror = Mirror(reflecting: rawOv)
            let ident = mirror.children.first(where: { $0.label == "identifier" })?.value as? String ?? "overlay"
            let envVar = mirror.children.first(where: { $0.label == "envVar" })?.value as? String ?? ""
            var ovBody: [String] = []
            if let ovDeps = ovNode["dependencies"]?.arrayValue {
                for dep in ovDeps {
                    if let pkgKey = dep["package"]?.stringValue, let pVar = packageVarByKey[pkgKey] {
                        let prod = dep["product"]?.stringValue ?? pkgKey
                        let link = dep["link"]?.boolValue ?? true
                        let expr = link
                            ? "\(pVar).product(\(swiftStr(prod)))"
                            : "\(pVar).product(\(swiftStr(prod)), link: false)"
                        ovBody.append("    \(varName).spec.packages.append(\(expr))")
                    }
                }
            }
            let ovBase = ovNode["settings"]?["base"]?.mapPairs ?? []
            let ovDebug = ovNode["settings"]?["configs"]?["Debug"]?.mapPairs ?? []
            let ovRelease = ovNode["settings"]?["configs"]?["Release"]?.mapPairs ?? []
            let ovSettings = buildSettingsExpressions(base: ovBase, debug: ovDebug, release: ovRelease, isOverlay: true)
            if !ovSettings.isEmpty {
                ovBody.append("    \(varName).spec.settings = \(varName).spec.settings <> " + ovSettings.joined(separator: " <> "))
            }
            if !ovBody.isEmpty {
                if envVar.isEmpty {
                    lines.append(contentsOf: ovBody.map { String($0.dropFirst(4)) })
                } else {
                    lines.append("if \(ident) {")
                    lines.append(contentsOf: ovBody)
                    lines.append("}")
                }
            }
        }

        return lines.joined(separator: "\n")
    }

    private static func renderSchemeDecl(
        varName: String,
        schemeName: String,
        node: YAMLNode,
        targetVarByName: [String: (varName: String, role: String)]
    ) -> String {
        let buildNames = node["build"]?["targets"]?.mapPairs?.map(\.0) ?? []
        let buildVars = buildNames.compactMap { targetVarByName[$0]?.varName }
        let testNames = node["test"]?["targets"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let unitVars = testNames.compactMap { n -> String? in
            guard let info = targetVarByName[n], info.role.contains("unit") else { return nil }
            return info.varName
        }
        let uiVars = testNames.compactMap { n -> String? in
            guard let info = targetVarByName[n], info.role.contains("ui") else { return nil }
            return info.varName
        }
        let parallel = node["test"]?["parallelizable"]?.boolValue ?? false
        let plans = renderTestPlanRefs(node["test"]?["testPlans"])

        var args: [String] = [
            "    \(swiftStr(schemeName))",
            "    build: [\(buildVars.joined(separator: ", "))]",
        ]
        if !unitVars.isEmpty { args.append("    unitTests: [\(unitVars.joined(separator: ", "))]") }
        if !uiVars.isEmpty { args.append("    uiTests: [\(uiVars.joined(separator: ", "))]") }
        if parallel { args.append("    parallelizable: true") }
        if !plans.isEmpty {
            args.append("    testPlans: [\n" + plans.map { "        \($0)," }.joined(separator: "\n") + "\n    ]")
        }
        return "let \(varName) = Scheme(\n\(args.joined(separator: ",\n"))\n)"
    }

    private static func renderTestPlanRefs(_ node: YAMLNode?) -> [String] {
        guard let items = node?.arrayValue else { return [] }
        return items.compactMap { item -> String? in
            if let s = item.stringValue {
                return ".init(\(swiftStr(s)))"
            }
            guard let path = item["path"]?.stringValue else { return nil }
            let isDef = item["defaultPlan"]?.boolValue ?? false
            return isDef ? ".init(\(swiftStr(path)), default: true)" : ".init(\(swiftStr(path)))"
        }
    }

    private static func renderScripts(_ node: YAMLNode?) -> [String] {
        guard let items = node?.arrayValue else { return [] }
        return items.compactMap { item -> String? in
            let name = item["name"]?.stringValue ?? "Run Script"
            let shell = item["shell"]?.stringValue ?? "/bin/sh"
            let based = item["basedOnDependencyAnalysis"]?.boolValue ?? false
            let outputs = item["outputFiles"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let script = item["script"]?.stringValue ?? ""
            var args: [String] = ["        \(swiftStr(name))"]
            if shell != "/bin/sh" { args.append("        shell: \(swiftStr(shell))") }
            if based { args.append("        basedOnDependencyAnalysis: true") }
            if !outputs.isEmpty {
                args.append("        outputs: [\n" + outputs.map { "            \(swiftStr($0))," }.joined(separator: "\n") + "\n        ]")
            }
            args.append("        script: \(swiftMultilineOrSingle(script, indent: "        "))")
            return "        BuildScript(\n\(args.joined(separator: ",\n"))\n        )"
        }
    }

    private static func buildSettingsExpressions(
        base: [(String, YAMLNode)],
        debug: [(String, YAMLNode)],
        release: [(String, YAMLNode)],
        isOverlay: Bool = false
    ) -> [String] {
        var exprs: [String] = []
        let baseMap = Dictionary(uniqueKeysWithValues: base)
        var consumedBase: Set<String> = []

        if !isOverlay,
           let team = baseMap["DEVELOPMENT_TEAM"]?.stringValue {
            consumedBase.insert("DEVELOPMENT_TEAM")
            let style = baseMap["CODE_SIGN_STYLE"]?.stringValue
            if style != nil { consumedBase.insert("CODE_SIGN_STYLE") }
            let styleArg = style == "Manual" ? ", style: .manual" : ""
            exprs.append(".signing(team: \(swiftStr(team))\(styleArg))")
        }

        if !isOverlay,
           let mv = baseMap["MARKETING_VERSION"]?.stringValue,
           let bv = baseMap["CURRENT_PROJECT_VERSION"]?.stringValue {
            consumedBase.insert("MARKETING_VERSION")
            consumedBase.insert("CURRENT_PROJECT_VERSION")
            if let bi = Int(bv) {
                exprs.append(".version(marketing: \(swiftStr(mv)), build: \(bi))")
            } else {
                exprs.append(".version(marketing: \(swiftStr(mv)), build: \(swiftStr(bv)))")
            }
        }

        if !isOverlay,
           let sv = baseMap["SWIFT_VERSION"]?.stringValue,
           sv == "6.0" || sv == "5.0" {
            consumedBase.insert("SWIFT_VERSION")
            let vCode = sv == "6.0" ? ".v6" : ".v5"
            var extra: [String] = []
            if let iso = baseMap["SWIFT_DEFAULT_ACTOR_ISOLATION"]?.stringValue, iso == "MainActor" {
                consumedBase.insert("SWIFT_DEFAULT_ACTOR_ISOLATION")
                extra.append("defaultIsolation: .mainActor")
            }
            if baseMap["SWIFT_APPROACHABLE_CONCURRENCY"]?.boolValue == true {
                consumedBase.insert("SWIFT_APPROACHABLE_CONCURRENCY")
                extra.append("approachableConcurrency: true")
            }
            if baseMap["SWIFT_ENABLE_OPAQUE_TYPE_ERASURE"]?.boolValue == true {
                consumedBase.insert("SWIFT_ENABLE_OPAQUE_TYPE_ERASURE")
                extra.append("opaqueTypeErasure: true")
            }
            let suffix = extra.isEmpty ? "" : ", \(extra.joined(separator: ", "))"
            exprs.append(".swift(\(vCode)\(suffix))")
        }

        if !isOverlay, let icon = baseMap["ASSETCATALOG_COMPILER_APPICON_NAME"]?.stringValue {
            consumedBase.insert("ASSETCATALOG_COMPILER_APPICON_NAME")
            exprs.append(".appIcon(\(swiftStr(icon)))")
        }

        if !isOverlay, let header = baseMap["SWIFT_OBJC_BRIDGING_HEADER"]?.stringValue {
            consumedBase.insert("SWIFT_OBJC_BRIDGING_HEADER")
            exprs.append(".bridgingHeader(\(swiftStr(header)))")
        }

        func appendRaw(_ pairs: [(String, YAMLNode)], scopeCode: String?) {
            for (k, v) in pairs {
                if scopeCode == nil && consumedBase.contains(k) { continue }
                let scopeArg = scopeCode.map { ", in: \($0)" } ?? ""
                let ovArg = (isOverlay && !SpaceSeparatedFlagKeys.contains(k) && !ArraySettingKeys.contains(k)) ? ", override: true" : ""
                if let b = v.boolValue {
                    exprs.append(".set(\(swiftStr(k)), \(b)\(scopeArg)\(ovArg))")
                } else if let arr = v.arrayValue?.compactMap(\.stringValue) {
                    exprs.append(".set(\(swiftStr(k)), [\(arr.map(swiftStr).joined(separator: ", "))]\(scopeArg)\(ovArg))")
                } else if let s = v.stringValue {
                    exprs.append(".set(\(swiftStr(k)), \(swiftStr(s))\(scopeArg)\(ovArg))")
                }
            }
        }

        appendRaw(base, scopeCode: nil)
        appendRaw(debug, scopeCode: ".debug")
        appendRaw(release, scopeCode: ".release")
        return exprs
    }

    private static func renderPlistValueLiteral(_ node: YAMLNode, indent: String) -> String {
        switch node {
        case let .scalar(s):
            if let b = node.boolValue { return b ? "true" : "false" }
            if let i = Int(s) { return String(i) }
            return swiftStr(s)
        case let .seq(items):
            if items.isEmpty { return "[]" }
            let inner = items.map { renderPlistValueLiteral($0, indent: indent + "    ") }.joined(separator: ", ")
            return "[\(inner)]"
        case let .map(pairs):
            if pairs.isEmpty { return "[:]" }
            let lines = pairs.map { entry in
                "\(indent)    \(swiftStr(entry.key)): \(renderPlistValueLiteral(entry.value, indent: indent + "    ")),"
            }.joined(separator: "\n")
            return "[\n\(lines)\n\(indent)]"
        }
    }

    // MARK: - Minimal Indentation-Aware YAML Parser

    private struct RawLine {
        var indent: Int
        var content: String // trimmed
        var rawText: String // original after newline strip
    }

    public static func parseYAML(_ text: String) throws -> YAMLNode {
        let rawLines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var idx = 0
        return parseBlock(lines: rawLines, index: &idx, minIndent: 0) ?? .map([])
    }

    private static func nextNonCommentLine(lines: [String], from start: Int) -> (lineIdx: Int, indent: Int, trimmed: String)? {
        var i = start
        while i < lines.count {
            let line = lines[i]
            let stripped = stripYAMLComment(line)
            let trimmed = stripped.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                let ind = line.prefix(while: { $0 == " " }).count
                return (i, ind, trimmed)
            }
            i += 1
        }
        return nil
    }

    private static func parseBlock(lines: [String], index: inout Int, minIndent: Int) -> YAMLNode? {
        guard let peek = nextNonCommentLine(lines: lines, from: index), peek.indent >= minIndent else {
            return nil
        }
        if peek.trimmed.hasPrefix("- ") || peek.trimmed == "-" {
            return parseSeq(lines: lines, index: &index, seqIndent: peek.indent)
        } else {
            return parseMap(lines: lines, index: &index, mapIndent: peek.indent)
        }
    }

    private static func parseSeq(lines: [String], index: inout Int, seqIndent: Int) -> YAMLNode {
        var items: [YAMLNode] = []
        while let peek = nextNonCommentLine(lines: lines, from: index), peek.indent == seqIndent {
            guard peek.trimmed == "-" || peek.trimmed.hasPrefix("- ") else { break }
            index = peek.lineIdx + 1
            let afterDash = peek.trimmed == "-" ? "" : String(peek.trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            if afterDash.isEmpty {
                if let nested = parseBlock(lines: lines, index: &index, minIndent: seqIndent + 1) {
                    items.append(nested)
                }
            } else if let (k, vRest) = splitKeyValue(afterDash) {
                // Inline map starting on `- key: value` line!
                var pairs: [YAMLMapEntry] = []
                let valNode = resolveValuePart(vRest: vRest, lines: lines, index: &index, parentIndent: seqIndent + 2)
                pairs.append(YAMLMapEntry(unquoteYAML(k), valNode))
                if let more = nextNonCommentLine(lines: lines, from: index), more.indent > seqIndent {
                    if case let .map(extra)? = parseMap(lines: lines, index: &index, mapIndent: more.indent) as YAMLNode? {
                        pairs.append(contentsOf: extra)
                    }
                }
                items.append(.map(pairs))
            } else {
                items.append(.scalar(unquoteYAML(afterDash)))
            }
        }
        return .seq(items)
    }

    private static func parseMap(lines: [String], index: inout Int, mapIndent: Int) -> YAMLNode {
        var pairs: [YAMLMapEntry] = []
        while let peek = nextNonCommentLine(lines: lines, from: index), peek.indent == mapIndent {
            if peek.trimmed == "-" || peek.trimmed.hasPrefix("- ") { break }
            guard let (rawKey, vRest) = splitKeyValue(peek.trimmed) else {
                index = peek.lineIdx + 1
                continue
            }
            index = peek.lineIdx + 1
            let valNode = resolveValuePart(vRest: vRest, lines: lines, index: &index, parentIndent: mapIndent)
            pairs.append(YAMLMapEntry(unquoteYAML(rawKey), valNode))
        }
        return .map(pairs)
    }

    private static func resolveValuePart(vRest: String, lines: [String], index: inout Int, parentIndent: Int) -> YAMLNode {
        if vRest == "|" || vRest == "|-" {
            let keepTrailingNewline = (vRest == "|")
            var blockLines: [String] = []
            var blockIndent: Int? = nil
            while index < lines.count {
                let raw = lines[index]
                if raw.trimmingCharacters(in: .whitespaces).isEmpty {
                    if blockIndent != nil { blockLines.append("") }
                    index += 1
                    continue
                }
                let ind = raw.prefix(while: { $0 == " " }).count
                if ind <= parentIndent { break }
                if blockIndent == nil { blockIndent = ind }
                let cut = min(blockIndent!, raw.count)
                blockLines.append(String(raw.dropFirst(cut)))
                index += 1
            }
            while blockLines.last == "" { blockLines.removeLast() }
            let joined = blockLines.joined(separator: "\n") + (keepTrailingNewline && !blockLines.isEmpty ? "\n" : "")
            return .scalar(joined)
        } else if vRest == "[]" {
            return .seq([])
        } else if vRest == "{}" {
            return .map([])
        } else if vRest.isEmpty {
            return parseBlock(lines: lines, index: &index, minIndent: parentIndent + 1) ?? .scalar("")
        } else {
            return .scalar(unquoteYAML(vRest))
        }
    }

    private static func splitKeyValue(_ s: String) -> (String, String)? {
        var inSingle = false
        var inDouble = false
        let chars = Array(s)
        for i in 0 ..< chars.count {
            let c = chars[i]
            if c == "'" && !inDouble { inSingle.toggle() }
            else if c == "\"" && !inSingle { inDouble.toggle() }
            else if c == ":" && !inSingle && !inDouble {
                if i + 1 == chars.count || chars[i + 1] == " " {
                    let k = String(chars[0 ..< i]).trimmingCharacters(in: .whitespaces)
                    let v = i + 1 < chars.count ? String(chars[(i + 1)...]).trimmingCharacters(in: .whitespaces) : ""
                    return (k, v)
                }
            }
        }
        return nil
    }

    private static func stripYAMLComment(_ line: String) -> String {
        var inSingle = false
        var inDouble = false
        let chars = Array(line)
        for i in 0 ..< chars.count {
            let c = chars[i]
            if c == "'" && !inDouble { inSingle.toggle() }
            else if c == "\"" && !inSingle && (i == 0 || chars[i - 1] != "\\") { inDouble.toggle() }
            else if c == "#" && !inSingle && !inDouble {
                if i == 0 || chars[i - 1].isWhitespace {
                    return String(chars[0 ..< i])
                }
            }
        }
        return line
    }

    private static func unquoteYAML(_ s: String) -> String {
        if s.count >= 2 && s.hasPrefix("\"") && s.hasSuffix("\"") {
            let inner = String(s.dropFirst().dropLast())
            return inner
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        if s.count >= 2 && s.hasPrefix("'") && s.hasSuffix("'") {
            return String(s.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        return s
    }

    // MARK: - Naming Helpers

    private static func extractEnvVar(_ raw: String) -> String? {
        if raw.hasPrefix("${") && raw.hasSuffix("}") {
            return String(raw.dropFirst(2).dropLast())
        }
        return nil
    }

    private static func extractVersion(_ code: String) -> String {
        if let q1 = code.firstIndex(of: "\""),
           let q2 = code[code.index(after: q1)...].firstIndex(of: "\"") {
            return String(code[code.index(after: q1) ..< q2])
        }
        return "26.0"
    }

    private static func camelIdent(_ raw: String) -> String {
        let parts = raw
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
        guard let first = parts.first else { return "value" }
        let head = first.lowercased()
        let tail = parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }.joined()
        return head + tail
    }

    private static func packageVarName(_ key: String) -> String {
        if key == "ComposableArchitecture" { return "tca" }
        return key.prefix(1).lowercased() + key.dropFirst()
    }

    private static func targetVarName(_ name: String) -> String {
        let reserved: Set<String> = ["import", "let", "var", "class", "struct", "enum", "default", "extension"]
        let candidate = name.prefix(1).lowercased() + name.dropFirst()
        return reserved.contains(candidate) ? "\(candidate)Target" : candidate
    }

    private static func swiftStr(_ s: String) -> String {
        var out = "\""
        for ch in s {
            switch ch {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default: out.append(ch)
            }
        }
        out.append("\"")
        return out
    }

    private static func swiftMultilineOrSingle(_ s: String, indent: String) -> String {
        if !s.contains("\n") || s.trimmingCharacters(in: .newlines).split(separator: "\n").count <= 1 {
            return swiftStr(s)
        }
        let hasTrailingNewline = s.hasSuffix("\n")
        let body = hasTrailingNewline ? String(s.dropLast()) : s
        // Use raw string `#"""..."""#` when script contains `\(` or backslashes!
        let bodyLines = body.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            line.isEmpty ? "" : "\(indent)    \(line)"
        }
        var lines = ["#\"\"\""]
        lines.append(contentsOf: bodyLines)
        if hasTrailingNewline {
            lines.append("")
        }
        lines.append("\(indent)    \"\"\"#")
        return lines.joined(separator: "\n")
    }
}
