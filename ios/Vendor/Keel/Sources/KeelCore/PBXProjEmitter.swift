import Foundation
import Keel

public struct GeneratedArtifact: Sendable, Equatable {
    public var relativePath: String // relative to `<Project>.xcodeproj`
    public var contents: String
}

public struct LoweredProject: Sendable, Equatable {
    public var pbxproj: String
    public var generatedFiles: [GeneratedArtifact] // inside `<Project>.xcodeproj/`
    public var targetIDs: [String: String]
}

/// Pure, deterministic compiler pass: `(Project, ProjectScan) -> LoweredProject`.
///
/// Produces a standard Apple `objectVersion = 77` `project.pbxproj` with sorted sections,
/// sorted keys, and semantic SHA-256 24-hex identifiers. Permuting file scan order or dictionary
/// iteration order never changes a single output byte.
public enum PBXProjEmitter {
    public static func lower(project: Project, scan: ProjectScan) -> LoweredProject {
        var ids = DeterministicIDTable(pinnedTargetIDs: project.pinnedTargetIDs)
        var generatedFiles: [GeneratedArtifact] = []

        // Pre-allocate stable target IDs in sorted target order so `targetIDs` is 100% deterministic.
        var targetIDs: [String: String] = [:]
        for target in project.targets.sorted(by: { $0.name < $1.name }) {
            targetIDs[target.name] = ids.id(for: "PBXNativeTarget:\(target.name)")
        }

        let projectObjID = ids.id(for: "PBXProject:\(project.name)")
        let mainGroupID = ids.id(for: "PBXGroup:ROOT")
        let productsGroupID = ids.id(for: "PBXGroup:Products")
        let projectConfigListID = ids.id(for: "XCConfigurationList:PBXProject:\(project.name)")

        // Section accumulators: (id, renderedEntry)
        var buildFiles: [(String, String)] = []
        var containerProxies: [(String, String)] = []
        var copyFilesPhases: [(String, String)] = []
        var fileRefs: [(String, String)] = []
        var frameworksPhases: [(String, String)] = []
        var groups: [(String, String)] = []
        var nativeTargets: [(String, String)] = []
        var resourcesPhases: [(String, String)] = []
        var shellScriptPhases: [(String, String)] = []
        var sourcesPhases: [(String, String)] = []
        var targetDependencies: [(String, String)] = []
        var buildConfigs: [(String, String)] = []
        var configLists: [(String, String)] = []
        var localPkgRefs: [(String, String)] = []
        var remotePkgRefs: [(String, String)] = []
        var pkgProductDeps: [(String, String)] = []

        // 1. Collect all unique workspace-relative files across all targets + extra fileGroups,
        //    plus any Keel-synthesized Info.plist / .entitlements files.
        var allFilesByPath: [String: ResolvedFile] = [:]
        for tScan in scan.targets.values {
            for f in tScan.files where allFilesByPath[f.relativePath] == nil {
                allFilesByPath[f.relativePath] = f
            }
        }
        for f in scan.extraGroupFiles where allFilesByPath[f.relativePath] == nil {
            allFilesByPath[f.relativePath] = f
        }

        // Synthesize generated plists & entitlements deterministically inside `<Name>.xcodeproj/KeelGenerated/`.
        var effectivePlistPath: [String: String] = [:]
        var effectiveEntitlementsPath: [String: String] = [:]

        for target in project.targets {
            switch target.infoPlist {
            case .synthesized:
                break
            case let .file(path):
                effectivePlistPath[target.name] = path
            case let .generated(customProps):
                let relInProj = "KeelGenerated/\(target.name)-Info.plist"
                let relFromSrcRoot = "\(project.name).xcodeproj/\(relInProj)"
                var merged = defaultInfoPlistDictionary(for: target.role)
                for (k, v) in customProps { merged[k] = v }
                generatedFiles.append(GeneratedArtifact(relativePath: relInProj, contents: PlistCodec.renderXML(merged)))
                effectivePlistPath[target.name] = relFromSrcRoot
            }

            switch target.entitlements {
            case .none:
                break
            case let .file(path, _):
                effectiveEntitlementsPath[target.name] = path
            case let .generated(caps, extra):
                let relInProj = "KeelGenerated/\(target.name).entitlements"
                let relFromSrcRoot = "\(project.name).xcodeproj/\(relInProj)"
                let dict = Capability.mergeEntitlements(caps, extra: extra)
                generatedFiles.append(GeneratedArtifact(relativePath: relInProj, contents: PlistCodec.renderXML(dict)))
                effectiveEntitlementsPath[target.name] = relFromSrcRoot
            }
        }

        // 2. Build hierarchical PBXGroup + PBXFileReference tree for source/resource/extra files.
        let groupTree = buildGroupHierarchy(
            files: allFilesByPath.values.sorted(by: { $0.relativePath < $1.relativePath }),
            ids: &ids,
            fileRefs: &fileRefs,
            groups: &groups
        )

        // 3. Swift Package references (Remote & Local)
        var pkgRefIDByName: [String: (id: String, comment: String, isLocal: Bool)] = [:]
        var localPkgFileRefIDs: [(name: String, id: String)] = []
        var packageRefLines: [String] = []

        for pkg in project.packages {
            switch pkg.source {
            case let .remote(url, req):
                let repoName = (url as NSString).lastPathComponent.replacingOccurrences(of: ".git", with: "")
                let refID = ids.id(for: "XCRemoteSwiftPackageReference:\(pkg.name):\(url)")
                let comment = "XCRemoteSwiftPackageReference \"\(repoName)\""
                pkgRefIDByName[pkg.name] = (refID, comment, false)
                packageRefLines.append("\t\t\t\t\(refID) /* \(comment) */,")
                remotePkgRefs.append((refID, renderRemotePackageRef(id: refID, comment: comment, url: url, req: req, traits: pkg.traits)))

            case let .local(relPath):
                let refID = ids.id(for: "XCLocalSwiftPackageReference:\(pkg.name):\(relPath)")
                let comment = "XCLocalSwiftPackageReference \"\(relPath)\""
                pkgRefIDByName[pkg.name] = (refID, comment, true)
                packageRefLines.append("\t\t\t\t\(refID) /* \(comment) */,")
                localPkgRefs.append((
                    refID,
                    """
                    \t\t\(refID) /* \(comment) */ = {
                    \t\t\tisa = XCLocalSwiftPackageReference;
                    \t\t\trelativePath = \(q(relPath));
                    \t\t};
                    """
                ))
                let folderFileRefID = ids.id(for: "PBXFileReference:LocalPackage:\(pkg.name):\(relPath)")
                fileRefs.append((
                    folderFileRefID,
                    "\t\t\(folderFileRefID) /* \(pkg.name) */ = {isa = PBXFileReference; lastKnownFileType = folder; name = \(q(pkg.name)); path = \(q(relPath)); sourceTree = SOURCE_ROOT; };"
                ))
                localPkgFileRefIDs.append((pkg.name, folderFileRefID))
            }
        }

        // 4. SDK Frameworks deduplicated across targets
        var sdkFrameworkFileRefByName: [String: String] = [:]
        for target in project.targets {
            for fw in target.sdkFrameworks where sdkFrameworkFileRefByName[fw.name] == nil {
                let fwFile = "\(fw.name).framework"
                let fwRefID = ids.id(for: "PBXFileReference:SDKFramework:\(fwFile)")
                sdkFrameworkFileRefByName[fw.name] = fwRefID
                fileRefs.append((
                    fwRefID,
                    "\t\t\(fwRefID) /* \(fwFile) */ = {isa = PBXFileReference; lastKnownFileType = wrapper.framework; name = \(q(fwFile)); path = \(q("System/Library/Frameworks/\(fwFile)")); sourceTree = SDKROOT; };"
                ))
            }
        }

        // 5. Target product file references (`Products` group)
        var productRefByTarget: [String: (id: String, fullName: String)] = [:]
        for target in project.targets {
            let fullProduct = "\(target.effectiveProductName).\(target.role.productExtension)"
            let prodID = ids.id(for: "PBXFileReference:Product:\(target.name)")
            productRefByTarget[target.name] = (prodID, fullProduct)
            fileRefs.append((
                prodID,
                "\t\t\(prodID) /* \(fullProduct) */ = {isa = PBXFileReference; includeInIndex = 0; lastKnownFileType = \(q(target.role.wrapperFileType)); path = \(q(fullProduct)); sourceTree = BUILT_PRODUCTS_DIR; };"
            ))
        }

        // 6. Emit each PBXNativeTarget
        var targetAttributesLines: [(targetID: String, block: String)] = []
        var projectTargetLines: [String] = []
        let targetsByName = Dictionary(uniqueKeysWithValues: project.targets.map { ($0.name, $0) })

        for target in project.targets {
            let tID = targetIDs[target.name]!
            projectTargetLines.append("\t\t\t\t\(tID) /* \(target.name) */,")
            let tScan = scan.targets[target.name] ?? TargetScan(
                targetName: target.name,
                files: [],
                sourcesPhase: [],
                resourcesPhase: [],
                missingPaths: []
            )

            var phaseRefs: [String] = []

            // 6a. Pre-build scripts
            for (idx, script) in target.preBuildScripts.enumerated() {
                let spID = ids.id(for: "PBXShellScriptBuildPhase:\(target.name):pre:\(idx):\(script.name)")
                shellScriptPhases.append((spID, renderShellScriptPhase(id: spID, script: script)))
                phaseRefs.append("\t\t\t\t\(spID) /* \(script.name) */,")
            }

            // 6b. Sources phase
            let srcPhaseID = ids.id(for: "PBXSourcesBuildPhase:\(target.name)")
            var srcBuildFileLines: [String] = []
            for srcFile in tScan.sourcesPhase {
                let fRefID = groupTree.fileRefIDByPath[srcFile.relativePath]!
                let fName = (srcFile.relativePath as NSString).lastPathComponent
                let bfID = ids.id(for: "PBXBuildFile:\(target.name):Sources:\(srcFile.relativePath)")
                buildFiles.append((
                    bfID,
                    "\t\t\(bfID) /* \(fName) in Sources */ = {isa = PBXBuildFile; fileRef = \(fRefID) /* \(fName) */; };"
                ))
                srcBuildFileLines.append("\t\t\t\t\(bfID) /* \(fName) in Sources */,")
            }
            sourcesPhases.append((
                srcPhaseID,
                """
                \t\t\(srcPhaseID) /* Sources */ = {
                \t\t\tisa = PBXSourcesBuildPhase;
                \t\t\tbuildActionMask = 2147483647;
                \t\t\tfiles = (
                \(srcBuildFileLines.joined(separator: "\n"))
                \t\t\t);
                \t\t\trunOnlyForDeploymentPostprocessing = 0;
                \t\t};
                """
            ))
            phaseRefs.append("\t\t\t\t\(srcPhaseID) /* Sources */,")

            // 6c. Resources phase (if non-empty, or for app/extension bundles)
            if !tScan.resourcesPhase.isEmpty {
                let resPhaseID = ids.id(for: "PBXResourcesBuildPhase:\(target.name)")
                var resBuildFileLines: [String] = []
                for resFile in tScan.resourcesPhase {
                    let fRefID = groupTree.fileRefIDByPath[resFile.relativePath]!
                    let fName = (resFile.relativePath as NSString).lastPathComponent
                    let bfID = ids.id(for: "PBXBuildFile:\(target.name):Resources:\(resFile.relativePath)")
                    buildFiles.append((
                        bfID,
                        "\t\t\(bfID) /* \(fName) in Resources */ = {isa = PBXBuildFile; fileRef = \(fRefID) /* \(fName) */; };"
                    ))
                    resBuildFileLines.append("\t\t\t\t\(bfID) /* \(fName) in Resources */,")
                }
                resourcesPhases.append((
                    resPhaseID,
                    """
                    \t\t\(resPhaseID) /* Resources */ = {
                    \t\t\tisa = PBXResourcesBuildPhase;
                    \t\t\tbuildActionMask = 2147483647;
                    \t\t\tfiles = (
                    \(resBuildFileLines.joined(separator: "\n"))
                    \t\t\t);
                    \t\t\trunOnlyForDeploymentPostprocessing = 0;
                    \t\t};
                    """
                ))
                phaseRefs.append("\t\t\t\t\(resPhaseID) /* Resources */,")
            }

            // 6d. Package products & SDK Frameworks
            var targetPkgProdLines: [String] = []
            var fwBuildFileLines: [String] = []
            var targetDepLines: [String] = []

            for prod in target.packages {
                let pkgMeta = pkgRefIDByName[prod.package.name]!
                let prodDepID = ids.id(for: "XCSwiftPackageProductDependency:\(target.name):\(prod.package.name):\(prod.productName)")
                if pkgMeta.isLocal {
                    pkgProductDeps.append((
                        prodDepID,
                        """
                        \t\t\(prodDepID) /* \(prod.productName) */ = {
                        \t\t\tisa = XCSwiftPackageProductDependency;
                        \t\t\tproductName = \(q(prod.productName));
                        \t\t};
                        """
                    ))
                } else {
                    pkgProductDeps.append((
                        prodDepID,
                        """
                        \t\t\(prodDepID) /* \(prod.productName) */ = {
                        \t\t\tisa = XCSwiftPackageProductDependency;
                        \t\t\tpackage = \(pkgMeta.id) /* \(pkgMeta.comment) */;
                        \t\t\tproductName = \(q(prod.productName));
                        \t\t};
                        """
                    ))
                }

                if prod.link {
                    targetPkgProdLines.append("\t\t\t\t\(prodDepID) /* \(prod.productName) */,")
                    let bfID = ids.id(for: "PBXBuildFile:\(target.name):Product:\(prod.productName)")
                    buildFiles.append((
                        bfID,
                        "\t\t\(bfID) /* \(prod.productName) in Frameworks */ = {isa = PBXBuildFile; productRef = \(prodDepID) /* \(prod.productName) */; };"
                    ))
                    fwBuildFileLines.append("\t\t\t\t\(bfID) /* \(prod.productName) in Frameworks */,")
                } else {
                    // Unlinked package product (e.g. HotReloadUI): deterministic PBXTargetDependency!
                    let depID = ids.id(for: "PBXTargetDependency:\(target.name):Product:\(prod.productName)")
                    targetDependencies.append((
                        depID,
                        """
                        \t\t\(depID) /* PBXTargetDependency */ = {
                        \t\t\tisa = PBXTargetDependency;
                        \t\t\tproductRef = \(prodDepID) /* \(prod.productName) */;
                        \t\t};
                        """
                    ))
                    targetDepLines.append("\t\t\t\t\(depID) /* PBXTargetDependency */,")
                }
            }

            for fw in target.sdkFrameworks {
                let fwFile = "\(fw.name).framework"
                let fwRefID = sdkFrameworkFileRefByName[fw.name]!
                let bfID = ids.id(for: "PBXBuildFile:\(target.name):SDKFramework:\(fwFile)")
                let settingsSuffix = fw.weak ? " settings = {ATTRIBUTES = (Weak, ); };" : ""
                buildFiles.append((
                    bfID,
                    "\t\t\(bfID) /* \(fwFile) in Frameworks */ = {isa = PBXBuildFile; fileRef = \(fwRefID) /* \(fwFile) */;\(settingsSuffix) };"
                ))
                fwBuildFileLines.append("\t\t\t\t\(bfID) /* \(fwFile) in Frameworks */,")
            }

            if !fwBuildFileLines.isEmpty {
                let fwPhaseID = ids.id(for: "PBXFrameworksBuildPhase:\(target.name)")
                frameworksPhases.append((
                    fwPhaseID,
                    """
                    \t\t\(fwPhaseID) /* Frameworks */ = {
                    \t\t\tisa = PBXFrameworksBuildPhase;
                    \t\t\tbuildActionMask = 2147483647;
                    \t\t\tfiles = (
                    \(fwBuildFileLines.joined(separator: "\n"))
                    \t\t\t);
                    \t\t\trunOnlyForDeploymentPostprocessing = 0;
                    \t\t};
                    """
                ))
                phaseRefs.append("\t\t\t\t\(fwPhaseID) /* Frameworks */,")
            }

            // 6e. Target dependencies & Embed Foundation Extensions
            for depName in target.targetDependencies {
                guard let depTargetID = targetIDs[depName] else { continue }
                let proxyID = ids.id(for: "PBXContainerItemProxy:\(target.name)->\(depName)")
                containerProxies.append((
                    proxyID,
                    """
                    \t\t\(proxyID) /* PBXContainerItemProxy */ = {
                    \t\t\tisa = PBXContainerItemProxy;
                    \t\t\tcontainerPortal = \(projectObjID) /* Project object */;
                    \t\t\tproxyType = 1;
                    \t\t\tremoteGlobalIDString = \(depTargetID);
                    \t\t\tremoteInfo = \(q(depName));
                    \t\t};
                    """
                ))
                let depID = ids.id(for: "PBXTargetDependency:\(target.name)->\(depName)")
                targetDependencies.append((
                    depID,
                    """
                    \t\t\(depID) /* PBXTargetDependency */ = {
                    \t\t\tisa = PBXTargetDependency;
                    \t\t\ttarget = \(depTargetID) /* \(depName) */;
                    \t\t\ttargetProxy = \(proxyID) /* PBXContainerItemProxy */;
                    \t\t};
                    """
                ))
                targetDepLines.append("\t\t\t\t\(depID) /* PBXTargetDependency */,")
            }

            if !target.embeddedExtensions.isEmpty {
                let embedPhaseID = ids.id(for: "PBXCopyFilesBuildPhase:\(target.name):EmbedFoundationExtensions")
                var embedFiles: [String] = []
                for extName in target.embeddedExtensions {
                    guard let extProd = productRefByTarget[extName] else { continue }
                    let bfID = ids.id(for: "PBXBuildFile:\(target.name):Embed:\(extName)")
                    buildFiles.append((
                        bfID,
                        "\t\t\(bfID) /* \(extProd.fullName) in Embed Foundation Extensions */ = {isa = PBXBuildFile; fileRef = \(extProd.id) /* \(extProd.fullName) */; settings = {ATTRIBUTES = (RemoveHeadersOnCopy, ); }; };"
                    ))
                    embedFiles.append("\t\t\t\t\(bfID) /* \(extProd.fullName) in Embed Foundation Extensions */,")
                }
                copyFilesPhases.append((
                    embedPhaseID,
                    """
                    \t\t\(embedPhaseID) /* Embed Foundation Extensions */ = {
                    \t\t\tisa = PBXCopyFilesBuildPhase;
                    \t\t\tbuildActionMask = 2147483647;
                    \t\t\tdstPath = "";
                    \t\t\tdstSubfolderSpec = 13;
                    \t\t\tfiles = (
                    \(embedFiles.joined(separator: "\n"))
                    \t\t\t);
                    \t\t\tname = "Embed Foundation Extensions";
                    \t\t\trunOnlyForDeploymentPostprocessing = 0;
                    \t\t};
                    """
                ))
                phaseRefs.append("\t\t\t\t\(embedPhaseID) /* Embed Foundation Extensions */,")
            }

            // 6f. Post-build scripts
            for (idx, script) in target.postBuildScripts.enumerated() {
                let spID = ids.id(for: "PBXShellScriptBuildPhase:\(target.name):post:\(idx):\(script.name)")
                shellScriptPhases.append((spID, renderShellScriptPhase(id: spID, script: script)))
                phaseRefs.append("\t\t\t\t\(spID) /* \(script.name) */,")
            }

            // 6g. Target build configurations (`Debug` & `Release`)
            let tDefaults = targetDefaultSettings(
                project: project,
                target: target,
                hostApp: target.hostApp.flatMap { targetsByName[$0] },
                plistPath: effectivePlistPath[target.name],
                entitlementsPath: effectiveEntitlementsPath[target.name]
            )
            let combinedTargetSettings = target.entitlements.capabilities.map(\.impliedSettings).combined() <> target.settings
            let resolvedTargetSettings = SettingsResolver.resolve(defaults: tDefaults, settings: combinedTargetSettings)

            let debugCfgID = ids.id(for: "XCBuildConfiguration:\(target.name):Debug")
            let releaseCfgID = ids.id(for: "XCBuildConfiguration:\(target.name):Release")
            buildConfigs.append((debugCfgID, renderBuildConfig(id: debugCfgID, name: "Debug", settings: resolvedTargetSettings.byConfig[.debug] ?? [:])))
            buildConfigs.append((releaseCfgID, renderBuildConfig(id: releaseCfgID, name: "Release", settings: resolvedTargetSettings.byConfig[.release] ?? [:])))

            let tCfgListID = ids.id(for: "XCConfigurationList:PBXNativeTarget:\(target.name)")
            configLists.append((
                tCfgListID,
                """
                \t\t\(tCfgListID) /* Build configuration list for PBXNativeTarget "\(target.name)" */ = {
                \t\t\tisa = XCConfigurationList;
                \t\t\tbuildConfigurations = (
                \t\t\t\t\(debugCfgID) /* Debug */,
                \t\t\t\t\(releaseCfgID) /* Release */,
                \t\t\t);
                \t\t\tdefaultConfigurationIsVisible = 0;
                \t\t\tdefaultConfigurationName = Debug;
                \t\t};
                """
            ))

            // TargetAttributes entry (DevelopmentTeam / ProvisioningStyle / TestTargetID)
            var attrPairs: [(String, String)] = []
            if case let .scalar(team)? = resolvedTargetSettings.byConfig[.debug]?["DEVELOPMENT_TEAM"], !team.isEmpty {
                attrPairs.append(("DevelopmentTeam", q(team)))
                if case let .scalar(style)? = resolvedTargetSettings.byConfig[.debug]?["CODE_SIGN_STYLE"], !style.isEmpty {
                    attrPairs.append(("ProvisioningStyle", q(style)))
                }
            }
            if target.role == .uiTest, let hostName = target.hostApp, let hostID = targetIDs[hostName] {
                attrPairs.append(("TestTargetID", hostID))
            }
            if !attrPairs.isEmpty {
                let inner = attrPairs.map { "\t\t\t\t\t\t\($0.0) = \($0.1);" }.joined(separator: "\n")
                targetAttributesLines.append((
                    tID,
                    """
                    \t\t\t\t\t\(tID) = {
                    \(inner)
                    \t\t\t\t\t};
                    """
                ))
            }

            let prod = productRefByTarget[target.name]!
            nativeTargets.append((
                tID,
                renderNativeTarget(
                    id: tID,
                    name: target.name,
                    configListID: tCfgListID,
                    phaseRefs: phaseRefs,
                    depRefs: targetDepLines,
                    pkgProdRefs: targetPkgProdLines,
                    productRefID: prod.id,
                    productFullName: prod.fullName,
                    productType: target.role.productType
                )
            ))
        }

        // 7. Root groups: MainGroup, Packages (if any), Frameworks (if any), Products
        var rootChildren = groupTree.rootChildren
        if !localPkgFileRefIDs.isEmpty {
            let pkgGroupID = ids.id(for: "PBXGroup:Packages")
            let childrenLines = localPkgFileRefIDs
                .sorted { $0.name < $1.name }
                .map { "\t\t\t\t\($0.id) /* \($0.name) */," }
                .joined(separator: "\n")
            groups.append((
                pkgGroupID,
                """
                \t\t\(pkgGroupID) /* Packages */ = {
                \t\t\tisa = PBXGroup;
                \t\t\tchildren = (
                \(childrenLines)
                \t\t\t);
                \t\t\tname = Packages;
                \t\t\tsourceTree = "<group>";
                \t\t};
                """
            ))
            rootChildren.append((sortKey: "Packages", line: "\t\t\t\t\(pkgGroupID) /* Packages */,"))
        }

        rootChildren.sort { $0.sortKey < $1.sortKey }
        var mainGroupChildLines = rootChildren.map(\.line)

        if !sdkFrameworkFileRefByName.isEmpty {
            let fwGroupID = ids.id(for: "PBXGroup:Frameworks")
            let fwLines = sdkFrameworkFileRefByName.keys.sorted().map { name in
                "\t\t\t\t\(sdkFrameworkFileRefByName[name]!) /* \(name).framework */,"
            }.joined(separator: "\n")
            groups.append((
                fwGroupID,
                """
                \t\t\(fwGroupID) /* Frameworks */ = {
                \t\t\tisa = PBXGroup;
                \t\t\tchildren = (
                \(fwLines)
                \t\t\t);
                \t\t\tname = Frameworks;
                \t\t\tsourceTree = "<group>";
                \t\t};
                """
            ))
            mainGroupChildLines.append("\t\t\t\t\(fwGroupID) /* Frameworks */,")
        }

        let productChildrenLines = project.targets
            .sorted { $0.name < $1.name }
            .map { t in
                let p = productRefByTarget[t.name]!
                return "\t\t\t\t\(p.id) /* \(p.fullName) */,"
            }
            .joined(separator: "\n")
        groups.append((
            productsGroupID,
            """
            \t\t\(productsGroupID) /* Products */ = {
            \t\t\tisa = PBXGroup;
            \t\t\tchildren = (
            \(productChildrenLines)
            \t\t\t);
            \t\t\tname = Products;
            \t\t\tsourceTree = "<group>";
            \t\t};
            """
        ))
        mainGroupChildLines.append("\t\t\t\t\(productsGroupID) /* Products */,")

        groups.append((
            mainGroupID,
            """
            \t\t\(mainGroupID) = {
            \t\t\tisa = PBXGroup;
            \t\t\tchildren = (
            \(mainGroupChildLines.joined(separator: "\n"))
            \t\t\t);
            \t\t\tsourceTree = "<group>";
            \t\t};
            """
        ))

        // 8. Project-level Debug & Release configurations + PBXProject
        let projDefaults = projectDefaultSettings(platform: project.defaultPlatform)
        let resolvedProjSettings = SettingsResolver.resolve(defaults: projDefaults, settings: project.projectSettings)
        let projDebugID = ids.id(for: "XCBuildConfiguration:PBXProject:Debug")
        let projReleaseID = ids.id(for: "XCBuildConfiguration:PBXProject:Release")
        buildConfigs.append((projDebugID, renderBuildConfig(id: projDebugID, name: "Debug", settings: resolvedProjSettings.byConfig[.debug] ?? [:])))
        buildConfigs.append((projReleaseID, renderBuildConfig(id: projReleaseID, name: "Release", settings: resolvedProjSettings.byConfig[.release] ?? [:])))

        configLists.append((
            projectConfigListID,
            """
            \t\t\(projectConfigListID) /* Build configuration list for PBXProject "\(project.name)" */ = {
            \t\t\tisa = XCConfigurationList;
            \t\t\tbuildConfigurations = (
            \t\t\t\t\(projDebugID) /* Debug */,
            \t\t\t\t\(projReleaseID) /* Release */,
            \t\t\t);
            \t\t\tdefaultConfigurationIsVisible = 0;
            \t\t\tdefaultConfigurationName = Debug;
            \t\t};
            """
        ))

        let sortedTargetAttrs = targetAttributesLines.sorted { $0.targetID < $1.targetID }.map(\.block).joined(separator: "\n")
        let pkgRefsSection = packageRefLines.isEmpty
            ? ""
            : "\n\t\t\tpackageReferences = (\n\(packageRefLines.joined(separator: "\n"))\n\t\t\t);"

        let pbxProjectBlock = """
        \t\t\(projectObjID) /* Project object */ = {
        \t\t\tisa = PBXProject;
        \t\t\tattributes = {
        \t\t\t\tBuildIndependentTargetsInParallel = YES;
        \t\t\t\tLastUpgradeCheck = 1430;
        \t\t\t\tTargetAttributes = {
        \(sortedTargetAttrs)
        \t\t\t\t};
        \t\t\t};
        \t\t\tbuildConfigurationList = \(projectConfigListID) /* Build configuration list for PBXProject "\(project.name)" */;
        \t\t\tdevelopmentRegion = en;
        \t\t\thasScannedForEncodings = 0;
        \t\t\tknownRegions = (
        \t\t\t\tBase,
        \t\t\t\ten,
        \t\t\t);
        \t\t\tmainGroup = \(mainGroupID);
        \t\t\tminimizedProjectReferenceProxies = 1;\(pkgRefsSection)
        \t\t\tpreferredProjectObjectVersion = 77;
        \t\t\tproductRefGroup = \(productsGroupID) /* Products */;
        \t\t\tprojectDirPath = "";
        \t\t\tprojectRoot = "";
        \t\t\ttargets = (
        \(projectTargetLines.joined(separator: "\n"))
        \t\t\t);
        \t\t};
        """

        // 9. Assemble all sections in Xcode's canonical order, sorted by 24-hex object ID within each section!
        let sections: [(String, [(String, String)])] = [
            ("PBXBuildFile", buildFiles),
            ("PBXContainerItemProxy", containerProxies),
            ("PBXCopyFilesBuildPhase", copyFilesPhases),
            ("PBXFileReference", fileRefs),
            ("PBXFrameworksBuildPhase", frameworksPhases),
            ("PBXGroup", groups),
            ("PBXNativeTarget", nativeTargets),
            ("PBXProject", [(projectObjID, pbxProjectBlock)]),
            ("PBXResourcesBuildPhase", resourcesPhases),
            ("PBXShellScriptBuildPhase", shellScriptPhases),
            ("PBXSourcesBuildPhase", sourcesPhases),
            ("PBXTargetDependency", targetDependencies),
            ("XCBuildConfiguration", buildConfigs),
            ("XCConfigurationList", configLists),
            ("XCLocalSwiftPackageReference", localPkgRefs),
            ("XCRemoteSwiftPackageReference", remotePkgRefs),
            ("XCSwiftPackageProductDependency", pkgProductDeps),
        ]

        var outLines: [String] = [
            "// !$*UTF8*$!",
            "{",
            "\tarchiveVersion = 1;",
            "\tclasses = {",
            "\t};",
            "\tobjectVersion = 77;",
            "\tobjects = {",
        ]

        for (secName, entries) in sections where !entries.isEmpty {
            outLines.append("")
            outLines.append("/* Begin \(secName) section */")
            for (_, rendered) in entries.sorted(by: { $0.0 < $1.0 }) {
                outLines.append(rendered)
            }
            outLines.append("/* End \(secName) section */")
        }

        outLines.append("\t};")
        outLines.append("\trootObject = \(projectObjID) /* Project object */;")
        outLines.append("}")

        return LoweredProject(
            pbxproj: outLines.joined(separator: "\n") + "\n",
            generatedFiles: generatedFiles.sorted { $0.relativePath < $1.relativePath },
            targetIDs: targetIDs
        )
    }

    // MARK: - Group Tree Construction

    private struct GroupTreeResult {
        var fileRefIDByPath: [String: String]
        var rootChildren: [(sortKey: String, line: String)]
    }

    private final class GroupNode {
        let segment: String
        let fullRelPath: String
        var subgroups: [String: GroupNode] = [:]
        var files: [(fileName: String, fullRelPath: String, fileType: String)] = []

        init(segment: String, fullRelPath: String) {
            self.segment = segment
            self.fullRelPath = fullRelPath
        }
    }

    private static func buildGroupHierarchy(
        files: [ResolvedFile],
        ids: inout DeterministicIDTable,
        fileRefs: inout [(String, String)],
        groups: inout [(String, String)]
    ) -> GroupTreeResult {
        let rootNode = GroupNode(segment: "", fullRelPath: "")
        var fileRefIDByPath: [String: String] = [:]
        var rootDirectChildren: [(sortKey: String, line: String)] = []

        for file in files {
            if file.relativePath.hasPrefix("../") {
                let fName = (file.relativePath as NSString).lastPathComponent
                let refID = ids.id(for: "PBXFileReference:\(file.relativePath)")
                fileRefIDByPath[file.relativePath] = refID
                fileRefs.append((
                    refID,
                    "\t\t\(refID) /* \(fName) */ = {isa = PBXFileReference; lastKnownFileType = \(q(file.fileType)); name = \(q(fName)); path = \(q(file.relativePath)); sourceTree = SOURCE_ROOT; };"
                ))
                rootDirectChildren.append((fName, "\t\t\t\t\(refID) /* \(fName) */,"))
                continue
            }

            let comps = file.relativePath.split(separator: "/").map(String.init)
            if comps.count == 1 {
                let fName = comps[0]
                let refID = ids.id(for: "PBXFileReference:\(file.relativePath)")
                fileRefIDByPath[file.relativePath] = refID
                fileRefs.append((
                    refID,
                    "\t\t\(refID) /* \(fName) */ = {isa = PBXFileReference; lastKnownFileType = \(q(file.fileType)); path = \(q(fName)); sourceTree = \"<group>\"; };"
                ))
                rootDirectChildren.append((fName, "\t\t\t\t\(refID) /* \(fName) */,"))
            } else {
                var curr = rootNode
                var built = ""
                for dirSeg in comps.dropLast() {
                    built = built.isEmpty ? dirSeg : "\(built)/\(dirSeg)"
                    if let next = curr.subgroups[dirSeg] {
                        curr = next
                    } else {
                        let created = GroupNode(segment: dirSeg, fullRelPath: built)
                        curr.subgroups[dirSeg] = created
                        curr = created
                    }
                }
                curr.files.append((comps.last!, file.relativePath, file.fileType))
            }
        }

        func emitGroup(_ node: GroupNode) -> String {
            let groupID = ids.id(for: "PBXGroup:\(node.fullRelPath)")
            var childEntries: [(sortKey: String, line: String)] = []

            for subName in node.subgroups.keys.sorted() {
                let sub = node.subgroups[subName]!
                let subID = emitGroup(sub)
                childEntries.append((subName, "\t\t\t\t\(subID) /* \(subName) */,"))
            }
            for f in node.files.sorted(by: { $0.fileName < $1.fileName }) {
                let refID = ids.id(for: "PBXFileReference:\(f.fullRelPath)")
                fileRefIDByPath[f.fullRelPath] = refID
                fileRefs.append((
                    refID,
                    "\t\t\(refID) /* \(f.fileName) */ = {isa = PBXFileReference; lastKnownFileType = \(q(f.fileType)); path = \(q(f.fileName)); sourceTree = \"<group>\"; };"
                ))
                childEntries.append((f.fileName, "\t\t\t\t\(refID) /* \(f.fileName) */,"))
            }
            childEntries.sort { $0.sortKey < $1.sortKey }
            groups.append((
                groupID,
                """
                \t\t\(groupID) /* \(node.segment) */ = {
                \t\t\tisa = PBXGroup;
                \t\t\tchildren = (
                \(childEntries.map(\.line).joined(separator: "\n"))
                \t\t\t);
                \t\t\tpath = \(q(node.segment));
                \t\t\tsourceTree = "<group>";
                \t\t};
                """
            ))
            return groupID
        }

        for topName in rootNode.subgroups.keys.sorted() {
            let sub = rootNode.subgroups[topName]!
            let gID = emitGroup(sub)
            rootDirectChildren.append((topName, "\t\t\t\t\(gID) /* \(topName) */,"))
        }

        return GroupTreeResult(fileRefIDByPath: fileRefIDByPath, rootChildren: rootDirectChildren)
    }

    // MARK: - Block Renderers

    private static func renderNativeTarget(
        id: String,
        name: String,
        configListID: String,
        phaseRefs: [String],
        depRefs: [String],
        pkgProdRefs: [String],
        productRefID: String,
        productFullName: String,
        productType: String
    ) -> String {
        let phasesBody = phaseRefs.isEmpty ? "" : "\n\(phaseRefs.joined(separator: "\n"))"
        let depsBody = depRefs.isEmpty ? "" : "\n\(depRefs.joined(separator: "\n"))"
        let pkgsBody = pkgProdRefs.isEmpty ? "" : "\n\(pkgProdRefs.joined(separator: "\n"))"
        return """
        \t\t\(id) /* \(name) */ = {
        \t\t\tisa = PBXNativeTarget;
        \t\t\tbuildConfigurationList = \(configListID) /* Build configuration list for PBXNativeTarget "\(name)" */;
        \t\t\tbuildPhases = (\(phasesBody)
        \t\t\t);
        \t\t\tbuildRules = (
        \t\t\t);
        \t\t\tdependencies = (\(depsBody)
        \t\t\t);
        \t\t\tname = \(q(name));
        \t\t\tpackageProductDependencies = (\(pkgsBody)
        \t\t\t);
        \t\t\tproductName = \(q(name));
        \t\t\tproductReference = \(productRefID) /* \(productFullName) */;
        \t\t\tproductType = \(q(productType));
        \t\t};
        """
    }

    private static func renderShellScriptPhase(id: String, script: BuildScript) -> String {
        let inputs = script.inputs.isEmpty
            ? ""
            : "\n" + script.inputs.map { "\t\t\t\t\(q($0))," }.joined(separator: "\n")
        let outputs = script.outputs.isEmpty
            ? ""
            : "\n" + script.outputs.map { "\t\t\t\t\(q($0))," }.joined(separator: "\n")
        let alwaysLine = script.basedOnDependencyAnalysis ? "" : "\n\t\t\talwaysOutOfDate = 1;"
        return """
        \t\t\(id) /* \(script.name) */ = {
        \t\t\tisa = PBXShellScriptBuildPhase;\(alwaysLine)
        \t\t\tbuildActionMask = 2147483647;
        \t\t\tfiles = (
        \t\t\t);
        \t\t\tinputFileListPaths = (
        \t\t\t);
        \t\t\tinputPaths = (\(inputs)
        \t\t\t);
        \t\t\tname = \(q(script.name));
        \t\t\toutputFileListPaths = (
        \t\t\t);
        \t\t\toutputPaths = (\(outputs)
        \t\t\t);
        \t\t\trunOnlyForDeploymentPostprocessing = 0;
        \t\t\tshellPath = \(q(script.shell));
        \t\t\tshellScript = \(qAlways(script.script));
        \t\t};
        """
    }

    private static func renderRemotePackageRef(
        id: String,
        comment: String,
        url: String,
        req: PackageRequirement,
        traits: [String]
    ) -> String {
        let reqLines: String = switch req {
        case let .exact(v):
            "\t\t\t\tkind = exactVersion;\n\t\t\t\tversion = \(q(v));"
        case let .upToNextMajor(v):
            "\t\t\t\tkind = upToNextMajorVersion;\n\t\t\t\tminimumVersion = \(q(v));"
        case let .upToNextMinor(v):
            "\t\t\t\tkind = upToNextMinorVersion;\n\t\t\t\tminimumVersion = \(q(v));"
        case let .range(from, to):
            "\t\t\t\tkind = versionRange;\n\t\t\t\tminimumVersion = \(q(from));\n\t\t\t\tmaximumVersion = \(q(to));"
        case let .branch(b):
            "\t\t\t\tbranch = \(q(b));\n\t\t\t\tkind = branch;"
        case let .revision(r):
            "\t\t\t\tkind = revision;\n\t\t\t\trevision = \(q(r));"
        }
        let traitsBlock: String
        if traits.isEmpty {
            traitsBlock = ""
        } else {
            let items = traits.map { "\t\t\t\t\(q($0))," }.joined(separator: "\n")
            traitsBlock = "\n\t\t\ttraits = (\n\(items)\n\t\t\t);"
        }
        return """
        \t\t\(id) /* \(comment) */ = {
        \t\t\tisa = XCRemoteSwiftPackageReference;
        \t\t\trepositoryURL = \(qAlways(url));
        \t\t\trequirement = {
        \(reqLines)
        \t\t\t};\(traitsBlock)
        \t\t};
        """
    }

    private static func renderBuildConfig(id: String, name: String, settings: [String: PBXSettingValue]) -> String {
        var settingLines: [String] = []
        for key in settings.keys.sorted() {
            switch settings[key]! {
            case let .scalar(s):
                settingLines.append("\t\t\t\t\(q(key)) = \(q(s));")
            case let .array(items):
                let body = items.map { "\t\t\t\t\t\(q($0))," }.joined(separator: "\n")
                settingLines.append("\t\t\t\t\(q(key)) = (\n\(body)\n\t\t\t\t);")
            }
        }
        let body = settingLines.isEmpty ? "" : "\n\(settingLines.joined(separator: "\n"))"
        return """
        \t\t\(id) /* \(name) */ = {
        \t\t\tisa = XCBuildConfiguration;
        \t\t\tbuildSettings = {\(body)
        \t\t\t};
        \t\t\tname = \(q(name));
        \t\t};
        """
    }

    // MARK: - Default Build Settings

    private static func projectDefaultSettings(platform: Platform) -> [BuildConfig: [String: PBXSettingValue]] {
        let shared: [String: PBXSettingValue] = [
            "ALWAYS_SEARCH_USER_PATHS": .scalar("NO"),
            "CLANG_ANALYZER_NONNULL": .scalar("YES"),
            "CLANG_ANALYZER_NUMBER_OBJECT_CONVERSION": .scalar("YES_AGGRESSIVE"),
            "CLANG_CXX_LANGUAGE_STANDARD": .scalar("gnu++14"),
            "CLANG_CXX_LIBRARY": .scalar("libc++"),
            "CLANG_ENABLE_MODULES": .scalar("YES"),
            "CLANG_ENABLE_OBJC_ARC": .scalar("YES"),
            "CLANG_ENABLE_OBJC_WEAK": .scalar("YES"),
            "CLANG_WARN_BLOCK_CAPTURE_AUTORELEASING": .scalar("YES"),
            "CLANG_WARN_BOOL_CONVERSION": .scalar("YES"),
            "CLANG_WARN_COMMA": .scalar("YES"),
            "CLANG_WARN_CONSTANT_CONVERSION": .scalar("YES"),
            "CLANG_WARN_DEPRECATED_OBJC_IMPLEMENTATIONS": .scalar("YES"),
            "CLANG_WARN_DIRECT_OBJC_ISA_USAGE": .scalar("YES_ERROR"),
            "CLANG_WARN_DOCUMENTATION_COMMENTS": .scalar("YES"),
            "CLANG_WARN_EMPTY_BODY": .scalar("YES"),
            "CLANG_WARN_ENUM_CONVERSION": .scalar("YES"),
            "CLANG_WARN_INFINITE_RECURSION": .scalar("YES"),
            "CLANG_WARN_INT_CONVERSION": .scalar("YES"),
            "CLANG_WARN_NON_LITERAL_NULL_CONVERSION": .scalar("YES"),
            "CLANG_WARN_OBJC_IMPLICIT_RETAIN_SELF": .scalar("YES"),
            "CLANG_WARN_OBJC_LITERAL_CONVERSION": .scalar("YES"),
            "CLANG_WARN_OBJC_ROOT_CLASS": .scalar("YES_ERROR"),
            "CLANG_WARN_QUOTED_INCLUDE_IN_FRAMEWORK_HEADER": .scalar("YES"),
            "CLANG_WARN_RANGE_LOOP_ANALYSIS": .scalar("YES"),
            "CLANG_WARN_STRICT_PROTOTYPES": .scalar("YES"),
            "CLANG_WARN_SUSPICIOUS_MOVE": .scalar("YES"),
            "CLANG_WARN_UNGUARDED_AVAILABILITY": .scalar("YES_AGGRESSIVE"),
            "CLANG_WARN_UNREACHABLE_CODE": .scalar("YES"),
            "CLANG_WARN__DUPLICATE_METHOD_MATCH": .scalar("YES"),
            "COPY_PHASE_STRIP": .scalar("NO"),
            "ENABLE_STRICT_OBJC_MSGSEND": .scalar("YES"),
            "GCC_C_LANGUAGE_STANDARD": .scalar("gnu11"),
            "GCC_NO_COMMON_BLOCKS": .scalar("YES"),
            "GCC_WARN_64_TO_32_BIT_CONVERSION": .scalar("YES"),
            "GCC_WARN_ABOUT_RETURN_TYPE": .scalar("YES_ERROR"),
            "GCC_WARN_UNDECLARED_SELECTOR": .scalar("YES"),
            "GCC_WARN_UNINITIALIZED_AUTOS": .scalar("YES_AGGRESSIVE"),
            "GCC_WARN_UNUSED_FUNCTION": .scalar("YES"),
            "GCC_WARN_UNUSED_VARIABLE": .scalar("YES"),
            platform.deploymentTargetKey: .scalar(platform.deploymentVersion),
            "MTL_FAST_MATH": .scalar("YES"),
            "PRODUCT_NAME": .scalar("$(TARGET_NAME)"),
            "SDKROOT": .scalar(platform.sdkRoot),
            "SWIFT_VERSION": .scalar("5.0"),
        ]

        var debug = shared
        debug["DEBUG_INFORMATION_FORMAT"] = .scalar("dwarf")
        debug["ENABLE_TESTABILITY"] = .scalar("YES")
        debug["GCC_DYNAMIC_NO_PIC"] = .scalar("NO")
        debug["GCC_OPTIMIZATION_LEVEL"] = .scalar("0")
        debug["GCC_PREPROCESSOR_DEFINITIONS"] = .array(["$(inherited)", "DEBUG=1"])
        debug["MTL_ENABLE_DEBUG_INFO"] = .scalar("INCLUDE_SOURCE")
        debug["ONLY_ACTIVE_ARCH"] = .scalar("YES")
        debug["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] = .scalar("DEBUG")
        debug["SWIFT_OPTIMIZATION_LEVEL"] = .scalar("-Onone")

        var release = shared
        release["DEBUG_INFORMATION_FORMAT"] = .scalar("dwarf-with-dsym")
        release["ENABLE_NS_ASSERTIONS"] = .scalar("NO")
        release["MTL_ENABLE_DEBUG_INFO"] = .scalar("NO")
        release["SWIFT_COMPILATION_MODE"] = .scalar("wholemodule")
        release["SWIFT_OPTIMIZATION_LEVEL"] = .scalar("-O")

        return [.debug: debug, .release: release]
    }

    private static func targetDefaultSettings(
        project: Project,
        target: TargetSpec,
        hostApp: TargetSpec?,
        plistPath: String?,
        entitlementsPath: String?
    ) -> [BuildConfig: [String: PBXSettingValue]] {
        var base: [String: PBXSettingValue] = [
            "SDKROOT": .scalar(target.platform.sdkRoot),
            "PRODUCT_BUNDLE_IDENTIFIER": .scalar(target.bundleID ?? "\(project.bundleIDPrefix).\(target.name)"),
        ]

        if target.platform != project.defaultPlatform {
            base[target.platform.deploymentTargetKey] = .scalar(target.platform.deploymentVersion)
        }
        if let family = target.platform.targetedDeviceFamily {
            base["TARGETED_DEVICE_FAMILY"] = .scalar(family)
        }

        switch target.role {
        case .application:
            switch target.platform {
            case .iOS:
                base["CODE_SIGN_IDENTITY"] = .scalar("iPhone Developer")
                base["LD_RUNPATH_SEARCH_PATHS"] = .array(["$(inherited)", "@executable_path/Frameworks"])
            case .macOS:
                base["COMBINE_HIDPI_IMAGES"] = .scalar("YES")
                base["LD_RUNPATH_SEARCH_PATHS"] = .array(["$(inherited)", "@executable_path/../Frameworks"])
            }
        case .appExtension:
            base["SKIP_INSTALL"] = .scalar("YES")
            switch target.platform {
            case .iOS:
                base["LD_RUNPATH_SEARCH_PATHS"] = .array([
                    "$(inherited)",
                    "@executable_path/Frameworks",
                    "@executable_path/../../Frameworks",
                ])
            case .macOS:
                base["LD_RUNPATH_SEARCH_PATHS"] = .array([
                    "$(inherited)",
                    "@executable_path/../Frameworks",
                    "@executable_path/../../../../Frameworks",
                ])
            }
        case .unitTest:
            base["LD_RUNPATH_SEARCH_PATHS"] = .array([
                "$(inherited)",
                "@executable_path/Frameworks",
                "@loader_path/Frameworks",
            ])
            if let hostApp {
                base["BUNDLE_LOADER"] = .scalar("$(TEST_HOST)")
                switch target.platform {
                case .iOS:
                    base["TEST_HOST"] = .scalar("$(BUILT_PRODUCTS_DIR)/\(hostApp.effectiveProductName).app/\(hostApp.effectiveExecutableName)")
                case .macOS:
                    base["TEST_HOST"] = .scalar("$(BUILT_PRODUCTS_DIR)/\(hostApp.effectiveProductName).app/Contents/MacOS/\(hostApp.effectiveExecutableName)")
                }
            }
        case .uiTest:
            base["BUNDLE_LOADER"] = .scalar("$(TEST_HOST)")
            base["LD_RUNPATH_SEARCH_PATHS"] = .array([
                "$(inherited)",
                "@executable_path/Frameworks",
                "@loader_path/Frameworks",
            ])
            if let hostApp {
                base["TEST_TARGET_NAME"] = .scalar(hostApp.name)
            }
        case .framework:
            base["DEFINES_MODULE"] = .scalar("YES")
            base["DYLIB_INSTALL_NAME_BASE"] = .scalar("@rpath")
            base["INSTALL_PATH"] = .scalar("$(LOCAL_LIBRARY_DIR)/Frameworks")
            base["SKIP_INSTALL"] = .scalar("YES")
            base["LD_RUNPATH_SEARCH_PATHS"] = .array(["$(inherited)", "@executable_path/Frameworks", "@loader_path/Frameworks"])
        }

        if let plistPath {
            base["GENERATE_INFOPLIST_FILE"] = .scalar("NO")
            base["INFOPLIST_FILE"] = .scalar(plistPath)
        } else {
            base["GENERATE_INFOPLIST_FILE"] = .scalar("YES")
        }

        if let entitlementsPath {
            base["CODE_SIGN_ENTITLEMENTS"] = .scalar(entitlementsPath)
        }

        return [.debug: base, .release: base]
    }

    private static func defaultInfoPlistDictionary(for role: TargetRole) -> [String: PlistValue] {
        var d: [String: PlistValue] = [
            "CFBundleDevelopmentRegion": "$(DEVELOPMENT_LANGUAGE)",
            "CFBundleExecutable": "$(EXECUTABLE_NAME)",
            "CFBundleIdentifier": "$(PRODUCT_BUNDLE_IDENTIFIER)",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": "$(PRODUCT_NAME)",
            "CFBundlePackageType": "$(PRODUCT_BUNDLE_PACKAGE_TYPE)",
            "CFBundleShortVersionString": "$(MARKETING_VERSION)",
            "CFBundleVersion": "$(CURRENT_PROJECT_VERSION)",
        ]
        if role == .application {
            d["UILaunchScreen"] = [:]
        }
        return d
    }

    // MARK: - PBX String Quoting

    public static func q(_ s: String) -> String {
        guard !s.isEmpty,
              !s.contains("//"),
              !s.contains("/*"),
              s.unicodeScalars.allSatisfy({ isUnquotedPBXScalar($0) })
        else {
            return qAlways(s)
        }
        return s
    }

    public static func qAlways(_ s: String) -> String {
        var out = "\""
        out.reserveCapacity(s.count + 4)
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

    private static func isUnquotedPBXScalar(_ u: UnicodeScalar) -> Bool {
        let v = u.value
        return (v >= 0x30 && v <= 0x39) // 0-9
            || (v >= 0x41 && v <= 0x5A) // A-Z
            || (v >= 0x61 && v <= 0x7A) // a-z
            || v == 0x5F                // _
            || v == 0x2E                // .
            || v == 0x2F                // /
    }
}
