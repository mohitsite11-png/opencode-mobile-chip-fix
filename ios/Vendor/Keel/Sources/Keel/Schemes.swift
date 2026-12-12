import Foundation

public struct TestPlanRef: Sendable, Codable, Equatable, Hashable {
    public var path: String
    public var isDefault: Bool

    public init(_ path: String, default isDefault: Bool = false) {
        self.path = path
        self.isDefault = isDefault
    }
}

/// Default scheme attached to an `AppTarget` (for example `OpenCode.xcscheme`).
public struct AppSchemeSpec: Sendable, Codable, Equatable, Hashable {
    public var testTargets: [String]
    public var parallelizable: Bool
    public var testPlans: [TestPlanRef]

    public init(
        unitTests: [UnitTestTarget] = [],
        uiTests: [UITestTarget] = [],
        parallelizable: Bool = false,
        testPlans: [TestPlanRef] = []
    ) {
        self.testTargets = unitTests.map(\.ref.name) + uiTests.map(\.ref.name)
        self.parallelizable = parallelizable
        self.testPlans = testPlans
    }
}

/// Custom shared `.xcscheme` (for example `OpenCodeApprovals.xcscheme`).
public struct Scheme: Sendable, Codable, Equatable, Hashable {
    public var name: String
    public var buildTargets: [String]
    public var launchTarget: String?
    public var testTargets: [String]
    public var parallelizable: Bool
    public var testPlans: [TestPlanRef]

    public init(
        _ name: String,
        build: [any TargetConvertible],
        launch: AppTarget? = nil,
        unitTests: [UnitTestTarget] = [],
        uiTests: [UITestTarget] = [],
        parallelizable: Bool = false,
        testPlans: [TestPlanRef] = []
    ) {
        self.name = name
        self.buildTargets = build.map(\.spec.name)
        self.launchTarget = launch?.ref.name ?? build.first(where: { $0.spec.role == .application })?.spec.name
        self.testTargets = unitTests.map(\.ref.name) + uiTests.map(\.ref.name)
        self.parallelizable = parallelizable
        self.testPlans = testPlans
    }
}

/// Preserves `xcshareddata/xcodecloud/manifest.json` cleanly when `.xcodeproj` is gitignored.
public struct XcodeCloudManifest: Sendable, Codable, Equatable, Hashable {
    public struct CloudTarget: Sendable, Codable, Equatable, Hashable {
        public var id: String
        public var name: String

        public init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    public var id: String
    public var targets: [CloudTarget]

    public init(id: String, targets: [CloudTarget]) {
        self.id = id
        self.targets = targets
    }
}
