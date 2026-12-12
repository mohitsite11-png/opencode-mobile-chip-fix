import CryptoKit
import Foundation

/// Deterministic, collision-checked 24-hex PBX object identifier table.
///
/// Every `.pbxproj` object ID is a pure function of its semantic identity
/// (`Keel/v1/<isa>:<scope>:<canonicalKey>`), never insertion order or random `UUID()`.
public struct DeterministicIDTable: Sendable {
    private var keyByID: [String: String] = [:]
    private var idByKey: [String: String] = [:]

    public init(pinnedTargetIDs: [String: String] = [:]) {
        for (targetName, rawID) in pinnedTargetIDs.sorted(by: { $0.key < $1.key }) {
            let semanticKey = "PBXNativeTarget:\(targetName)"
            let normalized = rawID.uppercased()
            idByKey[semanticKey] = normalized
            keyByID[normalized] = semanticKey
        }
    }

    public mutating func id(for semanticKey: String) -> String {
        if let existing = idByKey[semanticKey] {
            return existing
        }
        var salt = 0
        while true {
            let material = salt == 0 ? "Keel/v1/\(semanticKey)" : "Keel/v1/\(semanticKey)#\(salt)"
            let digest = SHA256.hash(data: Data(material.utf8))
            let candidate = digest.prefix(12).map { String(format: "%02X", $0) }.joined()
            if let prior = keyByID[candidate], prior != semanticKey {
                salt += 1
                continue
            }
            keyByID[candidate] = semanticKey
            idByKey[semanticKey] = candidate
            return candidate
        }
    }

    /// Stateless helper for public target ID queries (`keel target-id <Name>`).
    public static func nativeTargetID(_ targetName: String, pinned: [String: String] = [:]) -> String {
        var table = DeterministicIDTable(pinnedTargetIDs: pinned)
        return table.id(for: "PBXNativeTarget:\(targetName)")
    }
}
