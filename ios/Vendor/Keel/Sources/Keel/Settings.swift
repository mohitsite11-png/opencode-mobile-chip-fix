import Foundation

infix operator <>: AdditionPrecedence

/// A typed Xcode build setting value.
public enum SettingValue: Sendable, Codable, Equatable, Hashable {
    case string(String)
    case bool(Bool)
    case list([String])

    public var pbxScalarOrList: PBXSettingValue {
        switch self {
        case let .string(s): .scalar(s)
        case let .bool(b): .scalar(b ? "YES" : "NO")
        case let .list(items): .array(items)
        }
    }
}

public enum PBXSettingValue: Sendable, Codable, Equatable, Hashable {
    case scalar(String)
    case array([String])
}

/// How two `Settings` values combine when they touch the same build setting key.
public enum MergePolicy: String, Sendable, Codable, Equatable, Hashable {
    /// Distinct scalar values record a conflict diagnostic unless overridden explicitly.
    case strictScalar
    /// Explicit override: replaces any prior value on this key without conflict.
    case overrideScalar
    /// Monoidal token concatenation (preserving `$(inherited)` at the front, deduplicating exact repeats in order).
    case appendSpaceSeparated
    /// Monoidal list concatenation (preserving `$(inherited)` at the front, deduplicating in order).
    case appendList
}

public struct SettingAssignment: Sendable, Codable, Equatable, Hashable {
    public var scope: BuildConfig? // nil == base (applies to every configuration unless refined)
    public var key: String
    public var value: SettingValue
    public var policy: MergePolicy
    public var origin: String

    public init(
        scope: BuildConfig? = nil,
        key: String,
        value: SettingValue,
        policy: MergePolicy? = nil,
        origin: String = "Settings"
    ) {
        self.scope = scope
        self.key = key
        self.value = value
        self.policy = policy ?? Self.defaultPolicy(for: key, value: value)
        self.origin = origin
    }

    public static func defaultPolicy(for key: String, value: SettingValue) -> MergePolicy {
        if SpaceSeparatedFlagKeys.contains(key) {
            return .appendSpaceSeparated
        }
        if case .list = value {
            return .appendList
        }
        if ArraySettingKeys.contains(key) {
            return .appendList
        }
        return .strictScalar
    }
}

public let SpaceSeparatedFlagKeys: Set<String> = [
    "OTHER_SWIFT_FLAGS",
    "OTHER_LDFLAGS",
    "OTHER_CFLAGS",
    "SWIFT_ACTIVE_COMPILATION_CONDITIONS",
]

public let ArraySettingKeys: Set<String> = [
    "LD_RUNPATH_SEARCH_PATHS",
    "GCC_PREPROCESSOR_DEFINITIONS",
    "HEADER_SEARCH_PATHS",
    "FRAMEWORK_SEARCH_PATHS",
    "LIBRARY_SEARCH_PATHS",
]

/// Monoidal Xcode build settings.
///
/// Laws:
/// - Left identity:  `Settings.empty <> x == x`
/// - Right identity: `x <> Settings.empty == x`
/// - Associativity:  `(a <> b) <> c == a <> (b <> c)`
///
/// Unlike untyped YAML dictionaries (where overlaying `OTHER_SWIFT_FLAGS` silently drops
/// earlier flags), `Settings` concatenates flag/search-path settings monoidally and records
/// provenance on scalar settings so accidental clobbers surface as actionable diagnostics.
public struct Settings: Sendable, Codable, Equatable, Hashable {
    public var assignments: [SettingAssignment]

    public init(_ assignments: [SettingAssignment] = []) {
        self.assignments = assignments
    }

    public static let empty = Settings()

    public static func <> (lhs: Settings, rhs: Settings) -> Settings {
        Settings(lhs.assignments + rhs.assignments)
    }

    public static func + (lhs: Settings, rhs: Settings) -> Settings {
        lhs <> rhs
    }

    // MARK: - Ergonomic Combinators

    public static func signing(
        team: String,
        style: SigningStyle = .automatic,
        identity: String? = nil,
        origin: String = "signing"
    ) -> Settings {
        var items: [SettingAssignment] = [
            SettingAssignment(key: "DEVELOPMENT_TEAM", value: .string(team), origin: origin),
            SettingAssignment(key: "CODE_SIGN_STYLE", value: .string(style.rawValue), origin: origin),
        ]
        if let identity {
            items.append(SettingAssignment(key: "CODE_SIGN_IDENTITY", value: .string(identity), origin: origin))
        }
        return Settings(items)
    }

    public static func version(
        marketing: String,
        build: Int,
        origin: String = "version"
    ) -> Settings {
        Settings([
            SettingAssignment(key: "MARKETING_VERSION", value: .string(marketing), origin: origin),
            SettingAssignment(key: "CURRENT_PROJECT_VERSION", value: .string(String(build)), origin: origin),
        ])
    }

    public static func version(
        marketing: String,
        build: String,
        origin: String = "version"
    ) -> Settings {
        Settings([
            SettingAssignment(key: "MARKETING_VERSION", value: .string(marketing), origin: origin),
            SettingAssignment(key: "CURRENT_PROJECT_VERSION", value: .string(build), origin: origin),
        ])
    }

    public static func swift(
        _ version: SwiftVersion = .v6,
        defaultIsolation: DefaultActorIsolation? = nil,
        approachableConcurrency: Bool = false,
        opaqueTypeErasure: Bool = false,
        origin: String = "swift"
    ) -> Settings {
        var items: [SettingAssignment] = [
            SettingAssignment(key: "SWIFT_VERSION", value: .string(version.rawValue), origin: origin),
        ]
        if let defaultIsolation {
            items.append(
                SettingAssignment(
                    key: "SWIFT_DEFAULT_ACTOR_ISOLATION",
                    value: .string(defaultIsolation.rawValue),
                    origin: origin
                )
            )
        }
        if approachableConcurrency {
            items.append(
                SettingAssignment(
                    key: "SWIFT_APPROACHABLE_CONCURRENCY",
                    value: .bool(true),
                    origin: origin
                )
            )
        }
        if opaqueTypeErasure {
            items.append(
                SettingAssignment(
                    key: "SWIFT_ENABLE_OPAQUE_TYPE_ERASURE",
                    value: .bool(true),
                    origin: origin
                )
            )
        }
        return Settings(items)
    }

    public static func swiftFlags(
        _ flags: [String],
        in config: BuildConfig? = nil,
        origin: String = "swiftFlags"
    ) -> Settings {
        let joined = (["$(inherited)"] + flags).joined(separator: " ")
        return Settings([
            SettingAssignment(
                scope: config,
                key: "OTHER_SWIFT_FLAGS",
                value: .string(joined),
                policy: .appendSpaceSeparated,
                origin: origin
            ),
        ])
    }

    public static func linkerFlags(
        _ flags: [String],
        in config: BuildConfig? = nil,
        origin: String = "linkerFlags"
    ) -> Settings {
        let joined = (["$(inherited)"] + flags).joined(separator: " ")
        return Settings([
            SettingAssignment(
                scope: config,
                key: "OTHER_LDFLAGS",
                value: .string(joined),
                policy: .appendSpaceSeparated,
                origin: origin
            ),
        ])
    }

    public static func compilationConditions(
        _ conditions: [String],
        in config: BuildConfig? = nil,
        origin: String = "compilationConditions"
    ) -> Settings {
        let joined = (["$(inherited)"] + conditions).joined(separator: " ")
        return Settings([
            SettingAssignment(
                scope: config,
                key: "SWIFT_ACTIVE_COMPILATION_CONDITIONS",
                value: .string(joined),
                policy: .appendSpaceSeparated,
                origin: origin
            ),
        ])
    }

    public static func bridgingHeader(_ path: String, origin: String = "bridgingHeader") -> Settings {
        Settings([
            SettingAssignment(key: "SWIFT_OBJC_BRIDGING_HEADER", value: .string(path), origin: origin),
        ])
    }

    public static func appIcon(_ name: String, origin: String = "appIcon") -> Settings {
        Settings([
            SettingAssignment(key: "ASSETCATALOG_COMPILER_APPICON_NAME", value: .string(name), origin: origin),
        ])
    }

    public static func set(
        _ key: String,
        _ value: String,
        in config: BuildConfig? = nil,
        override: Bool = false,
        origin: String = "set"
    ) -> Settings {
        let sv = SettingValue.string(value)
        let policy: MergePolicy = override ? .overrideScalar : SettingAssignment.defaultPolicy(for: key, value: sv)
        return Settings([SettingAssignment(scope: config, key: key, value: sv, policy: policy, origin: origin)])
    }

    public static func set(
        _ key: String,
        _ value: Bool,
        in config: BuildConfig? = nil,
        override: Bool = false,
        origin: String = "set"
    ) -> Settings {
        let sv = SettingValue.bool(value)
        let policy: MergePolicy = override ? .overrideScalar : .strictScalar
        return Settings([SettingAssignment(scope: config, key: key, value: sv, policy: policy, origin: origin)])
    }

    public static func set(
        _ key: String,
        _ values: [String],
        in config: BuildConfig? = nil,
        override: Bool = false,
        origin: String = "set"
    ) -> Settings {
        let sv = SettingValue.list(values)
        let policy: MergePolicy = override ? .overrideScalar : .appendList
        return Settings([SettingAssignment(scope: config, key: key, value: sv, policy: policy, origin: origin)])
    }
}

extension Array where Element == Settings {
    public func combined() -> Settings {
        reduce(.empty, <>)
    }
}
