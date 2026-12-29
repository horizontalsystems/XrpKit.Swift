import HdWalletKit
import HsCryptoKit
import XCTest
@testable import XrpKit

final class SignerTests: XCTestCase {
    private let privateKey = "D78B9735C3F26501C7337B8A5727FD53A6EFDBC6AA55984F098488561F985E23".xrpHexData!

    func testSignatureMatchesRippleKeypairsFixture() async throws {
        // ripple-keypairs test/fixtures/api.json, secp256k1: sign("test message") is
        // ECDSA over SHA-512Half of the message with RFC 6979 nonces, so it is reproducible
        let signer = try Signer(privateKey: privateKey)

        XCTAssertEqual(signer.publicKey.xrpHex, "030D58EB48B4420B1F7B9DF55087E0E29FEF0E8468F9A6825B01CA2C361042D435")
        XCTAssertEqual(signer.address, "rU6K7V3Po4snVhBBaU29sesqs2qTQJWDw1")
        XCTAssertEqual(try Signer.address(publicKey: signer.publicKey), signer.address)

        let digest = Hashes.sha512Half(Data("test message".utf8))
        let compact = try await signer.sign(digest: digest)
        XCTAssertEqual(compact.count, 64)

        // the signer returns r | s, the kit DER-encodes it for TxnSignature
        let signature = EcdsaSignature.der(compact: compact)
        XCTAssertEqual(
            signature.xrpHex,
            "30440220583A91C95E54E6A651C47BEC22744E0B101E2C4060E7B08F6341657DAD9BC3EE02207D1489C7395DB0188D3A56A977ECBA54B36FA9371B40319655B1B4429E33EF2D"
        )

        // deterministic
        let again = try await signer.sign(digest: digest)
        XCTAssertEqual(again, compact)
    }

    // The kit used to take the DER signature straight from libsecp256k1. Encoding the compact one
    // itself must give the same bytes, whatever the lengths of r and s turn out to be.
    func testDerEncodingMatchesLibsecp256k1() async throws {
        let signer = try Signer(privateKey: privateKey)
        var lengths = Set<Int>()

        for index in 0 ..< 300 {
            let digest = Hashes.sha512Half(Data("message \(index)".utf8))
            let compact = try await signer.sign(digest: digest)
            let der = EcdsaSignature.der(compact: compact)

            XCTAssertEqual(der, try Crypto.sign(data: digest, privateKey: privateKey))
            XCTAssertNoThrow(try EcdsaSignature.validate(compact: compact, digest: digest, publicKey: signer.publicKey))
            lengths.insert(der.count)
        }

        XCTAssertTrue(lengths.isSuperset(of: [70, 71]), "both a padded and an unpadded r are covered")
    }

    func testDerEncodingStripsLeadingZerosAndPadsTheSignBit() {
        let r = Data([0x00, 0x00, 0x7F]) + Data(repeating: 0x11, count: 29)
        let s = Data([0x80]) + Data(repeating: 0x22, count: 31)

        let expected = Data([0x30, 0x43, 0x02, 0x1E, 0x7F]) + Data(repeating: 0x11, count: 29) + Data([0x02, 0x21, 0x00, 0x80]) + Data(repeating: 0x22, count: 31)
        XCTAssertEqual(EcdsaSignature.der(compact: r + s), expected)
    }

    func testValidationRejectsWhatDoesNotBelongToTheKeyOrTheDigest() async throws {
        let signer = try Signer(privateKey: privateKey)
        let other = try Signer(privateKey: Data(repeating: 0x07, count: 32))
        let digest = Hashes.sha512Half(Data("test message".utf8))
        let compact = try await signer.sign(digest: digest)

        func error(compact: Data, digest: Data = digest, publicKey: Data = signer.publicKey) -> Kit.SignError? {
            do {
                try EcdsaSignature.validate(compact: compact, digest: digest, publicKey: publicKey)
                return nil
            } catch {
                return error as? Kit.SignError
            }
        }

        XCTAssertNil(error(compact: compact))

        XCTAssertEqual(error(compact: compact.dropLast()), .invalidSignatureLength)
        XCTAssertEqual(error(compact: compact + Data([0])), .invalidSignatureLength, "a recoverable 65-byte signature is not accepted")
        XCTAssertEqual(error(compact: EcdsaSignature.der(compact: compact)), .invalidSignatureLength)
        XCTAssertEqual(error(compact: Data()), .invalidSignatureLength)

        let foreign = try await other.sign(digest: digest)
        XCTAssertEqual(error(compact: foreign), .invalidSignature, "signed by another key")
        XCTAssertEqual(error(compact: compact, publicKey: other.publicKey), .invalidSignature)
        XCTAssertEqual(error(compact: compact, digest: Hashes.sha512Half(Data("another message".utf8))), .invalidSignature, "signed over other bytes")

        // the same signature with s mirrored is valid ECDSA, and exactly what XRPL refuses
        XCTAssertEqual(error(compact: SignatureFixtures.highS(compact)), .invalidSignature)

        var tampered = compact
        tampered[10] ^= 0x01
        XCTAssertEqual(error(compact: tampered), .invalidSignature)

        XCTAssertEqual(error(compact: Data(count: 64)), .invalidSignature)
        XCTAssertEqual(error(compact: compact.prefix(32) + Data(count: 32)), .invalidSignature)
        XCTAssertEqual(error(compact: Data(repeating: 0xFF, count: 64)), .invalidSignature)
        XCTAssertEqual(error(compact: compact, publicKey: Data(repeating: 0x02, count: 33)), .invalidSignature, "not a point on the curve")
        XCTAssertEqual(error(compact: compact, publicKey: signer.publicKey.dropLast()), .invalidSignature)
    }

    func testRejectsDigestOfWrongLength() async throws {
        let signer = try Signer(privateKey: privateKey)

        for count in [31, 33] {
            do {
                _ = try await signer.sign(digest: Data(count: count))
                XCTFail("expected an error")
            } catch {
                XCTAssertEqual(error as? Signer.SignError, .invalidDigest)
            }
        }
        XCTAssertThrowsError(try Signer(privateKey: Data(count: 31)))
    }

    func testBip44DerivationIsDeterministic() throws {
        let words = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about".split(separator: " ").map(String.init)
        let seed = try XCTUnwrap(Mnemonic.seed(mnemonic: words))

        // m/44'/144'/0'/0/0 with secp256k1; the same words give the same address in Ledger, Trust Wallet and Xaman
        let address = try Signer.address(seed: seed)
        // computed independently (BIP39 → BIP32 secp256k1 → RIPEMD160(SHA256) → ripple base58check) on 2026-09-17
        XCTAssertEqual(address, "rHsMGQEkVNJmpGWs8XUBoTBiAAbwxZN5v3")
        XCTAssertEqual(try Signer(privateKey: Signer.privateKey(seed: seed)).address, address)
        XCTAssertTrue(address.hasPrefix("r"))
        XCTAssertEqual(address.count, 34)
    }
}
