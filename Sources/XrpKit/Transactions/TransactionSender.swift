import Foundation
import HsToolKit

/// Builds, signs and submits transactions, recording each one locally as pending before it goes
/// out so a lost response can never turn into a second payment. Sends are serialized: concurrent
/// sends would fetch the same account sequence and one of them would fail with tefPAST_SEQ.
actor TransactionSender {
    /// Ledgers close every 3-5 s; ~20 ledgers gives a submission about a minute to be included.
    static let lastLedgerOffset: UInt32 = 20
    static let maxFeeDrops: UInt64 = 10000

    private let address: String
    private let rpcApiProvider: RpcApiProvider
    private let submitter: TransactionSubmitter
    private let storage: ITransactionStorage
    private let transactionSyncer: TransactionSyncer
    private let classifier = XrpSubmitResultClassifier()

    init(address: String, rpcApiProvider: RpcApiProvider, submitter: TransactionSubmitter, storage: ITransactionStorage, transactionSyncer: TransactionSyncer) {
        self.address = address
        self.rpcApiProvider = rpcApiProvider
        self.submitter = submitter
        self.storage = storage
        self.transactionSyncer = transactionSyncer
    }

    func estimateFeeDrops() async throws -> UInt64 {
        await Self.feeDrops(try rpcApiProvider.fee())
    }

    func sendPayment(signer: any ISigner, destination: String, amount: Amount, destinationTag: UInt32?, memo: String?, sendMax: Amount? = nil) async throws -> Transaction {
        try await submit(signer: signer, memo: memo) { common in
            TransactionBuilder.payment(common: common, destination: destination, amount: amount, destinationTag: destinationTag, sendMax: sendMax)
        }
    }

    func setTrustLine(signer: any ISigner, currency: String, issuer: String, limit: Decimal, memo: String?) async throws -> Transaction {
        try await submit(signer: signer, memo: memo) { common in
            try TransactionBuilder.trustSet(common: common, currency: currency, issuer: issuer, limit: limit)
        }
    }

    private func submit(signer: any ISigner, memo: String?, build: (TransactionBuilder.Common) throws -> [String: Any]) async throws -> Transaction {
        // read once: the key that is checked against the address is the one that goes into the
        // transaction and the one the signature is verified against
        let publicKey = Data(signer.publicKey)

        guard let signerAddress = try? Signer.address(publicKey: publicKey), signerAddress == address else {
            throw SendError.signerMismatch
        }
        if let memo, !memo.isEmpty, try TransactionBuilder.memosSize(text: memo) > TransactionBuilder.maxMemosBytes {
            throw SendError.memoTooLong
        }

        guard let info = try await rpcApiProvider.accountInfo(address: address) else {
            throw SendError.accountNotFound
        }
        let fee = try await rpcApiProvider.fee()
        let serverState = try await rpcApiProvider.serverState()

        let common = TransactionBuilder.Common(
            account: address,
            sequence: info.sequence,
            feeDrops: Self.feeDrops(fee),
            lastLedgerSequence: try Self.expiryLedger(validated: serverState.validatedLedger),
            signingPubKeyHex: publicKey.xrpHex,
            memo: memo
        )
        var tx = try build(common)
        // a signer that throws, a cancelled one included, leaves nothing behind: no record, no submission
        let signed = try await TransactionBuilder.sign(&tx, signer: signer, publicKey: publicKey)
        // cancellation is cooperative: a signer waiting on a device can still hand back a valid
        // signature after the send was cancelled, and that one must not be stored or submitted
        try Task.checkCancellation()

        // the record exists before the blob leaves the device: whatever happens to the response,
        // the hash is known locally and the sync resolves it (validated, or expired past LastLedgerSequence)
        let pending = pendingRecord(tx: tx, hash: signed.hash, common: common)
        try storage.save(transactions: [pending])

        let outcome = await submitter.submit(rpc: SubmitJsonRpc(blobHex: signed.blobHex), classifier: classifier) { classifier.verdict(result: $0) }

        switch outcome {
        case .accepted, .unknown:
            transactionSyncer.publish(transactions: [pending])
            return pending
        case let .rejected(engineResult, message):
            try storage.delete(hash: signed.hash)
            throw SendError.rejected(engineResult: engineResult, message: message)
        }
    }

    /// The ledger past which the transaction can no longer be applied. A validated index close to
    /// the field's ceiling can only come from a broken node, and the addition would trap.
    private static func expiryLedger(validated: UInt32) throws -> UInt32 {
        let (sum, overflow) = validated.addingReportingOverflow(lastLedgerOffset)

        guard !overflow else {
            throw InvalidResponse("server_state: validated ledger out of range")
        }

        return sum
    }

    private func pendingRecord(tx: [String: Any], hash: String, common: TransactionBuilder.Common) -> Transaction {
        Transaction(
            hash: hash,
            ledgerIndex: nil,
            timestamp: Int64(Date().timeIntervalSince1970),
            type: tx["TransactionType"] as? String ?? "Unknown",
            account: common.account,
            destination: tx["Destination"] as? String,
            amount: tx["Amount"] as? Amount,
            deliveredAmount: nil,
            feeDrops: common.feeDrops,
            sequence: common.sequence,
            destinationTag: tx["DestinationTag"] as? UInt32,
            sourceTag: nil,
            limitAmount: tx["LimitAmount"] as? Amount,
            result: nil,
            validated: false,
            failed: false,
            lastLedgerSequence: common.lastLedgerSequence,
            memo: common.memo
        )
    }

    /// Current open-ledger cost, never below the base fee and capped so a load spike cannot drain the account.
    static func feeDrops(_ fee: FeeInfo) -> UInt64 {
        min(max(fee.baseFeeDrops, fee.openLedgerFeeDrops), maxFeeDrops)
    }
}

public extension Kit {
    /// The signer returned something the kit cannot use. Nothing was stored or submitted.
    enum SignError: Error, Equatable {
        /// The signature is not the 64 bytes of a compact `r | s` signature.
        case invalidSignatureLength
        /// The signature has a high `s`, or was not made by the signer's public key over the digest the kit asked to sign.
        case invalidSignature
    }
}

extension Kit.SignError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidSignatureLength: return "Signer returned a signature of the wrong length"
        case .invalidSignature: return "Signer returned an invalid signature"
        }
    }
}

public enum SendError: Error, Equatable {
    /// The kit's own account has never been funded, so it has no sequence to sign with.
    case accountNotFound
    /// The signer's key does not derive the kit's address.
    case signerMismatch
    /// rippled rejected the transaction. `engineResult` is the tec/tef/tem/ter code.
    case rejected(engineResult: String, message: String?)
    /// The serialized memo exceeds the 1 KB the ledger accepts.
    case memoTooLong
}

extension SendError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .accountNotFound: return "Account is not activated"
        case .signerMismatch: return "Signer does not match the kit address"
        case let .rejected(engineResult, message): return message.map { "\(engineResult): \($0)" } ?? engineResult
        case .memoTooLong: return "Memo exceeds the 1 KB the ledger accepts"
        }
    }
}
