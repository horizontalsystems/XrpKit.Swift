import Combine
import GRDB
import HdWalletKit
import HsCryptoKit
import XCTest
@testable import XrpKit

final class TransactionSenderTests: XCTestCase {
    private let urls = [URL(string: "https://a.example/")!, URL(string: "https://b.example/")!, URL(string: "https://c.example/")!]
    private var transport: StubRpcTransport!
    private var provider: RpcApiProvider!
    private var transactionStorage: TransactionStorage!
    private var transactionSyncer: TransactionSyncer!
    private var sender: TransactionSender!
    private var signer: Signer!
    private var databasePath: String!
    private var published: [[Transaction]] = []
    private var cancellables = Set<AnyCancellable>()

    // the ripple-keypairs key: its address is the kit's address in these tests
    private let address = "rU6K7V3Po4snVhBBaU29sesqs2qTQJWDw1"

    override func setUpWithError() throws {
        try super.setUpWithError()
        databasePath = NSTemporaryDirectory() + "xrpkit-sender-\(UUID().uuidString).sqlite"
        let pool = try DatabasePool(path: databasePath)
        let mainStorage = try MainStorage(dbPool: pool)
        transactionStorage = try TransactionStorage(dbPool: pool, address: address)
        transport = StubRpcTransport()
        provider = RpcApiProvider(urls: urls, transport: transport)
        transactionSyncer = TransactionSyncer(address: address, rpcApiProvider: provider, mainStorage: mainStorage, transactionStorage: transactionStorage)
        sender = TransactionSender(address: address, rpcApiProvider: provider, submitter: TransactionSubmitter(rpcApiProvider: provider), storage: transactionStorage, transactionSyncer: transactionSyncer)
        signer = try Signer(privateKey: XCTUnwrap("D78B9735C3F26501C7337B8A5727FD53A6EFDBC6AA55984F098488561F985E23".xrpHexData))
        transactionSyncer.transactionsPublisher.sink { [weak self] in self?.published.append($0) }.store(in: &cancellables)

        transport.answer("account_info", .ok(["account_data": ["Account": address, "Balance": "25000000", "Sequence": 5, "OwnerCount": 0]]))
        transport.answer("fee", .ok(["drops": ["base_fee": "10", "open_ledger_fee": "12", "minimum_fee": "10", "median_fee": "5000"]]))
        transport.answer("server_state", .ok(Fixtures.serverState(validated: 1000)))
    }

    override func tearDownWithError() throws {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: databasePath + suffix)
        }
        try super.tearDownWithError()
    }

    private func send() async throws -> Transaction {
        try await sender.sendPayment(signer: signer, destination: Fixtures.other, amount: .xrp(drops: 1_000_000), destinationTag: 42, memo: "hi")
    }

    private func submitBlobs() -> [String] {
        transport.calls(method: "submit").compactMap { $0.params["tx_blob"] as? String }
    }

    func testAcceptedSubmitKeepsPendingRecordAndPublishesIt() async throws {
        transport.answer("submit", .ok(["engine_result": "tesSUCCESS", "engine_result_code": 0, "accepted": true, "applied": true]))

        let transaction = try await send()

        XCTAssertTrue(transaction.isPending)
        XCTAssertEqual(transaction.sequence, 5)
        XCTAssertEqual(transaction.lastLedgerSequence, 1000 + TransactionSender.lastLedgerOffset)
        XCTAssertEqual(transaction.feeDrops, 12)
        XCTAssertEqual(transaction.destinationTag, 42)
        XCTAssertEqual(transaction.memo, "hi")
        XCTAssertEqual(try transactionStorage.transaction(hash: transaction.hash)?.hash, transaction.hash)
        XCTAssertEqual(published.flatMap { $0 }.map(\.hash), [transaction.hash])
        XCTAssertEqual(submitBlobs().count, 1)
    }

    func testOnlySubmitOverridesTheSessionTimeout() async throws {
        transport.answer("submit", .ok(["engine_result": "tesSUCCESS", "engine_result_code": 0, "accepted": true, "applied": true]))

        _ = try await send()

        XCTAssertEqual(transport.calls(method: "submit").map(\.timeout), [SubmitJsonRpc.timeout])
        XCTAssertTrue(transport.calls.filter { $0.method != "submit" }.allSatisfy { $0.timeout == nil })
    }

    func testDeterministicRejectionDropsPendingRecord() async {
        transport.answer("submit", .ok(["engine_result": "temBAD_AMOUNT", "engine_result_code": -298, "engine_result_message": "Malformed: Bad amount."]))

        do {
            _ = try await send()
            XCTFail("expected rejection")
        } catch let error as SendError {
            XCTAssertEqual(error, .rejected(engineResult: "temBAD_AMOUNT", message: "Malformed: Bad amount."))
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertTrue(try transactionStorage.pendingTransactions().isEmpty)
        XCTAssertTrue(try transactionStorage.allTransactions().isEmpty)
        XCTAssertTrue(published.isEmpty)
        XCTAssertEqual(submitBlobs().count, 1, "a deterministic rejection is not retried on other nodes")
    }

    func testNodeLocalFailureFallsBackWithTheSameBlob() async throws {
        transport.answer(url: urls[0], "submit", .rpcError(code: "tooBusy"))
        transport.answer(url: urls[1], "submit", .ok(["engine_result": "terQUEUED", "engine_result_code": -89, "queued": true]))

        let transaction = try await send()

        let blobs = submitBlobs()
        XCTAssertEqual(blobs.count, 2)
        XCTAssertEqual(Set(blobs).count, 1, "the very same signed blob goes to every node")
        XCTAssertTrue(try XCTUnwrap(transactionStorage.transaction(hash: transaction.hash)).isPending)
    }

    // `ter*` is "not now, maybe in a few ledgers": the node holds the blob, so dropping the record
    // and reporting a failure invites a retry that pays twice once the held one lands.
    func testRetriableResultKeepsPendingAndDoesNotThrow() async throws {
        transport.answer("submit", .ok(["engine_result": "terINSUF_FEE_B", "engine_result_message": "Fee insufficient."]))

        let pending = try await sender.sendPayment(signer: signer, destination: Fixtures.other, amount: .xrp(drops: 1_000_000), destinationTag: nil, memo: nil)

        XCTAssertFalse(pending.validated)
        XCTAssertFalse(pending.failed)
        XCTAssertEqual(try transactionStorage.allTransactions().map(\.hash), [pending.hash])
        XCTAssertEqual(published.last?.map(\.hash), [pending.hash])
    }

    func testSilenceOnEveryNodeKeepsPendingRecord() async throws {
        for url in urls {
            transport.answer(url: url, "submit", .error(URLError(.timedOut)))
        }

        let transaction = try await send()

        XCTAssertTrue(try XCTUnwrap(transactionStorage.transaction(hash: transaction.hash)).isPending, "unknown outcome is not a rejection")
        XCTAssertEqual(submitBlobs().count, TransactionSubmitter.defaultMaxAttempts, "the walk stops at the attempt limit, not at the end of the list")
        XCTAssertEqual(published.flatMap { $0 }.map(\.hash), [transaction.hash])
    }

    func testPastSequenceAfterSilenceIsUnknownNotRejected() async throws {
        transport.answer(url: urls[0], "submit", .error(URLError(.networkConnectionLost)))
        transport.answer(url: urls[1], "submit", .ok(["engine_result": "tefPAST_SEQ", "engine_result_code": -190]))

        let transaction = try await send()
        XCTAssertTrue(try XCTUnwrap(transactionStorage.transaction(hash: transaction.hash)).isPending)
    }

    func testAlreadyKnownIsAccepted() async throws {
        transport.answer(url: urls[0], "submit", .error(URLError(.timedOut)))
        transport.answer(url: urls[1], "submit", .ok(["engine_result": "tefALREADY", "engine_result_code": -196]))

        let transaction = try await send()
        XCTAssertTrue(try XCTUnwrap(transactionStorage.transaction(hash: transaction.hash)).isPending)
        XCTAssertEqual(submitBlobs().count, 2, "tefALREADY stops the loop")
    }

    // rippled reports "I am busy / not synced / broken" with the same envelope as "your request is
    // wrong"; treating the first as a rejection let one sick node fail every send in the wallet.
    func testNodeErrorOnSubmitMovesToTheNextNode() async throws {
        transport.answer(url: urls[0], "submit", .rpcError(code: "internal", message: "Internal error."))
        transport.answer(url: urls[1], "submit", .ok(["engine_result": "tesSUCCESS", "engine_result_code": 0]))

        let transaction = try await send()

        XCTAssertEqual(submitBlobs().count, 2)
        XCTAssertEqual(try transactionStorage.allTransactions().map(\.hash), [transaction.hash])
    }

    // the other half of the same rule: a complaint about the blob itself is not worth re-asking.
    func testMalformedTransactionIsRejectedWithoutFailover() async throws {
        for url in urls {
            transport.answer(url: url, "submit", .rpcError(code: "invalidTransaction", message: "Invalid transaction."))
        }

        do {
            _ = try await send()
            XCTFail("expected a rejection")
        } catch let error as SendError {
            XCTAssertEqual(error, .rejected(engineResult: "invalidTransaction", message: "Invalid transaction."))
        }

        XCTAssertEqual(submitBlobs().count, 1)
        XCTAssertTrue(try transactionStorage.allTransactions().isEmpty, "the record is dropped with the rejection")
    }

    // the chosen node leads, and the walk wraps around the list from there
    func testAttemptsStartAtTheChosenNodeAndWrapAround() async throws {
        provider.preferredIndex = 2
        for url in urls {
            transport.answer(url: url, "submit", .error(URLError(.timedOut)))
        }

        _ = try await send()

        let visited = transport.calls(method: "submit").map(\.url)
        XCTAssertEqual(visited, [urls[2], urls[0]])
    }

    // one endpoint is offered the payload once: a node that just timed out has no second chance to give
    func testSingleEndpointIsTriedOnce() async throws {
        let single = [urls[0]]
        let provider = RpcApiProvider(urls: single, transport: transport)
        let sender = TransactionSender(
            address: address, rpcApiProvider: provider, submitter: TransactionSubmitter(rpcApiProvider: provider),
            storage: transactionStorage, transactionSyncer: transactionSyncer
        )
        transport.answer(url: urls[0], "submit", .error(URLError(.timedOut)))

        let transaction = try await sender.sendPayment(signer: signer, destination: Fixtures.other, amount: .xrp(drops: 1_000_000), destinationTag: nil, memo: nil)

        XCTAssertEqual(submitBlobs().count, 1)
        XCTAssertTrue(try XCTUnwrap(transactionStorage.transaction(hash: transaction.hash)).isPending)
    }

    func testConnectionRefusedIsNodeLocalNotUnknown() async throws {
        transport.answer(url: urls[0], "submit", .error(URLError(.cannotConnectToHost)))
        transport.answer(url: urls[1], "submit", .ok(["engine_result": "tesSUCCESS", "engine_result_code": 0]))

        _ = try await send()
        XCTAssertEqual(submitBlobs().count, 2)
    }

    func testFeeIsMaxOfBaseAndOpenLedgerCapped() {
        XCTAssertEqual(TransactionSender.feeDrops(FeeInfo(baseFeeDrops: 10, openLedgerFeeDrops: 12, minimumFeeDrops: 10, medianFeeDrops: 100)), 12)
        XCTAssertEqual(TransactionSender.feeDrops(FeeInfo(baseFeeDrops: 10, openLedgerFeeDrops: 5, minimumFeeDrops: 10, medianFeeDrops: 100)), 10)
        XCTAssertEqual(TransactionSender.feeDrops(FeeInfo(baseFeeDrops: 10, openLedgerFeeDrops: 1_000_000, minimumFeeDrops: 10, medianFeeDrops: 100)), TransactionSender.maxFeeDrops)
    }

    func testGuardsBeforeAnythingIsSigned() async throws {
        let otherSigner = try Signer(privateKey: Signer.privateKey(seed: XCTUnwrap(HdWalletKitMnemonic.seed())))
        do {
            _ = try await sender.sendPayment(signer: otherSigner, destination: Fixtures.other, amount: .xrp(drops: 1), destinationTag: nil, memo: nil)
            XCTFail("expected signerMismatch")
        } catch let error as SendError {
            XCTAssertEqual(error, .signerMismatch)
        }

        do {
            _ = try await sender.sendPayment(signer: signer, destination: Fixtures.other, amount: .xrp(drops: 1), destinationTag: nil, memo: String(repeating: "m", count: 1100))
            XCTFail("expected memoTooLong")
        } catch let error as SendError {
            XCTAssertEqual(error, .memoTooLong)
        }

        transport.answer("account_info", .rpcError(code: "actNotFound"))
        do {
            _ = try await send()
            XCTFail("expected accountNotFound")
        } catch let error as SendError {
            XCTAssertEqual(error, .accountNotFound)
        }

        XCTAssertTrue(transport.calls(method: "submit").isEmpty)
        XCTAssertTrue(try transactionStorage.allTransactions().isEmpty)
    }

    // MARK: - External signer

    private let privateKey = "D78B9735C3F26501C7337B8A5727FD53A6EFDBC6AA55984F098488561F985E23".xrpHexData!

    private func accept() {
        transport.answer("submit", .ok(["engine_result": "tesSUCCESS", "engine_result_code": 0, "accepted": true, "applied": true]))
    }

    /// The blob as the kit built it before signers were injected: the DER signature straight from libsecp256k1.
    private func legacyBlob() throws -> String {
        let common = TransactionBuilder.Common(account: address, sequence: 5, feeDrops: 12, lastLedgerSequence: 1000 + TransactionSender.lastLedgerOffset, signingPubKeyHex: signer.publicKey.xrpHex, memo: "hi")
        var tx = TransactionBuilder.payment(common: common, destination: Fixtures.other, amount: .xrp(drops: 1_000_000), destinationTag: 42)
        tx["TxnSignature"] = try Crypto.sign(data: BinarySerializer.signingHash(tx), privateKey: privateKey).xrpHex
        return try BinarySerializer.serialize(tx).xrpHex
    }

    private func send(signer: any ISigner) async throws -> Transaction {
        try await sender.sendPayment(signer: signer, destination: Fixtures.other, amount: .xrp(drops: 1_000_000), destinationTag: 42, memo: "hi")
    }

    private func assertNothingLeftTheDevice(file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(transport.calls(method: "submit").isEmpty, file: file, line: line)
        XCTAssertTrue(try transactionStorage.allTransactions().isEmpty, file: file, line: line)
        XCTAssertTrue(published.isEmpty, file: file, line: line)
    }

    func testExternalSignerProducesTheSameBlobAsThePrivateKeyPath() async throws {
        accept()
        let key = privateKey
        let external = StubSigner(publicKey: signer.publicKey) { digest in
            try Crypto.sign(data: digest, privateKey: key, compact: true)
        }

        let fromSigner = try await send()
        let fromExternal = try await send(signer: external)

        let blobs = submitBlobs()
        XCTAssertEqual(blobs.count, 2)
        XCTAssertEqual(blobs[0], try legacyBlob(), "the built-in signer still produces the bytes it always did")
        XCTAssertEqual(blobs[1], blobs[0])
        XCTAssertEqual(fromExternal.hash, fromSigner.hash)
    }

    func testTrustLineGoesThroughTheExternalSigner() async throws {
        accept()
        let key = privateKey
        let external = StubSigner(publicKey: signer.publicKey) { digest in
            try Crypto.sign(data: digest, privateKey: key, compact: true)
        }

        let fromSigner = try await sender.setTrustLine(signer: signer, currency: "USD", issuer: Fixtures.other, limit: Kit.defaultTrustLimit, memo: nil)
        let fromExternal = try await sender.setTrustLine(signer: external, currency: "USD", issuer: Fixtures.other, limit: Kit.defaultTrustLimit, memo: nil)

        let blobs = submitBlobs()
        XCTAssertEqual(blobs.count, 2)
        XCTAssertEqual(blobs[1], blobs[0])
        XCTAssertEqual(fromExternal.hash, fromSigner.hash)
        XCTAssertEqual(fromExternal.type, "TrustSet")
    }

    func testSignerReceivesTheSigningHashOfTheSubmittedTransaction() async throws {
        accept()
        let key = privateKey
        let digests = Recorder()
        let external = StubSigner(publicKey: signer.publicKey) { digest in
            digests.append(digest)
            return try Crypto.sign(data: digest, privateKey: key, compact: true)
        }

        _ = try await send(signer: external)

        // SHA-512Half of the signing prefix and the transaction without its signature
        let common = TransactionBuilder.Common(account: address, sequence: 5, feeDrops: 12, lastLedgerSequence: 1000 + TransactionSender.lastLedgerOffset, signingPubKeyHex: signer.publicKey.xrpHex, memo: "hi")
        let tx = TransactionBuilder.payment(common: common, destination: Fixtures.other, amount: .xrp(drops: 1_000_000), destinationTag: 42)
        let expected = Hashes.sha512Half(Data([0x53, 0x54, 0x58, 0x00]), try BinarySerializer.serialize(tx))

        XCTAssertEqual(digests.values, [expected])
        XCTAssertEqual(expected.count, 32)
    }

    func testSignatureOfAnotherKeyIsRefused() async throws {
        accept()
        let external = StubSigner(publicKey: signer.publicKey) { digest in
            try Crypto.sign(data: digest, privateKey: Data(repeating: 0x07, count: 32), compact: true)
        }

        await assertThrows(Kit.SignError.invalidSignature) { _ = try await self.send(signer: external) }
        try assertNothingLeftTheDevice()
    }

    func testSignatureOverOtherBytesIsRefused() async throws {
        accept()
        let key = privateKey
        let external = StubSigner(publicKey: signer.publicKey) { _ in
            try Crypto.sign(data: Hashes.sha512Half(Data("something else".utf8)), privateKey: key, compact: true)
        }

        await assertThrows(Kit.SignError.invalidSignature) { _ = try await self.send(signer: external) }
        try assertNothingLeftTheDevice()
    }

    func testNonCanonicalSignatureIsRefused() async throws {
        accept()
        let key = privateKey
        let external = StubSigner(publicKey: signer.publicKey) { digest in
            try SignatureFixtures.highS(Crypto.sign(data: digest, privateKey: key, compact: true))
        }

        await assertThrows(Kit.SignError.invalidSignature) { _ = try await self.send(signer: external) }
        try assertNothingLeftTheDevice()
    }

    func testSignatureOfWrongLengthIsRefused() async throws {
        accept()
        let key = privateKey
        let der = StubSigner(publicKey: signer.publicKey) { digest in
            try Crypto.sign(data: digest, privateKey: key)
        }
        let recoverable = StubSigner(publicKey: signer.publicKey) { digest in
            try Crypto.ellipticSign(digest, privateKey: key)
        }

        await assertThrows(Kit.SignError.invalidSignatureLength) { _ = try await self.send(signer: der) }
        await assertThrows(Kit.SignError.invalidSignatureLength) { _ = try await self.send(signer: recoverable) }
        try assertNothingLeftTheDevice()
    }

    func testSignerErrorIsRethrownUnchanged() async throws {
        accept()
        struct DeviceError: Error, Equatable {
            let code: Int
        }

        let failing = StubSigner(publicKey: signer.publicKey) { _ in throw DeviceError(code: 7) }
        let cancelled = StubSigner(publicKey: signer.publicKey) { _ in throw CancellationError() }

        await assertThrows(DeviceError(code: 7)) { _ = try await self.send(signer: failing) }

        do {
            _ = try await send(signer: cancelled)
            XCTFail("expected a cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }

        try assertNothingLeftTheDevice()
    }

    // a device prompt does not notice the cancellation: the signature still arrives, and is dropped
    func testSendCancelledWhileTheSignerIsOpenSubmitsNothing() async throws {
        accept()
        let key = privateKey
        let gate = Gate()
        let asked = expectation(description: "signer asked")
        let external = StubSigner(publicKey: signer.publicKey) { digest in
            asked.fulfill()
            await gate.wait()
            return try Crypto.sign(data: digest, privateKey: key, compact: true)
        }

        let task = Task { try await self.send(signer: external) }
        await fulfillment(of: [asked], timeout: 5)
        task.cancel()
        gate.open()

        do {
            _ = try await task.value
            XCTFail("expected a cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }

        try assertNothingLeftTheDevice()
    }

    func testSignerOfAnotherAddressIsNotAskedToSign() async throws {
        accept()
        let asked = Recorder()
        let key = Data(repeating: 0x07, count: 32)
        let other = StubSigner(publicKey: Crypto.publicKey(privateKey: key, compressed: true)) { digest in
            asked.append(digest)
            return try Crypto.sign(data: digest, privateKey: key, compact: true)
        }
        let malformed = StubSigner(publicKey: Data(signer.publicKey.dropLast())) { digest in
            asked.append(digest)
            return Data(count: 64)
        }

        await assertThrows(SendError.signerMismatch) { _ = try await self.send(signer: other) }
        await assertThrows(SendError.signerMismatch) { _ = try await self.send(signer: malformed) }

        XCTAssertTrue(asked.values.isEmpty)
        XCTAssertTrue(transport.calls.isEmpty, "nothing is fetched for a signer that cannot sign for this account")
        try assertNothingLeftTheDevice()
    }

    private func assertThrows<E: Error & Equatable>(_ expected: E, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? E, expected, "\(error)", file: file, line: line)
        }
    }
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Data] = []

    func append(_ value: Data) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }

    var values: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

enum HdWalletKitMnemonic {
    static func seed() -> Data? {
        Mnemonic.seed(mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about".split(separator: " ").map(String.init))
    }
}

/// Holds a signer open until the test lets it go, deaf to cancellation like a device callback.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isOpen {
                lock.unlock()
                continuation.resume()
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    func open() {
        lock.lock()
        isOpen = true
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
    }
}
