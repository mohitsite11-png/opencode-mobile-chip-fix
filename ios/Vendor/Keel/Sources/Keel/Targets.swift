import Foundation

// MARK: - Phantom Target Kinds

public enum AppKind: Sendable {}
public enum ExtensionKind: Sendable {}
public enum UnitTestKind: Sendable {}
public enum UITestKind: Sendable {}
public enum FrameworkKind: Sendable {}

/// Phantom-typed target reference: makes invalid cross-target wiring (such as embedding a test
/// bundle into `Embed Foundation Extensions` or hosting UI tests in an app extension) a
/// Swift compile-time type error!
public struct TargetRef<Kind>: Sendable, Equatable, Hashable {
    public let name: String

    public init(_ name: String) {
        self.name = name
    }
}

public enum TargetRole: String, Sendable, Codable, Equatable, Hashable {
    case application
    case appExtension
    case unitTest
    case uiTest
    case framework

    public var productType: String {
        switch self {
        case .application: "com.apple.product-type.application"
        case .appExtension: "com.apple.product-type.app-extension"
        case .unitTest: "com.apple.product-type.bundle.unit-test"
        case .uiTest: "com.apple.product-type.bundle.ui-testing"
        case .framework: "com.apple.product-type.framework"
        }
    }

    public var productExtension: String {
        switch self {
        case .application: "app"
        case .appExtension: "appex"
        case .unitTest, .uiTest: "xctest"
        case .framework: "framework"
        }
    }

    public var wrapperFileType: String {
        switch self {
        case .application: "wrapper.application"
        case .appExtension: "wrapper.app-extension"
        case .unitTest, .uiTest: "wrapper.cfbundle"
        case .framework: "wrapper.framework"
        }
    }
}

/// Canonical serializable target IR.
public struct TargetSpec: Sendable, Codable, Equatable, Hashable {
    public var name: String
    public var role: TargetRole
    public var platform: Platform
    public var bundleID: String?
    public var sources: [SourceQuery]
    public var packages: [PackageProduct]
    public var sdkFrameworks: [SDKFramework]
    public var embeddedExtensions: [String]
    public var targetDependencies: [String]
    public var hostApp: String?
    public var infoPlist: InfoPlistSpec
    public var entitlements: EntitlementsSpec
    public var settings: Settings
    public var preBuildScripts: [BuildScript]
    public var postBuildScripts: [BuildScript]
    public var defaultScheme: AppSchemeSpec?

    public var effectiveProductName: String {
        for assignment in settings.assignments.reversed()
            where assignment.scope == nil && assignment.key == "PRODUCT_NAME"
        {
            if case let .string(s) = assignment.value, !s.isEmpty, s != "$(TARGET_NAME)" {
                return s
            }
        }
        return name
    }

    public var effectiveExecutableName: String {
        for assignment in settings.assignments.reversed()
            where assignment.scope == nil && assignment.key == "EXECUTABLE_NAME"
        {
            if case let .string(s) = assignment.value, !s.isEmpty, s != "$(EXECUTABLE_NAME)" {
                return s
            }
        }
        return effectiveProductName
    }

    public init(
        name: String,
        role: TargetRole,
        platform: Platform,
        bundleID: String?,
        sources: [SourceQuery],
        packages: [PackageProduct] = [],
        sdkFrameworks: [SDKFramework] = [],
        embeddedExtensions: [String] = [],
        targetDependencies: [String] = [],
        hostApp: String? = nil,
        infoPlist: InfoPlistSpec,
        entitlements: EntitlementsSpec = .none,
        settings: Settings = .empty,
        preBuildScripts: [BuildScript] = [],
        postBuildScripts: [BuildScript] = [],
        defaultScheme: AppSchemeSpec? = nil
    ) {
        self.name = name
        self.role = role
        self.platform = platform
        self.bundleID = bundleID
        self.sources = sources
        self.packages = packages
        self.sdkFrameworks = sdkFrameworks
        self.embeddedExtensions = embeddedExtensions
        self.targetDependencies = targetDependencies
        self.hostApp = hostApp
        self.infoPlist = infoPlist
        self.entitlements = entitlements
        self.settings = settings
        self.preBuildScripts = preBuildScripts
        self.postBuildScripts = postBuildScripts
        self.defaultScheme = defaultScheme
    }
}

public protocol TargetConvertible: Sendable {
    var spec: TargetSpec { get }
}

extension TargetSpec: TargetConvertible {
    public var spec: TargetSpec { self }
}

// MARK: - Typed Target Constructors

public struct AppTarget: TargetConvertible, Sendable, Equatable {
    public let ref: TargetRef<AppKind>
    public let bundleID: String
    public let platform: Platform
    public var spec: TargetSpec

    public init(
        _ name: String,
        platform: Platform,
        bundleID: String,
        sources: [SourceQuery]? = nil,
        packages: [PackageProduct] = [],
        sdkFrameworks: [SDKFramework] = [],
        embed extensions: [ExtensionTarget] = [],
        dependencies: [FrameworkTarget] = [],
        infoPlist: InfoPlistSpec? = nil,
        entitlements: EntitlementsSpec = .none,
        settings: Settings = .empty,
        preBuildScripts: [BuildScript] = [],
        postBuildScripts: [BuildScript] = [],
        scheme: AppSchemeSpec? = nil
    ) {
        self.ref = TargetRef(name)
        self.bundleID = bundleID
        self.platform = platform
        let resolvedSources = sources ?? [.folder(name)]
        let resolvedPlist = infoPlist ?? .file("\(name)/Info.plist")
        self.spec = TargetSpec(
            name: name,
            role: .application,
            platform: platform,
            bundleID: bundleID,
            sources: resolvedSources,
            packages: packages,
            sdkFrameworks: sdkFrameworks,
            embeddedExtensions: extensions.map(\.ref.name),
            targetDependencies: extensions.map(\.ref.name) + dependencies.map(\.ref.name),
            infoPlist: resolvedPlist,
            entitlements: entitlements,
            settings: settings,
            preBuildScripts: preBuildScripts,
            postBuildScripts: postBuildScripts,
            defaultScheme: scheme
        )
    }
}

/// Standard Apple extension kinds for clarity & future capability checks.
public enum ExtensionPoint: String, Sendable, Codable, Equatable, Hashable {
    case share = "com.apple.share-services"
    case widgetKit = "com.apple.widgetkit-extension"
    case notificationService = "com.apple.usernotifications.service"
    case keyboard = "com.apple.keyboard-service"
    case intents = "com.apple.intents-service"
    case custom = ""
}

public struct ExtensionTarget: TargetConvertible, Sendable, Equatable {
    public let ref: TargetRef<ExtensionKind>
    public let kind: ExtensionPoint
    public var spec: TargetSpec

    public init(
        _ name: String,
        kind: ExtensionPoint = .custom,
        platform: Platform,
        bundleID: String,
        sources: [SourceQuery]? = nil,
        sharedSources: [String] = [],
        packages: [PackageProduct] = [],
        sdkFrameworks: [SDKFramework] = [],
        infoPlist: InfoPlistSpec? = nil,
        entitlements: EntitlementsSpec = .none,
        settings: Settings = .empty,
        preBuildScripts: [BuildScript] = [],
        postBuildScripts: [BuildScript] = []
    ) {
        self.ref = TargetRef(name)
        self.kind = kind
        let baseSources = sources ?? [.folder(name)]
        let allSources = baseSources + SourceQuery.shared(sharedSources)
        let resolvedPlist = infoPlist ?? .file("\(name)/Info.plist")
        self.spec = TargetSpec(
            name: name,
            role: .appExtension,
            platform: platform,
            bundleID: bundleID,
            sources: allSources,
            packages: packages,
            sdkFrameworks: sdkFrameworks,
            infoPlist: resolvedPlist,
            entitlements: entitlements,
            settings: settings,
            preBuildScripts: preBuildScripts,
            postBuildScripts: postBuildScripts
        )
    }
}

public struct UnitTestTarget: TargetConvertible, Sendable, Equatable {
    public let ref: TargetRef<UnitTestKind>
    public var spec: TargetSpec

    public init(
        _ name: String,
        testing host: AppTarget,
        bundleID: String? = nil,
        sources: [SourceQuery]? = nil,
        sharedSources: [String] = [],
        packages: [PackageProduct] = [],
        sdkFrameworks: [SDKFramework] = [],
        settings: Settings = .empty
    ) {
        self.ref = TargetRef(name)
        let baseSources = sources ?? [.folder(name)]
        self.spec = TargetSpec(
            name: name,
            role: .unitTest,
            platform: host.platform,
            bundleID: bundleID,
            sources: baseSources + SourceQuery.shared(sharedSources),
            packages: packages,
            sdkFrameworks: sdkFrameworks,
            targetDependencies: [host.ref.name],
            hostApp: host.ref.name,
            infoPlist: .synthesized,
            entitlements: .none,
            settings: settings
        )
    }
}

public struct UITestTarget: TargetConvertible, Sendable, Equatable {
    public let ref: TargetRef<UITestKind>
    public var spec: TargetSpec

    public init(
        _ name: String,
        testing host: AppTarget,
        bundleID: String? = nil,
        sources: [SourceQuery]? = nil,
        sharedSources: [String] = [],
        packages: [PackageProduct] = [],
        sdkFrameworks: [SDKFramework] = [],
        settings: Settings = .empty
    ) {
        self.ref = TargetRef(name)
        let baseSources = sources ?? [.folder(name)]
        self.spec = TargetSpec(
            name: name,
            role: .uiTest,
            platform: host.platform,
            bundleID: bundleID,
            sources: baseSources + SourceQuery.shared(sharedSources),
            packages: packages,
            sdkFrameworks: sdkFrameworks,
            targetDependencies: [host.ref.name],
            hostApp: host.ref.name,
            infoPlist: .synthesized,
            entitlements: .none,
            settings: settings
        )
    }
}

public struct FrameworkTarget: TargetConvertible, Sendable, Equatable {
    public let ref: TargetRef<FrameworkKind>
    public var spec: TargetSpec

    public init(
        _ name: String,
        platform: Platform,
        bundleID: String,
        sources: [SourceQuery]? = nil,
        packages: [PackageProduct] = [],
        sdkFrameworks: [SDKFramework] = [],
        infoPlist: InfoPlistSpec = .synthesized,
        settings: Settings = .empty
    ) {
        self.ref = TargetRef(name)
        self.spec = TargetSpec(
            name: name,
            role: .framework,
            platform: platform,
            bundleID: bundleID,
            sources: sources ?? [.folder(name)],
            packages: packages,
            sdkFrameworks: sdkFrameworks,
            infoPlist: infoPlist,
            settings: settings
        )
    }
}
