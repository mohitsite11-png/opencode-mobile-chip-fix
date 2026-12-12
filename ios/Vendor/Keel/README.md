# Keel

A small, principled, Simon Peyton Jones–inspired declarative Xcode project compiler.

`Keel` replaces committed `.xcodeproj` bundles and untyped YAML templates with a pure, typed Swift 6 algebra (`Project.swift`) that lowers deterministically to `.xcodeproj` as a gitignored build artifact.

## Design Principles

1. **`.xcodeproj` is a build artifact, never source of truth.** Adding, moving, or deleting a `.swift`, `.metal`, `.xcassets`, or `.caf` file inside a target folder never touches `Project.swift` or any shared git-tracked file.
2. **Phantom-typed target graph (`TargetRef<Kind>`).** `AppTarget`, `ExtensionTarget`, `UnitTestTarget`, `UITestTarget`, and `FrameworkTarget` carry compile-time kinds: embedding a test bundle as an extension or hosting UI tests in an extension fails in `swiftc` before generation runs.
3. **Monoidal `Settings` and `Capabilities` (`<>`).** Flag settings (`OTHER_SWIFT_FLAGS`, `OTHER_LDFLAGS`, `SWIFT_ACTIVE_COMPILATION_CONDITIONS`, `LD_RUNPATH_SEARCH_PATHS`) concatenate algebraically while preserving `-Xfrontend` flag pairs and `$(inherited)`. Conflicting scalar settings surface provenance diagnostics unless overridden explicitly (`override: true`).
4. **Total static validation before `xcodebuild`.** `keel check` verifies extension bundle-ID nesting (`<host>.<ext>`), `NSExtensionPointIdentifier`, unembedded extensions, `INFOPLIST_KEY_*` silent-ignore bugs with custom `Info.plist`s, `$(APNS_ENVIRONMENT)` build-setting completeness, `GeneratedSource` production by `preBuildScripts.outputs`, and `.entitlements` drift against shared `AppGroup` / `KeychainGroup` values.
5. **Two-stage evaluation (`~2 ms` staleness check).** `Project.swift` evaluates to a pure `Project` IR cached by `(SHA256(Project.swift), recordedEnv)`. When source files are added or deleted without editing `Project.swift`, `keel ensure` skips `swiftc` completely and refreshes `.xcodeproj` from cached IR in `~10 ms`. When nothing changed, `keel ensure` exits in `~2 ms` without touching a single file.
6. **Zero external dependencies.** Built purely on `Foundation` and `CryptoKit`—no `XcodeProj`, no `Yams`, no Homebrew formula required on Xcode Cloud or remote workers.

## Example (`Project.swift`)

```swift
import Keel

let appGroup = AppGroup("group.ai.opencode.mobilecode")
let signing  = Settings.signing(team: "5NZ4Q7NXJ4")
let versions = Settings.version(marketing: "0.1.0", build: 37)
let swift6   = Settings.swift(.v6, defaultIsolation: .mainActor, approachableConcurrency: true)

let tca = PackageRef(
    "ComposableArchitecture",
    url: "https://github.com/pointfreeco/swift-composable-architecture",
    .exact("1.26.2"),
    traits: ["ComposableArchitecture2Deprecations"]
)

let share = ExtensionTarget(
    "OpenCodeShare",
    kind: .share,
    platform: .iOS("26.0"),
    bundleID: "ai.opencode.mobilecode.share",
    sharedSources: ["OpenCode/Core/AppGroup.swift"],
    entitlements: .file("OpenCodeShare/OpenCodeShare.entitlements", asserting: [appGroup.capability]),
    settings: signing <> versions <> swift6
)

let app = AppTarget(
    "OpenCode",
    platform: .iOS("26.0"),
    bundleID: "ai.opencode.mobilecode",
    packages: [tca.product("ComposableArchitecture")],
    embed: [share],
    entitlements: .file("OpenCode/OpenCode.entitlements", asserting: [appGroup.capability, .pushNotifications]),
    settings: signing <> versions <> swift6
)

let unitTests = UnitTestTarget("OpenCodeTests", testing: app, settings: swift6)

keelExport(
    Project(
        "OpenCode",
        bundleIDPrefix: "ai.opencode",
        defaultPlatform: .iOS("26.0"),
        targets: [app, share, unitTests]
    )
)
```

## CLI

```sh
keel ensure                 # ~2ms staleness check; regenerate only if stale
keel generate               # Evaluate Project.swift, validate, and materialize .xcodeproj
keel check                  # Validate Project.swift + plists + entitlements + paths
keel migrate project.yml    # Convert XcodeGen project.yml (+ conditional includes) to Project.swift
keel target-id OpenCode     # Print deterministic 24-hex PBXNativeTarget UUID
keel dump-ir                # Print canonical evaluated Project IR JSON
```
