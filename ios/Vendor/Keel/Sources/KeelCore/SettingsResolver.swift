import Foundation
import Keel

public struct SettingsConflict: Sendable, Equatable {
    public var scope: BuildConfig?
    public var key: String
    public var firstValue: PBXSettingValue
    public var firstOrigin: String
    public var secondValue: PBXSettingValue
    public var secondOrigin: String
}

public struct ResolvedConfigSettings: Sendable, Equatable {
    public var byConfig: [BuildConfig: [String: PBXSettingValue]]
    public var conflicts: [SettingsConflict]
}

/// Evaluates the monoidal `Settings` algebra for `Debug` and `Release` (plus any custom configs).
public enum SettingsResolver {
    public static func resolve(
        defaults: [BuildConfig: [String: PBXSettingValue]],
        settings: Settings,
        configs: [BuildConfig] = [.debug, .release]
    ) -> ResolvedConfigSettings {
        var conflicts: [SettingsConflict] = []

        // First fold base (`scope == nil`), then fold config-specific assignments on top of base!
        // Note: refining a `base` scalar inside `.debug` or `.release` is scope refinement, NOT a conflict;
        // two distinct `.strictScalar` writes at the *same* scope with different values IS a conflict!
        var baseMap: [String: (value: PBXSettingValue, origin: String)] = [:]
        applyAssignments(
            settings.assignments.filter { $0.scope == nil },
            scope: nil,
            into: &baseMap,
            conflicts: &conflicts
        )

        var out: [BuildConfig: [String: PBXSettingValue]] = [:]
        for cfg in configs {
            var merged: [String: (value: PBXSettingValue, origin: String)] = [:]
            if let defCfg = defaults[cfg] {
                for (k, v) in defCfg {
                    merged[k] = (v, "defaults")
                }
            }
            // Layer base over defaults (base overrides target-type defaults cleanly).
            for (k, entry) in baseMap {
                merged[k] = mergeAcrossLayer(existing: merged[k], incoming: entry, key: k)
            }
            // Fold config-specific assignments within this config scope (detecting intra-scope conflicts).
            var cfgScoped: [String: (value: PBXSettingValue, origin: String)] = [:]
            applyAssignments(
                settings.assignments.filter { $0.scope == cfg },
                scope: cfg,
                into: &cfgScoped,
                conflicts: &conflicts
            )
            for (k, entry) in cfgScoped {
                merged[k] = mergeAcrossLayer(existing: merged[k], incoming: entry, key: k)
            }
            out[cfg] = merged.mapValues(\.value)
        }

        return ResolvedConfigSettings(byConfig: out, conflicts: conflicts)
    }

    private static func mergeAcrossLayer(
        existing: (value: PBXSettingValue, origin: String)?,
        incoming: (value: PBXSettingValue, origin: String),
        key: String
    ) -> (value: PBXSettingValue, origin: String) {
        guard let existing else { return incoming }
        if SpaceSeparatedFlagKeys.contains(key) {
            return (appendTokens(existing.value, incoming.value), incoming.origin)
        }
        if ArraySettingKeys.contains(key) {
            return (appendArray(existing.value, incoming.value), incoming.origin)
        }
        return incoming
    }

    private static func applyAssignments(
        _ list: [SettingAssignment],
        scope: BuildConfig?,
        into map: inout [String: (value: PBXSettingValue, origin: String)],
        conflicts: inout [SettingsConflict]
    ) {
        for item in list {
            let incoming = item.value.pbxScalarOrList
            guard let prior = map[item.key] else {
                map[item.key] = (incoming, item.origin)
                continue
            }
            switch item.policy {
            case .overrideScalar:
                map[item.key] = (incoming, item.origin)
            case .strictScalar:
                if prior.value != incoming {
                    conflicts.append(
                        SettingsConflict(
                            scope: scope,
                            key: item.key,
                            firstValue: prior.value,
                            firstOrigin: prior.origin,
                            secondValue: incoming,
                            secondOrigin: item.origin
                        )
                    )
                }
                map[item.key] = (incoming, item.origin)
            case .appendSpaceSeparated:
                map[item.key] = (appendTokens(prior.value, incoming), "\(prior.origin)+\(item.origin)")
            case .appendList:
                map[item.key] = (appendArray(prior.value, incoming), "\(prior.origin)+\(item.origin)")
            }
        }
    }

    private static func tokens(from v: PBXSettingValue) -> [String] {
        switch v {
        case let .scalar(s):
            s.split(whereSeparator: \.isWhitespace).map(String.init)
        case let .array(items):
            items.flatMap { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
        }
    }

    private static func appendTokens(_ a: PBXSettingValue, _ b: PBXSettingValue) -> PBXSettingValue {
        let ta = tokens(from: a)
        let tb = tokens(from: b)
        var out: [String] = []
        if ta.contains("$(inherited)") || tb.contains("$(inherited)") {
            out.append("$(inherited)")
        }
        for tok in ta + tb where tok != "$(inherited)" {
            out.append(tok)
        }
        // Collapse exact consecutive `-Xfrontend <flag>` or single-token duplicates while preserving flag pairs!
        return .scalar(dedupeFlagsPreservingPairs(out).joined(separator: " "))
    }

    private static func dedupeFlagsPreservingPairs(_ tokens: [String]) -> [String] {
        let pairPrefixes: Set<String> = ["-Xfrontend", "-Xlinker", "-Xcc", "-Xswiftc", "-framework", "-weak_framework"]
        var units: [[String]] = []
        var i = 0
        while i < tokens.count {
            if pairPrefixes.contains(tokens[i]), i + 1 < tokens.count {
                let pair = [tokens[i], tokens[i + 1]]
                if !units.contains(pair) {
                    units.append(pair)
                }
                i += 2
            } else {
                let single = [tokens[i]]
                if !units.contains(single) {
                    units.append(single)
                }
                i += 1
            }
        }
        return units.flatMap { $0 }
    }

    private static func appendArray(_ a: PBXSettingValue, _ b: PBXSettingValue) -> PBXSettingValue {
        let listA: [String] = switch a {
        case let .scalar(s): [s]
        case let .array(arr): arr
        }
        let listB: [String] = switch b {
        case let .scalar(s): [s]
        case let .array(arr): arr
        }
        var out: [String] = []
        for item in listA + listB where !out.contains(item) {
            out.append(item)
        }
        return .array(out)
    }
}
