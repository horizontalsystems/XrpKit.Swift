import Foundation

/// Signs XRPL transactions for the kit without giving it the private key.
///
/// The kit builds and serializes the transaction, hashes it and hands over only the digest, so an
/// implementation can keep the key in a keychain or on a hardware device.
///
/// The kit does not trust what comes back. Before anything is stored or submitted it checks that
/// the signature is 64 bytes, has a low `s` and verifies against `publicKey` and the digest it
/// asked to sign, and throws `Kit.SignError` otherwise. An error thrown by the signer itself,
/// `CancellationError` included, is rethrown unchanged and nothing is stored or submitted.
public protocol ISigner: Sendable {
    /// 33-byte compressed secp256k1 public key (prefix `02` or `03`). It becomes the transaction's
    /// `SigningPubKey` and must derive the address the kit was created with.
    var publicKey: Data { get }

    /// Signs a transaction digest with secp256k1 ECDSA.
    ///
    /// - Parameter digest: 32 bytes, SHA-512Half (the first half of SHA-512) of the signing prefix
    ///   `53545800` followed by the serialized transaction without `TxnSignature`. It is signed as
    ///   is, without hashing it again.
    /// - Returns: 64 bytes, compact `r | s` (32 bytes each, big-endian) with `s` in the lower half
    ///   of the curve order: XRPL only accepts fully canonical signatures. No recovery id and no
    ///   DER: the kit DER-encodes the signature for `TxnSignature` itself.
    func sign(digest: Data) async throws -> Data
}
