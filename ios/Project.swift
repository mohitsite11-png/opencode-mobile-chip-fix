import Keel

// MARK: - Environment & Shared Conventions

let hotReload = Env.flag("HOT_RELOAD")
/// `APP_STORE=1` builds the App Store variant (docs/releasing.md#app-store-build): the
/// `APP_STORE` compilation condition on the app, its extensions and unit tests (every
/// configuration, so Debug runs and tests see the same app), and no ScrawlKit. Unset on
/// `main` and in the TestFlight workflow, where nothing changes.
let appStore = Env.flag("APP_STORE")
let appStoreConditions: Settings = appStore ? .compilationConditions(["APP_STORE"]) : Settings([])

let platform = Platform.iOS("26.0")
let signing = Settings.signing(team: "5NZ4Q7NXJ4")
/// TestFlight builds stay on 9.0.0, far above any App Store version: Apple closes a version
/// to new uploads once the App Store approves it, and TestFlight has to keep uploading.
/// `appStoreVersion` is the App Store version in review or next to submit; raise it for
/// each App Store release (docs/releasing.md#versions).
let appStoreVersion = "1.0"
let versioning = Settings.version(marketing: appStore ? appStoreVersion : "9.0.0", build: 37)
let swift6Main = Settings.swift(.v6, defaultIsolation: .mainActor, approachableConcurrency: true)
let nonTestableDebug = Settings.set("ENABLE_TESTABILITY", false, in: .debug)

// Shared capability identifiers verified across the app and its extensions at `keel check` time.
let appGroup = AppGroup("group.ai.opencode.mobilecode")
let appKeychain = KeychainGroup("ai.opencode.mobilecode")
let controlsKeychain = KeychainGroup("ai.opencode.mobilecode.controls")
let notifyKeychain = KeychainGroup("ai.opencode.mobilecode.notification-keys")

// MARK: - Swift Packages

let tca = PackageRef(
    "ComposableArchitecture",
    url: "https://github.com/pointfreeco/swift-composable-architecture",
    .exact("1.26.2"),
    traits: ["ComposableArchitecture2Deprecations"]
)
let webRTC = PackageRef("WebRTC", url: "https://github.com/stasel/WebRTC", .exact("154.0.0"))
let swiftMath = PackageRef("SwiftMath", url: "https://github.com/mgriebling/SwiftMath", .exact("1.7.3"))
let scrawlKit = PackageRef("ScrawlKit", path: "Vendor/ScrawlKit")
let hotReloadKit = PackageRef(
    "HotReloadKit",
    path: Env.string("HOT_RELOAD_KIT_PATH", default: "../hot-reload-kit")
)

// MARK: - App Extensions

let openCodeShare = ExtensionTarget(
    "OpenCodeShare",
    kind: .share,
    platform: platform,
    bundleID: "ai.opencode.mobilecode.share",
    sharedSources: [
        "OpenCode/Core/AppGroup.swift",
        "OpenCode/Core/KeychainStorage.swift",
        "OpenCode/Core/ServerID.swift",
        "OpenCode/System/Share/ShareHandoff.swift",
        "OpenCode/System/Share/SharedImageEncoder.swift",
        "OpenCode/System/Share/ComposerFileStaging.swift",
        "OpenCode/System/Share/SharedItemLoader.swift",
        "OpenCode/Composer/AttachmentFileType.swift",
        "OpenCode/Server/OpenCodeServer.swift",
        "OpenCode/System/Share/ShareCredentials.swift",
        "OpenCode/System/Share/ShareSender.swift",
        "OpenCode/System/Share/ShareConversation.swift",
        "OpenCode/System/Share/ShareComposition.swift",
        "OpenCode/System/Share/ShareSuggestion.swift",
    ],
    entitlements: .file(
        "OpenCodeShare/OpenCodeShare.entitlements",
        asserting: [appGroup.capability]
    ),
    settings: signing <> versioning <> swift6Main <> nonTestableDebug <> appStoreConditions
)

let openCodeNotifications = ExtensionTarget(
    "OpenCodeNotifications",
    kind: .notificationService,
    platform: platform,
    bundleID: "ai.opencode.mobilecode.notifications",
    sharedSources: [
        "OpenCode/Core/AppGroup.swift",
        "OpenCode/System/Notifications/AppBadgeLedger.swift",
        "OpenCode/System/Notifications/NotificationCrypto.swift",
        "OpenCode/System/Notifications/NotificationKeyStore.swift",
        "OpenCode/System/Notifications/NotificationContent.swift",
    ],
    entitlements: .file(
        "OpenCodeNotifications/OpenCodeNotifications.entitlements",
        asserting: [
            appGroup.capability,
            notifyKeychain.capability,
            .communicationNotifications,
        ]
    ),
    settings: signing <> versioning <> .swift(.v6) <> nonTestableDebug <> appStoreConditions
)

let openCodeWidgets = ExtensionTarget(
    "OpenCodeWidgets",
    kind: .widgetKit,
    platform: platform,
    bundleID: "ai.opencode.mobilecode.widgets",
    sharedSources: [
        "OpenCode/Core/KeychainStorage.swift",
        "OpenCode/System/LiveActivity/VoiceCallActivity.swift",
        "OpenCode/System/Intents/SystemAction.swift",
        "OpenCode/System/Intents/ControlIntents.swift",
        "OpenCode/System/Intents/SystemEntities.swift",
        "OpenCode/System/Intents/SessionDirectory.swift",
        "OpenCode/System/LiveActivity/DictationActivity.swift",
        "OpenCode/System/LiveActivity/SessionActivity.swift",
    ],
    entitlements: .file(
        "OpenCodeWidgets/OpenCodeWidgets.entitlements",
        asserting: [controlsKeychain.capability]
    ),
    settings: signing
        <> versioning
        <> swift6Main
        <> nonTestableDebug
        <> .compilationConditions(["OPENCODE_WIDGETS"])
        <> appStoreConditions
)

// MARK: - Host Application

var openCode = AppTarget(
    "OpenCode",
    platform: platform,
    bundleID: "ai.opencode.mobilecode",
    sources: [
        .folder(
            "OpenCode",
            excludes: ["**/AGENTS.md", "**/*.generated.swift"] + (appStore ? ["Settings/WhatsNew/Entries"] : [])
        ),
        .generated("OpenCode/Settings/WhatsNew/WhatsNewList.generated.swift"),
        .resources("AppIcon.icon"),
        .resources("Vendor/Mermaid"),
    ],
    packages: [
        tca.product(),
        webRTC.product(),
        swiftMath.product(),
    ] + (appStore ? [] : [scrawlKit.product()]),
    embed: [openCodeShare, openCodeWidgets, openCodeNotifications],
    entitlements: .file(
        "OpenCode/OpenCode.entitlements",
        asserting: [
            appGroup.capability,
            appKeychain.capability,
            controlsKeychain.capability,
            notifyKeychain.capability,
            .associatedDomains(["applinks:opencode.ai"]),
            .pushNotifications,
            .communicationNotifications,
        ]
    ),
    settings: signing
        <> versioning
        <> .swift(.v6, defaultIsolation: .mainActor, approachableConcurrency: true, opaqueTypeErasure: true)
        <> .appIcon("AppIcon")
        <> .bridgingHeader("OpenCode/OpenCode-Bridging-Header.h")
        <> appStoreConditions
        <> .set("ENABLE_DEBUG_DYLIB", false)
        <> .set("ENABLE_USER_SCRIPT_SANDBOXING", false)
        <> .set("NOTIFY_RELAY_URL", "https://opencode-notify-relay.anomalyco.workers.dev")
        // Send Feedback's publishable report key (docs/drawer-and-settings.md#send-feedback): it
        // can only send feedback to this app. Rotate it here; without it the app offers no form.
        <> .set("BELLHOP_REPORT_KEY", "bh_pub_3f743ccc1a4dbf282314bf82ef0f3a96e72eb76d032f27e59916d1b4e69a8030")
        <> .set("INFOPLIST_FILE", "$(DERIVED_FILE_DIR)/Staged-Info.plist", in: .debug)
        <> .swiftFlags([
            "-Xfrontend", "-warn-long-function-bodies=500",
            "-Xfrontend", "-warn-long-expression-type-checking=500",
        ], in: .debug),
    preBuildScripts: [
        BuildScript(
            "Register items",
            outputs: [
                "$(SRCROOT)/OpenCode/Settings/WhatsNew/WhatsNewList.generated.swift",
            ],
            script: "cd \"$SRCROOT\" && /usr/bin/python3 scripts/registries.py\n"
        ),
        BuildScript(
            "Stage Debug Info.plist",
            outputs: [
                "$(DERIVED_FILE_DIR)/Staged-Info.plist",
                "$(DERIVED_FILE_DIR)/post-build-trigger",
            ],
            script: #"""
                mkdir -p "$DERIVED_FILE_DIR"
                out="$DERIVED_FILE_DIR/Staged-Info.plist"
                # The post-build phases depend on this file: it changes on every non-Debug build,
                # so they run every time there as before, and stays put in Debug, so no-op Debug
                # builds skip them.
                trigger="$DERIVED_FILE_DIR/post-build-trigger"
                if [ "$CONFIGURATION" != "Debug" ]; then
                  [ -f "$out" ] || cp "$SRCROOT/OpenCode/Info.plist" "$out"
                  uuidgen > "$trigger" || exit $?
                  exit 0
                fi
                [ -f "$trigger" ] || echo debug > "$trigger"
                cd "$SRCROOT"
                head_sha=$(git rev-parse HEAD 2>/dev/null || echo unknown)
                # Cache version.sh by HEAD and the script's own contents; a shallow clone
                # computes the baseline version, so it never caches.
                script_hash=$(shasum scripts/version.sh 2>/dev/null | cut -c1-12)
                vcache="$DERIVED_FILE_DIR/opencode-version-$head_sha-$script_hash"
                if [ "$(git rev-parse --is-shallow-repository 2>/dev/null)" = "true" ]; then
                  version=$(scripts/version.sh 2>/dev/null) || version=""
                elif [ -f "$vcache" ]; then
                  version=$(cat "$vcache")
                elif version=$(scripts/version.sh 2>/dev/null) && [ -n "$version" ]; then
                  rm -f "$DERIVED_FILE_DIR"/opencode-version-*
                  printf '%s' "$version" > "$vcache"
                else
                  version=""
                fi
                commit=$(git rev-parse --short=7 HEAD 2>/dev/null || echo unknown)
                if ! git diff --quiet HEAD -- 2>/dev/null; then commit="$commit+"; fi
                tmp="$out.tmp.$$"
                cp "$SRCROOT/OpenCode/Info.plist" "$tmp"
                if [ -n "$version" ]; then
                  /usr/libexec/PlistBuddy -c "Delete :OpenCodeVersion" "$tmp" 2>/dev/null || true
                  /usr/libexec/PlistBuddy -c "Add :OpenCodeVersion string $version" "$tmp"
                fi
                /usr/libexec/PlistBuddy -c "Delete :OpenCodeCommit" "$tmp" 2>/dev/null || true
                /usr/libexec/PlistBuddy -c "Add :OpenCodeCommit string $commit" "$tmp"
                if [ -f "$out" ] && cmp -s "$tmp" "$out"; then
                  rm -f "$tmp"
                else
                  mv -f "$tmp" "$out"
                fi

                """#
        ),
    ],
    postBuildScripts: [
        BuildScript(
            "Stamp version",
            basedOnDependencyAnalysis: true,
            inputs: [
                "$(TARGET_BUILD_DIR)/$(INFOPLIST_PATH)",
                "$(DERIVED_FILE_DIR)/post-build-trigger",
            ],
            outputs: [
                "$(DERIVED_FILE_DIR)/stamp-version.stamp",
            ],
            script: #"""
                # Debug stamps the staged Info.plist before the build ("Stage Debug Info.plist");
                # editing the built plist here would make every Debug build re-sign the app.
                stamp="$DERIVED_FILE_DIR/stamp-version.stamp"
                mkdir -p "$DERIVED_FILE_DIR"
                if [ "$CONFIGURATION" = "Debug" ]; then touch "$stamp"; exit 0; fi
                (
                plist="$TARGET_BUILD_DIR/$INFOPLIST_PATH"
                cd "$SRCROOT"
                if version=$(scripts/version.sh 2>/dev/null); then
                  /usr/libexec/PlistBuddy -c "Delete :OpenCodeVersion" "$plist" 2>/dev/null || true
                  /usr/libexec/PlistBuddy -c "Add :OpenCodeVersion string $version" "$plist"
                fi
                commit=$(git rev-parse --short=7 HEAD 2>/dev/null || echo unknown)
                if ! git diff --quiet HEAD -- 2>/dev/null; then commit="$commit+"; fi
                /usr/libexec/PlistBuddy -c "Delete :OpenCodeCommit" "$plist" 2>/dev/null || true
                /usr/libexec/PlistBuddy -c "Add :OpenCodeCommit string $commit" "$plist"
                ) || exit $?
                touch "$stamp"

                """#
        ),
        BuildScript(
            "Keep only Latin Modern math",
            basedOnDependencyAnalysis: true,
            inputs: [
                "$(TARGET_BUILD_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)/SwiftMath_SwiftMath.bundle/Info.plist",
                "$(DERIVED_FILE_DIR)/post-build-trigger",
            ],
            outputs: [
                "$(DERIVED_FILE_DIR)/keep-latin-modern-math.stamp",
            ],
            script: #"""
                # Debug keeps the unused fonts: deleting them after the copy made Xcode re-copy
                # the bundle on every Debug build. Release prunes them on every build as before
                # (the trigger input changes on every non-Debug build).
                stamp="$DERIVED_FILE_DIR/keep-latin-modern-math.stamp"
                mkdir -p "$DERIVED_FILE_DIR"
                if [ "$CONFIGURATION" = "Debug" ]; then touch "$stamp"; exit 0; fi
                (
                bundle="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/SwiftMath_SwiftMath.bundle"
                if [ -d "$bundle/mathFonts.bundle" ]; then
                  find "$bundle/mathFonts.bundle" -maxdepth 1 -type f ! -name 'latinmodern-math.otf' ! -name 'latinmodern-math.plist' ! -name 'GUST-FONT-LICENSE.txt' ! -name 'LICENSE' ! -name 'OFL.txt' -delete
                  rm -rf "$bundle/_CodeSignature"
                fi
                ) || exit $?
                touch "$stamp"

                """#
        ),
    ]
)

// Monoidal HotReloadKit overlay (`HOT_RELOAD=true`): appends flags cleanly without clobbering `-warn-long-function-bodies=500`.
if hotReload {
    openCode.spec.packages.append(hotReloadKit.product("HotReloadUI", link: false))
    openCode.spec.settings = openCode.spec.settings
        <> .swiftFlags(["-Xfrontend", "-enable-private-imports"])
        <> .swiftFlags(["-Xfrontend", "-enable-implicit-dynamic", "-Xfrontend", "-enable-private-imports"], in: .debug)
        <> .linkerFlags([
            "$(BUILT_PRODUCTS_DIR)/HotReloadUI.o",
            "$(BUILT_PRODUCTS_DIR)/HotReloadRuntime.o",
            "$(BUILT_PRODUCTS_DIR)/HotReloadProtocol.o",
            "-Xlinker", "-export_dynamic",
        ], in: .debug)
}

// MARK: - Test Bundles & Schemes

/// Suites for what the App Store build compiles out (Scrawl, Developer Mode traces, the
/// Developer page, tuning, the screen-request tool), left out of its unit tests.
let appStoreExcludedTests = [
    "ScrawlMicrophoneTests.swift", "TraceTests.swift", "DiagnosticsViewTests.swift", "TuningTests.swift",
    "ClientToolsTests.swift", "VoiceOpenLinkTests.swift", "VoiceScreenRequestTests.swift", "VoiceCallRowsTests.swift",
]

let openCodeTests = UnitTestTarget(
    "OpenCodeTests",
    testing: openCode,
    sources: [
        .folder("OpenCodeTests", excludes: ["**/AGENTS.md"] + (appStore ? appStoreExcludedTests : [])),
    ],
    settings: swift6Main <> nonTestableDebug <> appStoreConditions
)

let openCodeUITests = UITestTarget(
    "OpenCodeUITests",
    testing: openCode,
    bundleID: "ai.opencode.mobilecode.uitests",
    sources: [
        .folder("OpenCodeUITests"),
        .generated("OpenCode/Settings/WhatsNew/WhatsNewList.generated.swift"),
    ],
    sharedSources: [
        "OpenCode/Settings/WhatsNew/WhatsNewEntries.swift",
        "OpenCode/Settings/WhatsNew/Entries",
        "OpenCode/Transcript/MotionAudit.swift",
    ],
    settings: .swift(.v6) <> nonTestableDebug
)

let openCodeScheme = Scheme(
    "OpenCode",
    build: [openCode],
    launch: openCode,
    unitTests: [openCodeTests],
    testPlans: [.init("TestPlans/Unit.xctestplan", default: true)]
)

let openCodeApprovalsScheme = Scheme(
    "OpenCodeApprovals",
    build: [openCode],
    launch: openCode,
    uiTests: [openCodeUITests],
    testPlans: [
        .init("TestPlans/All.xctestplan", default: true),
        .init("TestPlans/Smoke.xctestplan"),
        .init("TestPlans/Transcript.xctestplan"),
        .init("TestPlans/Composer.xctestplan"),
        .init("TestPlans/Drawer.xctestplan"),
        .init("TestPlans/Voice.xctestplan"),
        .init("TestPlans/Media.xctestplan"),
        .init("TestPlans/Settings.xctestplan"),
        .init("TestPlans/Full.xctestplan"),
        .init("TestPlans/Motion.xctestplan"),
    ]
)

keelExport(
    Project(
        "OpenCode",
        bundleIDPrefix: "ai.opencode",
        defaultPlatform: platform,
        fileGroups: ["TestPlans"],
        projectSettings: Settings.set("ENABLE_DEBUG_DYLIB", false, in: .debug)
            <> .set("ENABLE_PREVIEWS", false, in: .debug)
            <> .set("EXCLUDED_ARCHS[sdk=iphonesimulator*]", "x86_64", in: .debug)
            <> .set("SWIFT_OBJC_INTERFACE_HEADER_NAME", "", in: .debug)
            <> .set("SWIFT_INSTALL_OBJC_HEADER", false, in: .debug)
            <> .set("ASSETCATALOG_COMPILER_GENERATE_ASSET_SYMBOLS", false, in: .debug)
            <> .set("STRING_CATALOG_GENERATE_SYMBOLS", false, in: .debug)
            <> .set("ASSETCATALOG_COMPILER_OPTIMIZATION", "time", in: .debug)
            <> .set("DONT_RUN_SWIFT_STDLIB_TOOL", true, in: .debug)
            <> .set("EAGER_COMPILATION_ALLOW_SCRIPTS", true, in: .debug)
            <> .set("EAGER_LINKING", true, in: .debug),
        targets: [
            openCode,
            openCodeShare,
            openCodeNotifications,
            openCodeWidgets,
            openCodeTests,
            openCodeUITests,
        ],
        schemes: [openCodeScheme, openCodeApprovalsScheme],
        xcodeCloud: XcodeCloudManifest(
            id: "afedb38f-0de5-4aaf-b0fe-8d905c84688d",
            targets: [
                .init(id: "ec473d27-e5be-406a-89a4-c629b223702e", name: "OpenCode"),
            ]
        )
    )
)
