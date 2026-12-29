# XrpKit.Swift

XRP Ledger kit for iOS, in the style of the other Horizontal Systems `*Kit.Swift` libraries.
Parity target: [`xrp-kit-android`](https://github.com/horizontalsystems/xrp-kit-android).

Status: the kit is complete locally and untagged — crypto, canonical binary codec, secp256k1 signer, JSON-RPC provider with endpoint failover, sync (account, ledger, trust lines, history), GRDB storage, submission with node fallback and the public `Kit` facade, all covered by the offline test suite. Design of record: Unstoppable Wallet iOS spec `docs/specs/2026-09-16-xrp-integration-design.md` (workstream B).

Test fixtures `Tests/XrpKitTests/Fixtures/*.json` come from [xrpl.js](https://github.com/XRPLF/xrpl.js) (ripple-binary-codec), ISC license.

## Planned scope

- Keys: secp256k1 at `m/44'/144'/0'/0/0` from a BIP39 seed; classic `r...` addresses and X-addresses.
- Sync: `server_state`, `account_info`, `account_lines`, `account_tx` over JSON-RPC with endpoint failover; reserve from the network.
- Sending: `Payment` (XRP and issued currencies, destination tag, memo) and `TrustSet`, canonical binary codec, RFC 6979 low-S DER signatures, `LastLedgerSequence` on every submission.
- Storage: GRDB, one database per wallet id. State published with Combine.

## Signing

The kit never needs a seed or a private key. Every send takes an `ISigner`:

```swift
public protocol ISigner: Sendable {
    var publicKey: Data { get }
    func sign(digest: Data) async throws -> Data
}
```

- `publicKey` is the 33-byte compressed secp256k1 key. It becomes `SigningPubKey` and must derive the kit's address, otherwise the send fails with `SendError.signerMismatch` before anything is fetched or signed. `Signer.address(publicKey:)` gives the address of a key.
- `sign(digest:)` receives the 32 bytes XRPL signs: SHA-512Half of the prefix `53545800` and the serialized transaction. It returns the 64-byte compact signature `r | s` with a low `s`. The kit DER-encodes it for `TxnSignature`.
- The kit checks the result before the transaction is stored or submitted: 64 bytes (`Kit.SignError.invalidSignatureLength`), low `s` and a valid signature of that digest by `publicKey` (`Kit.SignError.invalidSignature`).
- An error thrown by the signer, `CancellationError` included, is rethrown unchanged; nothing is stored or submitted.
- If the sending task is cancelled while the signer is working, the send throws `CancellationError` even when a valid signature still comes back; nothing is stored or submitted.

```swift
let kit = try Kit.instance(address: Signer.address(publicKey: signer.publicKey), network: .mainnet, rpcUrls: rpcUrls, walletId: walletId)
let transaction = try await kit.sendXrp(to: destination, amount: 12, signer: signer)
```

`sendXrp`, `sendToken` and `setTrustLine` all sign this way. The transaction expires `LastLedgerSequence` about a minute after it is built, so a signer that waits for the user longer than that gets a transaction the ledger no longer accepts.

`Signer.instance(seed:)` keeps working and produces the same bytes as before, but it holds the private key in memory and is deprecated in favour of an own `ISigner`.

## Changes

### 1.1.0

- `ISigner`: sends are signed through an injected signer; `sendXrp`, `sendToken` and `setTrustLine` take `any ISigner`.
- `Signer` conforms to `ISigner` and is `Sendable`; `Signer.address(publicKey:)` added; `AccountId` is `Sendable`.
- `Kit.SignError` for a signature the kit refuses.
- `Signer.instance(seed:)` is deprecated.
- Requires HsCryptoKit and HdWalletKit 1.4.0 or newer (up to the next major version).
