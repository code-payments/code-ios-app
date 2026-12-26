import Foundation

/// Validates a typed or pasted Solana address, trimming surrounding whitespace and returning the
/// key when the rest decodes as a 32-byte base58 public key.
public struct SolanaAddressValidator: Validator {

    /// A validator with no options.
    public init() {}

    public func validate(_ input: String) -> PublicKey? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return try? PublicKey(base58: trimmed)
    }
}
