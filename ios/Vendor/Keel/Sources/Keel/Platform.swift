import Foundation

/// Target platform and minimum deployment version.
///
/// Making platform + deployment version a single sum type eliminates invalid combinations
/// such as setting `MACOSX_DEPLOYMENT_TARGET` on an iOS target or omitting a deployment floor.
public enum Platform: Sendable, Codable, Equatable, Hashable {
    case iOS(String, devices: DeviceFamily = .universal)
    case macOS(String)

    public var name: String {
        switch self {
        case .iOS: "iOS"
        case .macOS: "macOS"
        }
    }

    public var deploymentTargetKey: String {
        switch self {
        case .iOS: "IPHONEOS_DEPLOYMENT_TARGET"
        case .macOS: "MACOSX_DEPLOYMENT_TARGET"
        }
    }

    public var deploymentVersion: String {
        switch self {
        case let .iOS(version, _), let .macOS(version):
            version
        }
    }

    public var sdkRoot: String {
        switch self {
        case .iOS: "iphoneos"
        case .macOS: "macosx"
        }
    }

    public var targetedDeviceFamily: String? {
        switch self {
        case let .iOS(_, devices):
            devices.pbxValue
        case .macOS:
            nil
        }
    }
}

public enum DeviceFamily: String, Sendable, Codable, Equatable, Hashable {
    case iPhone
    case iPad
    case universal

    public var pbxValue: String {
        switch self {
        case .iPhone: "1"
        case .iPad: "2"
        case .universal: "1,2"
        }
    }
}

/// Build configuration selector.
public enum BuildConfig: Sendable, Codable, Equatable, Hashable, Comparable {
    case debug
    case release
    case named(String)

    public var name: String {
        switch self {
        case .debug: "Debug"
        case .release: "Release"
        case let .named(n): n
        }
    }

    public static func < (lhs: BuildConfig, rhs: BuildConfig) -> Bool {
        lhs.sortKey < rhs.sortKey
    }

    private var sortKey: (Int, String) {
        switch self {
        case .debug: (0, "Debug")
        case .release: (1, "Release")
        case let .named(n): (2, n)
        }
    }
}

public enum SwiftVersion: String, Sendable, Codable, Equatable, Hashable {
    case v5 = "5.0"
    case v6 = "6.0"
}

public enum DefaultActorIsolation: String, Sendable, Codable, Equatable, Hashable {
    case mainActor = "MainActor"
    case nonisolated = "nonisolated"
}

public enum SigningStyle: String, Sendable, Codable, Equatable, Hashable {
    case automatic = "Automatic"
    case manual = "Manual"
}
