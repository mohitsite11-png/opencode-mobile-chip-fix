import Foundation
import Keel

/// Deterministic emitter for `.xcscheme`, `contents.xcworkspacedata`, and `xcshareddata/xcodecloud/manifest.json`.
public enum SchemeEmitter {
    public static func emitWorkspaceData(projectName: String) -> GeneratedArtifact {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Workspace
           version = "1.0">
           <FileRef
              location = "self:">
           </FileRef>
        </Workspace>

        """
        return GeneratedArtifact(
            relativePath: "project.xcworkspace/contents.xcworkspacedata",
            contents: xml
        )
    }

    public static func emitXcodeCloudManifest(_ manifest: XcodeCloudManifest) -> GeneratedArtifact {
        let targetsJSON = manifest.targets.map { t in
            """
                {
                  "id" : "\(t.id)",
                  "name" : "\(t.name)"
                }
            """
        }.joined(separator: ",\n")
        let json = """
        {
          "id" : "\(manifest.id)",
          "targets" : [
        \(targetsJSON)
          ]
        }

        """
        return GeneratedArtifact(
            relativePath: "xcshareddata/xcodecloud/manifest.json",
            contents: json
        )
    }

    public static func emitSchemes(project: Project, targetIDs: [String: String]) -> [GeneratedArtifact] {
        let targetsByName = Dictionary(uniqueKeysWithValues: project.targets.map { ($0.name, $0) })
        var out: [GeneratedArtifact] = []

        // 1. Default schemes attached to AppTargets (or auto-synthesized for apps when no scheme matches app.name)
        let customNames = Set(project.schemes.map(\.name))
        for target in project.targets where target.role == .application {
            if customNames.contains(target.name) { continue }
            let appScheme = target.defaultScheme ?? AppSchemeSpec()
            let scheme = Scheme(
                target.name,
                build: [target],
                launch: nil,
                parallelizable: appScheme.parallelizable,
                testPlans: appScheme.testPlans
            )
            var patched = scheme
            patched.launchTarget = target.name
            patched.testTargets = appScheme.testTargets
            out.append(renderScheme(patched, projectName: project.name, targetsByName: targetsByName, targetIDs: targetIDs))
        }

        // 2. Explicit custom schemes (such as `OpenCodeApprovals`)
        for scheme in project.schemes {
            out.append(renderScheme(scheme, projectName: project.name, targetsByName: targetsByName, targetIDs: targetIDs))
        }

        return out.sorted { $0.relativePath < $1.relativePath }
    }

    private static func renderScheme(
        _ scheme: Scheme,
        projectName: String,
        targetsByName: [String: TargetSpec],
        targetIDs: [String: String]
    ) -> GeneratedArtifact {
        let container = "container:\(projectName).xcodeproj"

        func buildableRef(_ targetName: String, indent: String) -> String {
            let t = targetsByName[targetName]!
            let tID = targetIDs[targetName]!
            let prodName = "\(t.effectiveProductName).\(t.role.productExtension)"
            return """
            \(indent)<BuildableReference
            \(indent)   BuildableIdentifier = "primary"
            \(indent)   BlueprintIdentifier = "\(tID)"
            \(indent)   BuildableName = "\(PlistCodec.xmlEscape(prodName))"
            \(indent)   BlueprintName = "\(PlistCodec.xmlEscape(t.name))"
            \(indent)   ReferencedContainer = "\(PlistCodec.xmlEscape(container))">
            \(indent)</BuildableReference>
            """
        }

        let buildEntries = scheme.buildTargets.compactMap { name -> String? in
            guard targetsByName[name] != nil else { return nil }
            return """
                     <BuildActionEntry
                        buildForTesting = "YES"
                        buildForRunning = "YES"
                        buildForProfiling = "YES"
                        buildForArchiving = "YES"
                        buildForAnalyzing = "YES">
            \(buildableRef(name, indent: "            "))
                     </BuildActionEntry>
            """
        }.joined(separator: "\n")

        let plansXML: String
        if scheme.testPlans.isEmpty {
            plansXML = ""
        } else {
            let refs = scheme.testPlans.map { plan in
                let defAttr = plan.isDefault ? "\n            default = \"YES\"" : ""
                return """
                         <TestPlanReference\(defAttr)
                            reference = "container:\(PlistCodec.xmlEscape(plan.path))">
                         </TestPlanReference>
                """
            }.joined(separator: "\n")
            plansXML = """
                  <TestPlans>
            \(refs)
                  </TestPlans>

            """
        }

        let macroXML: String
        if let launchName = scheme.launchTarget, targetsByName[launchName] != nil {
            macroXML = """
                  <MacroExpansion>
            \(buildableRef(launchName, indent: "         "))
                  </MacroExpansion>

            """
        } else {
            macroXML = ""
        }

        let parallelStr = scheme.parallelizable ? "YES" : "NO"
        let testablesXML = scheme.testTargets.compactMap { name -> String? in
            guard targetsByName[name] != nil else { return nil }
            return """
                     <TestableReference
                        skipped = "NO"
                        parallelizable = "\(parallelStr)">
            \(buildableRef(name, indent: "            "))
                     </TestableReference>
            """
        }.joined(separator: "\n")
        let testablesBody = testablesXML.isEmpty ? "" : "\n\(testablesXML)"

        let launchRunnableXML: String
        let profileRunnableXML: String
        if let launchName = scheme.launchTarget, targetsByName[launchName] != nil {
            launchRunnableXML = """
                  <BuildableProductRunnable
                     runnableDebuggingMode = "0">
            \(buildableRef(launchName, indent: "         "))
                  </BuildableProductRunnable>

            """
            profileRunnableXML = launchRunnableXML
        } else {
            launchRunnableXML = ""
            profileRunnableXML = ""
        }

        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Scheme
           LastUpgradeVersion = "1430"
           version = "1.7">
           <BuildAction
              parallelizeBuildables = "YES"
              buildImplicitDependencies = "YES"
              runPostActionsOnFailure = "NO">
              <BuildActionEntries>
        \(buildEntries)
              </BuildActionEntries>
           </BuildAction>
           <TestAction
              buildConfiguration = "Debug"
              selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
              selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
              shouldUseLaunchSchemeArgsEnv = "YES"
              onlyGenerateCoverageForSpecifiedTargets = "NO">
        \(plansXML)\(macroXML)      <Testables>\(testablesBody)
              </Testables>
              <CommandLineArguments>
              </CommandLineArguments>
           </TestAction>
           <LaunchAction
              buildConfiguration = "Debug"
              selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
              selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
              launchStyle = "0"
              useCustomWorkingDirectory = "NO"
              ignoresPersistentStateOnLaunch = "NO"
              debugDocumentVersioning = "YES"
              debugServiceExtension = "internal"
              allowLocationSimulation = "YES">
        \(launchRunnableXML)   </LaunchAction>
           <ProfileAction
              buildConfiguration = "Release"
              shouldUseLaunchSchemeArgsEnv = "YES"
              savedToolIdentifier = ""
              useCustomWorkingDirectory = "NO"
              debugDocumentVersioning = "YES">
        \(profileRunnableXML)   </ProfileAction>
           <AnalyzeAction
              buildConfiguration = "Debug">
           </AnalyzeAction>
           <ArchiveAction
              buildConfiguration = "Release"
              revealArchiveInOrganizer = "YES">
           </ArchiveAction>
        </Scheme>

        """
        return GeneratedArtifact(
            relativePath: "xcshareddata/xcschemes/\(scheme.name).xcscheme",
            contents: xml
        )
    }
}
