import Foundation
import HsCryptoKit

/// Checks and encodes the compact secp256k1 signature an `ISigner` returns.
enum EcdsaSignature {
    static let compactLength = 64

    /// Half of the order of the secp256k1 group: the largest `s` of a fully canonical signature.
    private static let halfCurveOrder: [UInt8] = [
        0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
        0x5D, 0x57, 0x6E, 0x73, 0x57, 0xA4, 0x50, 0x1D, 0xDF, 0xE9, 0x2F, 0x46, 0x68, 0x1B, 0x20, 0xA0,
    ]

    /// Throws unless `compact` is a 64-byte low-S signature of `digest` made by the key of `publicKey`.
    static func validate(compact: Data, digest: Data, publicKey: Data) throws {
        guard compact.count == compactLength else {
            throw Kit.SignError.invalidSignatureLength
        }

        let s = [UInt8](compact.suffix(32))

        // equal-length big-endian numbers compare as their bytes do
        guard s.contains(where: { $0 != 0 }), !halfCurveOrder.lexicographicallyPrecedes(s) else {
            throw Kit.SignError.invalidSignature
        }

        guard digest.count == 32, publicKey.count == 33, isValid(compact: compact, digest: digest, publicKey: publicKey) else {
            throw Kit.SignError.invalidSignature
        }
    }

    /// A signature verifies against a key exactly when that key is one of the keys recoverable from
    /// it, so the check runs the recovery for every recovery id: HsCryptoKit has no plain verification.
    private static func isValid(compact: Data, digest: Data, publicKey: Data) -> Bool {
        (0 ..< 4).contains { (recoveryId: UInt8) in
            Crypto.ellipticPublicKey(signature: compact + Data([recoveryId]), of: digest, compressed: true) == publicKey
        }
    }

    /// Strict DER, as libsecp256k1 serializes it: `30 len 02 len r 02 len s`, each integer without
    /// redundant leading zeros and with one zero byte in front when its top bit is set.
    static func der(compact: Data) -> Data {
        let r = derInteger(compact.prefix(32))
        let s = derInteger(compact.suffix(32))

        return Data([0x30, UInt8(r.count + s.count)]) + r + s
    }

    private static func derInteger(_ bytes: Data) -> Data {
        var value = [UInt8](bytes.drop { $0 == 0 })

        if value.isEmpty {
            value = [0]
        } else if value[0] & 0x80 != 0 {
            value.insert(0, at: 0)
        }

        return Data([0x02, UInt8(value.count)]) + value
    }
}
