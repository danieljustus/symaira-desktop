#if os(macOS)
import Foundation

/// Drafts contain only explicit replacements. A reveal can supply a temporary
/// display value, but rendering it does not stage a write. Empty never clears.
public struct VaultEditDraft {
    private var replacements: [String: String] = [:]
    public init() {}
    public var changedFields: [String] { replacements.keys.sorted() }
    public subscript(field: String) -> String? { replacements[field] }

    public mutating func change(_ text: String, field: String, revealed: String?) {
        if text.isEmpty || revealed.map({ $0.utf8.elementsEqual(text.utf8) }) == true {
            replacements.removeValue(forKey: field)
        } else {
            replacements[field] = text
        }
    }

    public mutating func discard() { replacements.removeAll() }
}

/// The dialog binds confirmation to the exact field and ciphertext snapshot.
public struct VaultClearIntent: Equatable, Identifiable, Sendable {
    public let path: String
    public let field: String
    public let version: String
    public var id: String { field }
}
#endif