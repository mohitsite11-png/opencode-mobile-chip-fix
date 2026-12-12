import Foundation

/// Version requirement for a remote Swift package.
public enum PackageRequirement: Sendable, Codable, Equatable, Hashable {
    case exact(String)
    case upToNextMajor(from: String)
    case upToNextMinor(from: String)
    case range(from: String, to: String)
    case branch(String)
    case revision(String)
}

/// First-class SwiftPM package reference (remote URL or local path), including Swift 6.1+/Xcode 26+ package traits.
public struct PackageRef: Sendable, Codable, Equatable, Hashable {
    public enum Source: Sendable, Codable, Equatable, Hashable {
        case remote(url: String, requirement: PackageRequirement)
        case local(path: String)
    }

    public let name: String
    public let source: Source
    public let traits: [String]

    public init(
        _ name: String,
        url: String,
        _ requirement: PackageRequirement,
        traits: [String] = []
    ) {
        self.name = name
        self.source = .remote(url: url, requirement: requirement)
        self.traits = traits
    }

    public init(
        _ name: String,
        path: String,
        traits: [String] = []
    ) {
        self.name = name
        self.source = .local(path: path)
        self.traits = traits
    }

    /// Reference a library/plugin product from this package.
    /// - Parameter link: When `false` (e.g. `HotReloadUI` linked via `OTHER_LDFLAGS`), builds the
    ///   package product via a deterministic `PBXTargetDependency` without linking twice in `Frameworks`.
    public func product(_ productName: String? = nil, link: Bool = true) -> PackageProduct {
        PackageProduct(package: self, productName: productName ?? name, link: link)
    }
}

public struct PackageProduct: Sendable, Codable, Equatable, Hashable {
    public let package: PackageRef
    public let productName: String
    public let link: Bool

    public init(package: PackageRef, productName: String, link: Bool = true) {
        self.package = package
        self.productName = productName
        self.link = link
    }
}

/// Apple SDK framework dependency (e.g. `WidgetKit.framework`, `AppIntents.framework`).
public struct SDKFramework: Sendable, Codable, Equatable, Hashable {
    public let name: String // without `.framework` suffix
    public let weak: Bool

    public init(_ name: String, weak: Bool = false) {
        self.name = name.hasSuffix(".framework") ? String(name.dropLast(".framework".count)) : name
        self.weak = weak
    }
}
