import Foundation
@testable import XrpKit

/// An `ISigner` whose answer the test decides: what an external device or a broken adapter could return.
struct StubSigner: ISigner {
    let publicKey: Data
    let handler: @Sendable (Data) async throws -> Data

    init(publicKey: Data, handler: @escaping @Sendable (Data) async throws -> Data) {
        self.publicKey = publicKey
        self.handler = handler
    }

    func sign(digest: Data) async throws -> Data {
        try await handler(digest)
    }
}

enum SignatureFixtures {
    private static let curveOrder: [UInt8] = [
        0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE,
        0xBA, 0xAE, 0xDC, 0xE6, 0xAF, 0x48, 0xA0, 0x3B, 0xBF, 0xD2, 0x5E, 0x8C, 0xD0, 0x36, 0x41, 0x41,
    ]

    /// The same signature with `s` replaced by `n - s`: still valid ECDSA, no longer canonical.
    static func highS(_ compact: Data) -> Data {
        let s = [UInt8](compact.suffix(32))
        var result = [UInt8](repeating: 0, count: 32)
        var borrow = 0

        for index in (0 ..< 32).reversed() {
            var difference = Int(curveOrder[index]) - Int(s[index]) - borrow
            borrow = difference < 0 ? 1 : 0
            if difference < 0 {
                difference += 256
            }
            result[index] = UInt8(difference)
        }

        return Data(compact.prefix(32)) + Data(result)
    }
}
