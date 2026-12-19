import Foundation
import FreefallCore

/// Editable state for a credential form. The submitted text is retained until
/// the Keychain accepts the replacement.
public struct KeychainDraft {
    public var value = ""
    public private(set) var replacing = false
    public private(set) var saveFailed = false

    public init() {}

    public var invalidReason: String? { KeyCheck.keyIssue(value) }
    public var canSave: Bool { !trimmedValue.isEmpty && invalidReason == nil }

    public mutating func beginReplacement() {
        replacing = true
        saveFailed = false
    }

    public mutating func cancelReplacement() {
        self = KeychainDraft()
    }

    @discardableResult
    public mutating func save(using persist: (String) -> Bool) -> Bool {
        let key = trimmedValue
        guard !key.isEmpty, invalidReason == nil else { return false }
        guard persist(key) else {
            saveFailed = true
            return false
        }
        self = KeychainDraft()
        return true
    }

    private var trimmedValue: String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
