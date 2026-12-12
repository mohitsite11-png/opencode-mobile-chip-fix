import Foundation

/// Typed Property List value for `Info.plist` and `.entitlements` synthesis and validation.
public enum PlistValue: Sendable, Codable, Equatable, Hashable {
    case string(String)
    case bool(Bool)
    case int(Int)
    case double(Double)
    case array([PlistValue])
    case dict([String: PlistValue])
}

extension PlistValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension PlistValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension PlistValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) { self = .int(value) }
}

extension PlistValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: PlistValue...) { self = .array(elements) }
}

extension PlistValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, PlistValue)...) {
        var out: [String: PlistValue] = [:]
        for (k, v) in elements { out[k] = v }
        self = .dict(out)
    }
}

/// First-class App Group identifier shared across an app and its extensions.
public struct AppGroup: Sendable, Codable, Equatable, Hashable {
    public let id: String

    public init(_ id: String) {
        self.id = id
    }

    public var capability: Capability { .appGroups([id]) }
}

/// First-class Keychain Access Group shared across an app and its extensions.
/// Automatically prefixed with `$(AppIdentifierPrefix)` in entitlements.
public struct KeychainGroup: Sendable, Codable, Equatable, Hashable {
    public let suffix: String

    public init(_ suffix: String) {
        self.suffix = suffix
    }

    public var fullEntitlementIdentifier: String {
        suffix.hasPrefix("$(AppIdentifierPrefix)")
            ? suffix
            : "$(AppIdentifierPrefix)\(suffix)"
    }

    public var capability: Capability { .keychainGroups([fullEntitlementIdentifier]) }
}

/// Algebraic Apple platform capabilities.
///
/// Capabilities compile down to both `.entitlements` keys AND required `XCBuildConfiguration`
/// settings (for example, `.pushNotifications` sets `APNS_ENVIRONMENT = development` in Debug
/// and `production` in Release, eliminating half-configured push setups).
public enum Capability: Sendable, Codable, Equatable, Hashable {
    case appGroups([String])
    case keychainGroups([String])
    case associatedDomains([String])
    case pushNotifications
    case communicationNotifications
    case appSandbox(networkClient: Bool = false, networkServer: Bool = false, userSelectedFileReadOnly: Bool = false)
    case audioInput
    case customEntitlement(key: String, value: PlistValue)

    public static func appGroup(_ group: AppGroup) -> Capability { group.capability }
    public static func keychainGroup(_ group: KeychainGroup) -> Capability { group.capability }

    /// Implied target build settings required by this capability.
    public var impliedSettings: Settings {
        switch self {
        case .pushNotifications:
            return .set("APNS_ENVIRONMENT", "development", in: .debug, origin: "Capability.pushNotifications")
                <> .set("APNS_ENVIRONMENT", "production", in: .release, origin: "Capability.pushNotifications")
        default:
            return .empty
        }
    }

    /// Merge capabilities into a canonical entitlements dictionary.
    public static func mergeEntitlements(_ capabilities: [Capability], extra: [String: PlistValue] = [:]) -> [String: PlistValue] {
        var appGroups: [String] = []
        var keychainGroups: [String] = []
        var associatedDomains: [String] = []
        var dict: [String: PlistValue] = extra

        for cap in capabilities {
            switch cap {
            case let .appGroups(groups):
                for g in groups where !appGroups.contains(g) { appGroups.append(g) }
            case let .keychainGroups(groups):
                for raw in groups {
                    let g = raw.hasPrefix("$(AppIdentifierPrefix)") ? raw : "$(AppIdentifierPrefix)\(raw)"
                    if !keychainGroups.contains(g) { keychainGroups.append(g) }
                }
            case let .associatedDomains(domains):
                for d in domains where !associatedDomains.contains(d) { associatedDomains.append(d) }
            case .pushNotifications:
                dict["aps-environment"] = .string("$(APNS_ENVIRONMENT)")
            case .communicationNotifications:
                dict["com.apple.developer.usernotifications.communication"] = .bool(true)
            case let .appSandbox(client, server, filesRO):
                dict["com.apple.security.app-sandbox"] = .bool(true)
                if client { dict["com.apple.security.network.client"] = .bool(true) }
                if server { dict["com.apple.security.network.server"] = .bool(true) }
                if filesRO { dict["com.apple.security.files.user-selected.read-only"] = .bool(true) }
            case .audioInput:
                dict["com.apple.security.device.audio-input"] = .bool(true)
            case let .customEntitlement(key, value):
                dict[key] = value
            }
        }

        if !appGroups.isEmpty {
            dict["com.apple.security.application-groups"] = .array(appGroups.map(PlistValue.string))
        }
        if !keychainGroups.isEmpty {
            dict["keychain-access-groups"] = .array(keychainGroups.map(PlistValue.string))
        }
        if !associatedDomains.isEmpty {
            dict["com.apple.developer.associated-domains"] = .array(associatedDomains.map(PlistValue.string))
        }
        return dict
    }
}

/// How a target's `.entitlements` file is provided.
public enum EntitlementsSpec: Sendable, Codable, Equatable, Hashable {
    /// No entitlements.
    case none
    /// Existing checked-in `.entitlements` file, optionally asserting typed capabilities match it!
    case file(String, asserting: [Capability] = [])
    /// Synthesized deterministically into `<Project>.xcodeproj/KeelGenerated/<Target>.entitlements`.
    case generated([Capability], extra: [String: PlistValue] = [:])

    public var capabilities: [Capability] {
        switch self {
        case .none: []
        case let .file(_, caps), let .generated(caps, _): caps
        }
    }
}

/// How a target's `Info.plist` is provided — making `INFOPLIST_FILE` + `GENERATE_INFOPLIST_FILE`
/// mutually consistent by construction!
public enum InfoPlistSpec: Sendable, Codable, Equatable, Hashable {
    /// Xcode's `GENERATE_INFOPLIST_FILE = YES` (default for unit/UI test bundles).
    case synthesized
    /// Checked-in `Info.plist` file (`GENERATE_INFOPLIST_FILE = NO`, `INFOPLIST_FILE = <path>`).
    /// Any `INFOPLIST_KEY_*` setting on this target is flagged as an error by `Keel` because
    /// Xcode silently ignores `INFOPLIST_KEY_*` when `GENERATE_INFOPLIST_FILE = NO`.
    case file(String)
    /// Generated deterministically into `<Project>.xcodeproj/KeelGenerated/<Target>-Info.plist`
    /// with standard bundle keys merged under `properties`.
    case generated([String: PlistValue])
}
