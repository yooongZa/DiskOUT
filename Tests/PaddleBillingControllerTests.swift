import CryptoKit
import Foundation
import Security

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private final class MemoryBillingSecureStore: BillingSecureStore {
    private let lock = NSLock()
    private var values: [String: Data]
    private let failingAccounts: Set<String>
    private let failingRemovalAccounts: Set<String>
    private var _readAccounts: [String] = []
    private var _writtenAccounts: [String] = []
    private var _removedAccounts: [String] = []

    init(values: [String: Data] = [:],
         failingAccounts: Set<String> = [],
         failingRemovalAccounts: Set<String> = []) {
        self.values = values
        self.failingAccounts = failingAccounts
        self.failingRemovalAccounts = failingRemovalAccounts
    }

    func data(for account: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        _readAccounts.append(account)
        return values[account]
    }

    @discardableResult
    func set(_ data: Data, for account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        _writtenAccounts.append(account)
        if failingAccounts.contains(account) { return false }
        values[account] = data
        return true
    }

    @discardableResult
    func remove(account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        _removedAccounts.append(account)
        if failingRemovalAccounts.contains(account) { return false }
        values.removeValue(forKey: account)
        return true
    }

    var readAccounts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _readAccounts
    }

    var writtenAccounts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _writtenAccounts
    }

    var removedAccounts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _removedAccounts
    }
}

/// Model OSStatus failures without accessing the user's login Keychain. Writes still succeed.
private final class FaultingBillingStore: BillingSecureStore {
    let storage: MemoryBillingSecureStore
    var readFailure: (account: String, status: OSStatus)?

    init(values: [String: Data]) { storage = MemoryBillingSecureStore(values: values) }

    func data(for account: String) throws -> Data? {
        if let failure = readFailure, account == failure.account {
            return try KeychainBillingSecureStore.readResult(status: failure.status, result: nil)
        }
        let value = storage.data(for: account)
        return try KeychainBillingSecureStore.readResult(
            status: value == nil ? errSecItemNotFound : errSecSuccess, result: value as NSData?)
    }

    func set(_ data: Data, for account: String) -> Bool { storage.set(data, for: account) }
    func remove(account: String) -> Bool { storage.remove(account: account) }
}

private final class StubURLProtocol: URLProtocol {
    private static let sessionHeaderName = "X-DiskOUT-Test-Session"

    struct Plan {
        let delay: TimeInterval
        let statusCode: Int
        let data: Data
        let deliveryGate: DispatchSemaphore?

        init(delay: TimeInterval = 0,
             statusCode: Int = 200,
             data: Data,
             deliveryGate: DispatchSemaphore? = nil) {
            self.delay = delay
            self.statusCode = statusCode
            self.data = data
            self.deliveryGate = deliveryGate
        }
    }

    private static let stateLock = NSLock()
    private static var responder: ((Int, URLRequest) -> Plan)?
    private static var _requestCount = 0
    private static var _deliveryAttemptCount = 0
    private static var _requests: [URLRequest] = []
    private static var _currentSessionID = ""
    private static var _responseGeneration = 0

    private let instanceLock = NSLock()
    private var stopped = false

    static var requestCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _requestCount
    }

    static var deliveryAttemptCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _deliveryAttemptCount
    }

    static var requests: [URLRequest] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _requests
    }

    static var sessionHeaders: [AnyHashable: Any] {
        stateLock.withLock {
            _currentSessionID = UUID().uuidString
            _responseGeneration += 1
            _requestCount = 0
            _deliveryAttemptCount = 0
            _requests = []
            return [sessionHeaderName: _currentSessionID]
        }
    }

    static func reset(
        preservingSession: Bool = false,
        responder: @escaping (Int, URLRequest) -> Plan
    ) {
        stateLock.lock()
        defer { stateLock.unlock() }
        if !preservingSession {
            _currentSessionID = ""
        }
        _responseGeneration += 1
        self.responder = responder
        _requestCount = 0
        _deliveryAttemptCount = 0
        _requests = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var capturedRequest = request
        if capturedRequest.httpBody == nil, let stream = capturedRequest.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var body = Data()
            var buffer = [UInt8](repeating: 0, count: 1_024)
            while true {
                let readCount = stream.read(&buffer, maxLength: buffer.count)
                if readCount <= 0 { break }
                body.append(buffer, count: readCount)
            }
            capturedRequest.httpBody = body
            capturedRequest.httpBodyStream = nil
        }
        let entry: (Int, Int, (Int, URLRequest) -> Plan)? = Self.stateLock.withLock {
            guard capturedRequest.value(forHTTPHeaderField: Self.sessionHeaderName)
                    == Self._currentSessionID,
                  let responder = Self.responder else { return nil }
            let index = Self._requestCount
            Self._requestCount += 1
            Self._requests.append(capturedRequest)
            return (index, Self._responseGeneration, responder)
        }
        guard let (index, generation, responder) = entry else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        let plan = responder(index, capturedRequest)

        DispatchQueue.global().asyncAfter(deadline: .now() + plan.delay) { [self] in
            plan.deliveryGate?.wait()
            Self.stateLock.withLock {
                if Self._responseGeneration == generation {
                    Self._deliveryAttemptCount += 1
                }
            }
            let wasStopped = instanceLock.withLock { stopped }
            guard !wasStopped else { return }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: plan.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: plan.data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        instanceLock.withLock { stopped = true }
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}

private final class TestBillingScheduledAction: BillingScheduledAction {
    private(set) var isCancelled = false

    func cancel() {
        isCancelled = true
    }
}

private final class TestBillingScheduler: BillingScheduling {
    private struct Entry {
        let deadline: Date
        let sequence: Int
        let token: TestBillingScheduledAction
        let action: () -> Void
    }

    private var entries: [Entry] = []
    private var nextSequence = 0
    private(set) var now: Date
    private(set) var wallDeadlines: [Date] = []

    init(now: Date) {
        self.now = now
    }

    @discardableResult
    func schedule(_ deadline: BillingDeadline,
                  action: @escaping () -> Void) -> BillingScheduledAction {
        let token = TestBillingScheduledAction()
        let date: Date
        switch deadline {
        case .at(let value):
            date = value
            wallDeadlines.append(value)
        case .after(let delay): date = now.addingTimeInterval(max(0, delay))
        }
        entries.append(Entry(
            deadline: date,
            sequence: nextSequence,
            token: token,
            action: action
        ))
        nextSequence += 1
        return token
    }

    var pendingActionCount: Int {
        entries.lazy.filter { !$0.token.isCancelled }.count
    }

    func sleepWithoutRunningTimers(for interval: TimeInterval) {
        now = now.addingTimeInterval(interval)
    }

    func deliverPendingTimerEarly() {
        guard let index = entries.firstIndex(where: { !$0.token.isCancelled }) else { return }
        entries.remove(at: index).action()
    }

    func advance(by interval: TimeInterval) {
        precondition(Thread.isMainThread)
        let target = now.addingTimeInterval(interval)

        while let nextIndex = entries.indices
            .filter({ !entries[$0].token.isCancelled && entries[$0].deadline <= target })
            .min(by: {
                let lhs = entries[$0]
                let rhs = entries[$1]
                if lhs.deadline == rhs.deadline { return lhs.sequence < rhs.sequence }
                return lhs.deadline < rhs.deadline
            }) {
            let entry = entries.remove(at: nextIndex)
            now = max(now, entry.deadline)
            if !entry.token.isCancelled {
                entry.action()
            }
        }

        now = target
        entries.removeAll { $0.token.isCancelled }
    }
}

@main
private enum PaddleBillingControllerTests {
    private static let installationID = "11111111-2222-4333-8444-555555555555"
    private static let oneTimePriceID = "pri_abcdefghijklmnopqrstuvwxyz"

    private struct SignedEnvelope: Codable {
        var payload: String
        var signature: String
    }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        configuration.httpAdditionalHeaders = StubURLProtocol.sessionHeaders
        return URLSession(configuration: configuration)
    }

    private static func makeConfiguration(
        publicKey: Curve25519.Signing.PublicKey
    ) -> PaddleBillingConfiguration {
        PaddleBillingConfiguration(infoDictionary: [
            "DiskOUTBillingBaseURL": "https://billing.test",
            "DiskOUTPaddleOneTimePriceID": oneTimePriceID,
            "DiskOUTEntitlementPublicKey": publicKey.rawRepresentation.base64EncodedString(),
        ])
    }

    private static func makeStore(cachedEntitlement: Data? = nil) -> MemoryBillingSecureStore {
        var values = ["installation-id": Data(installationID.utf8)]
        if let cachedEntitlement {
            values["entitlement-envelope"] = cachedEntitlement
        }
        return MemoryBillingSecureStore(values: values)
    }

    private static func signedEnvelope(
        status: PremiumEntitlementStatus,
        key: Curve25519.Signing.PrivateKey,
        schemaVersion: Int = 2,
        installID: String = installationID,
        priceID: String = oneTimePriceID,
        entitlement: String = "perpetual",
        issuedAt: Date = Date(),
        expiresAt: Date = Date().addingTimeInterval(60)
    ) throws -> Data {
        let payload = PremiumAccessPayload(
            schemaVersion: schemaVersion,
            installID: installID,
            status: status,
            priceID: priceID,
            entitlement: entitlement,
            issuedAt: issuedAt,
            expiresAt: expiresAt
        )
        let payloadEncoder = JSONEncoder()
        payloadEncoder.outputFormatting = [.sortedKeys]
        payloadEncoder.dateEncodingStrategy = .custom { date, encoder in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        let payloadData = try payloadEncoder.encode(payload)
        let signature = try key.signature(for: payloadData)
        return try JSONEncoder().encode(SignedEnvelope(
            payload: payloadData.base64EncodedString(),
            signature: signature.base64EncodedString()
        ))
    }

    private static func tamperingSignature(in data: Data) throws -> Data {
        var envelope = try JSONDecoder().decode(SignedEnvelope.self, from: data)
        var signature = Data(base64Encoded: envelope.signature)!
        signature[signature.startIndex] ^= 0x01
        envelope.signature = signature.base64EncodedString()
        return try JSONEncoder().encode(envelope)
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    private static func waitUntil(
        timeout: TimeInterval = 2,
        _ condition: () -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        return condition()
    }

    private static func pumpMainRunLoop(for duration: TimeInterval) {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: min(deadline, Date().addingTimeInterval(0.005)))
        }
    }

    private static func testMissingConfigurationFailsClosedWithoutNetwork() {
        let publicKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        let fields = [
            ("DiskOUTBillingBaseURL", "https://billing.test"),
            ("DiskOUTPaddleOneTimePriceID", oneTimePriceID),
            ("DiskOUTEntitlementPublicKey", publicKey),
        ]
        // 97b20853: starting an incompletely configured app must leave the Keychain alone.
        for mask in 0..<(1 << fields.count) {
            var settings: [String: Any] = [:]
            for (i, field) in fields.enumerated() where mask & (1 << i) != 0 {
                settings[field.0] = field.1
            }
            let configuration = PaddleBillingConfiguration(infoDictionary: settings)
            if settings.count == fields.count {
                expect(configuration.isConfigured, "complete billing fixture must be usable")
            } else {
                verifyDisabledBilling(configuration, fields: settings.keys.sorted())
            }
        }
    }

    private static func verifyDisabledBilling(_ configuration: PaddleBillingConfiguration, fields: [String]) {
        StubURLProtocol.reset { _, _ in
            StubURLProtocol.Plan(data: Data())
        }
        let session = makeSession()
        let store = makeStore()
        let controller = PaddleBillingController(
            configuration: configuration,
            secureStore: store,
            session: session,
            purchasePollDelays: [0.001]
        )
        var pollingChanges: [Bool] = []
        controller.onPurchasePollingChanged = { pollingChanges.append($0) }

        controller.start()
        controller.startPurchasePolling()
        pumpMainRunLoop(for: 0.03)

        expect(!controller.isConfigured, "incomplete configuration \(fields)")
        expect(!controller.hasPremiumAccess, "incomplete configuration granted access \(fields)")
        expect(StubURLProtocol.requestCount == 0, "incomplete configuration sent a request \(fields)")
        expect(store.readAccounts.isEmpty, "incomplete configuration read Keychain \(fields)")
        expect(store.writtenAccounts.isEmpty, "incomplete configuration wrote Keychain \(fields)")
        expect(!controller.isPurchasePolling && pollingChanges.isEmpty,
               "incomplete configuration started purchase polling \(fields)")
        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testConfigurationRejectsMalformedPublicSettingsAndPreservesBasePath() {
        let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        func configuration(baseURL: String, priceID: String = oneTimePriceID) -> PaddleBillingConfiguration {
            PaddleBillingConfiguration(infoDictionary: [
                "DiskOUTBillingBaseURL": baseURL,
                "DiskOUTPaddleOneTimePriceID": priceID,
                "DiskOUTEntitlementPublicKey": key,
            ])
        }

        let valid = configuration(baseURL: "https://billing.test/tenant/root/")
        expect(valid.isConfigured, "exact Paddle price ID and credential-free HTTPS base URL configure billing")
        expect(valid.entitlementURL()?.absoluteString ==
               "https://billing.test/tenant/root/v1/entitlement",
               "entitlement endpoint preserves the configured base path")
        expect(valid.restoreURL()?.absoluteString == "https://billing.test/tenant/root/v1/restore",
               "restore endpoint preserves the configured base path")
        expect(valid.portalURL()?.absoluteString == "https://billing.test/tenant/root/v1/portal",
               "portal endpoint preserves the configured base path")
        let checkout = valid.checkoutURL(
            installationID: installationID,
            bindingSecret: String(repeating: "B", count: 43)
        )
        expect(checkout?.path == "/tenant/root/checkout" && checkout?.query == nil,
               "checkout endpoint preserves the base path without putting credentials in the query")

        for invalidURL in [
            "http://billing.test/api",
            "https://user:password@billing.test/api",
            "https://billing.test/api?token=secret",
            "https://billing.test/api#secret",
        ] {
            expect(!configuration(baseURL: invalidURL).isConfigured,
                   "billing base URL rejects HTTP, credentials, query, and fragment: \(invalidURL)")
        }
        expect(configuration(baseURL: "http://localhost:8787/test").isConfigured,
               "localhost HTTP remains available for billing integration tests")

        for invalidPriceID in [
            "pri_",
            "pri_abcdefghijklmnopqrstuvwxy",
            "pri_abcdefghijklmnopqrstuvwxyz0",
            "pri_abcdefghijklmnopqrstuvw_y",
            "pri_ABCDEFGHIJKLMNOPQRSTUVWXY0",
            "REPLACE_WITH_PADDLE_ONE_TIME_PRICE_ID",
        ] {
            expect(!configuration(baseURL: "https://billing.test", priceID: invalidPriceID).isConfigured,
                   "malformed or placeholder Paddle price ID fails closed: \(invalidPriceID)")
        }
    }

    private static func testBindingCredentialPersistenceFailsClosed() {
        let key = Curve25519.Signing.PrivateKey()
        let store = MemoryBillingSecureStore(
            values: ["installation-id": Data(installationID.utf8)],
            failingAccounts: ["binding-secret"]
        )
        let session = makeSession()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: store,
            session: session
        )

        controller.start()
        expect(!controller.isConfigured, "binding credential persistence failure disables billing")
        expect(controller.checkoutURL == nil, "checkout is hidden when its binding credential cannot persist")
        expect(!controller.canOpenPurchaseDetails, "purchase details fail closed without a persisted credential")
        expect(StubURLProtocol.requestCount == 0, "binding credential failure performs no network request")
        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testReadErrorsPreserveExistingBillingCredentials() throws {
        let key = Curve25519.Signing.PrivateKey()
        let configuration = makeConfiguration(publicKey: key.publicKey)
        let secret = String(repeating: "Z", count: 43)
        let values = ["installation-id": Data(installationID.utf8), "binding-secret": Data(secret.utf8)]
        let active = try signedEnvelope(status: .active, key: key)
        for account in ["installation-id", "binding-secret", "portal-secret"] {
            for status in [errSecAuthFailed, errSecInteractionNotAllowed, errSecNotAvailable, errSecSuccess] {
                StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(data: active) }
                let session = makeSession()
                let store = FaultingBillingStore(values: values)
                // errSecSuccess with no Data also fails closed.
                store.readFailure = (account, status)
                let controller = PaddleBillingController(configuration: configuration, secureStore: store, session: session)
                controller.start()
                expect(!controller.isConfigured && controller.recoveryCode == nil, "a failed read blocks checkout")
                expect(store.storage.writtenAccounts.isEmpty && store.storage.removedAccounts.isEmpty,
                       "no mutation after a failed credential read")
                expect(StubURLProtocol.requestCount == 0, "no refresh with unverified credentials")
                store.readFailure = nil
                controller.reconcileLease()
                if status == errSecInteractionNotAllowed || status == errSecNotAvailable {
                    expect(controller.installationID == installationID && controller.recoveryCode == "DOUT1.\(secret)",
                           "unlock recovers the same installation and recovery code")
                    expect(waitUntil { controller.hasPremiumAccess }, "unlock loads the existing entitlement")
                } else {
                    expect(!controller.isConfigured, "no automatic retry after access denial or invalid data")
                }
                expect(values.allSatisfy { store.storage.data(for: $0.key) == $0.value },
                       "neither the binding secret nor the installation ID was overwritten")
                controller.stop()
                session.invalidateAndCancel()
            }
        }
        let store = FaultingBillingStore(values: ["binding-secret": Data(secret.utf8)])
        store.readFailure = ("binding-secret", errSecInteractionNotAllowed)
        let controller = PaddleBillingController(configuration: configuration, secureStore: store, session: makeSession())
        expect(!controller.isConfigured && store.storage.writtenAccounts.isEmpty,
               "missing installation does not authorize overwriting an unreadable secret")
        controller.stop()

        let attempt = Data("prior restore attempt".utf8)
        let restoreStore = FaultingBillingStore(values: values.merging(["restore-attempt": attempt]) { _, new in new })
        restoreStore.readFailure = ("restore-attempt", errSecInteractionNotAllowed)
        let session = makeSession()
        let restore = PaddleBillingController(configuration: configuration, secureStore: restoreStore, session: session)
        var outcome: PurchaseRestoreResult?
        restore.restorePurchase(using: "DOUT1." + String(repeating: "B", count: 43)) { outcome = $0 }
        expect(outcome == .failed && restoreStore.storage.writtenAccounts.isEmpty &&
               restoreStore.storage.data(for: "restore-attempt") == attempt,
               "a transient Keychain read error cannot replace a pending restore request ID")
        restore.stop()
        session.invalidateAndCancel()
    }

    private static func testInstallationIDPersistenceFailsClosed() {
        StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(data: Data()) }
        let key = Curve25519.Signing.PrivateKey()
        let store = MemoryBillingSecureStore(failingAccounts: ["installation-id"])
        let session = makeSession()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: store,
            session: session
        )

        controller.start()
        expect(!controller.isConfigured, "installation ID persistence failure disables billing")
        expect(controller.checkoutURL == nil, "unpersisted installation ID cannot enter checkout")
        expect(controller.recoveryCode == nil, "unpersisted installation ID exposes no recovery code")
        pumpMainRunLoop(for: 0.03)
        expect(StubURLProtocol.requestCount == 0, "installation ID failure performs no network request")
        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testLegacyPortalCredentialCreatesFreshBindingWithoutDeletingLegacy() {
        let key = Curve25519.Signing.PrivateKey()
        let legacySecret = String(repeating: "L", count: 43)
        let store = MemoryBillingSecureStore(values: [
            "installation-id": Data(installationID.utf8),
            "portal-secret": Data(legacySecret.utf8),
        ])
        let session = makeSession()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: store,
            session: session
        )

        let bindingSecret = String(
            data: store.data(for: "binding-secret") ?? Data(),
            encoding: .utf8
        ) ?? ""
        expect(controller.isConfigured, "legacy installation receives a fresh v2 binding credential")
        expect(bindingSecret.count == 43 && bindingSecret != legacySecret,
               "legacy portal credential is never reused as the v2 binding credential")
        expect(store.data(for: "portal-secret") == Data(legacySecret.utf8),
               "legacy credential remains intact for subscription-era compatibility")
        expect(controller.recoveryCode == "DOUT1.\(bindingSecret)",
               "recovery code exposes only the newly generated v2 credential")
        expect(!store.removedAccounts.contains("portal-secret"),
               "legacy credential is never deleted during v2 credential creation")
        controller.stop()
        session.invalidateAndCancel()

        let copiedStore = MemoryBillingSecureStore(values: [
            "installation-id": Data(installationID.utf8),
            "binding-secret": Data(legacySecret.utf8),
            "portal-secret": Data(legacySecret.utf8),
        ])
        let copiedSession = makeSession()
        let repairedController = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: copiedStore,
            session: copiedSession
        )
        let repairedBinding = String(
            data: copiedStore.data(for: "binding-secret") ?? Data(),
            encoding: .utf8
        ) ?? ""
        expect(repairedController.isConfigured && repairedBinding.count == 43,
               "previously copied legacy credential is repaired with a valid v2 secret")
        expect(repairedBinding != legacySecret,
               "repair path also prevents legacy portal credential reuse")
        expect(copiedStore.data(for: "portal-secret") == Data(legacySecret.utf8),
               "repair path preserves the legacy credential")
        repairedController.stop()
        copiedSession.invalidateAndCancel()

        let failingCopiedStore = MemoryBillingSecureStore(
            values: [
                "installation-id": Data(installationID.utf8),
                "binding-secret": Data(legacySecret.utf8),
                "portal-secret": Data(legacySecret.utf8),
            ],
            failingAccounts: ["binding-secret"]
        )
        let failingCopiedSession = makeSession()
        let failedRepairController = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: failingCopiedStore,
            session: failingCopiedSession
        )
        expect(!failedRepairController.isConfigured,
               "failed rotation of an exactly copied legacy credential fails closed")
        expect(failingCopiedStore.data(for: "binding-secret") == Data(legacySecret.utf8),
               "failed rotation never pretends the legacy copy became a v2 credential")
        expect(failingCopiedStore.data(for: "portal-secret") == Data(legacySecret.utf8),
               "failed rotation still preserves the legacy credential")
        failedRepairController.stop()
        failingCopiedSession.invalidateAndCancel()
    }

    private static func testMissingInstallationRotatesSurvivingBindingSecret() throws {
        let key = Curve25519.Signing.PrivateKey()
        let oldSecret = String(repeating: "G", count: 43)
        let store = MemoryBillingSecureStore(values: [
            "binding-secret": Data(oldSecret.utf8),
        ])
        let session = makeSession()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: store,
            session: session
        )
        let newSecret = String(data: store.data(for: "binding-secret") ?? Data(), encoding: .utf8) ?? ""

        expect(controller.isConfigured, "missing installation ID creates a new persistent credential pair")
        expect(controller.installationID != installationID && UUID(uuidString: controller.installationID) != nil,
               "missing installation ID is replaced with a fresh UUID")
        expect(newSecret.count == 43 && newSecret != oldSecret,
               "surviving old binding secret rotates before pairing with the new installation")
        expect(controller.recoveryCode == "DOUT1.\(newSecret)",
               "current recovery code exposes only the rotated binding secret")

        let request = PaddleBillingController.makeRestoreRequest(
            url: URL(string: "https://billing.test/v1/restore")!,
            installationID: controller.installationID,
            sourceSecret: oldSecret,
            requestID: UUID().uuidString.lowercased(),
            currentBindingSecret: newSecret
        )!
        let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
        expect(body?["new_credential_sha256"] as? String == sha256Hex(Data(newSecret.utf8)),
               "restore binds the rotated current credential hash")
        expect(body?["new_credential_sha256"] as? String != sha256Hex(Data(oldSecret.utf8)),
               "restore never sends an oldHash-equals-newHash request")
        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testValidSignedActiveLeaseGrants() throws {
        let key = Curve25519.Signing.PrivateKey()
        let envelope = try signedEnvelope(status: .active, key: key)
        StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(data: envelope) }
        let session = makeSession()
        let store = makeStore()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: store,
            session: session
        )
        var result: Bool?

        controller.refresh { result = $0 }
        expect(waitUntil { result != nil }, "signed active refresh completes")
        expect(result == true, "signed active response is accepted")
        expect(controller.hasPremiumAccess, "signed active lease grants Premium")
        expect(controller.entitlementStatus == .active, "active status is retained")
        expect(store.data(for: "entitlement-envelope") == envelope, "verified envelope is cached")
        expect(StubURLProtocol.requests.count == 1, "active refresh uses one request")
        let request = StubURLProtocol.requests[0]
        let bindingSecret = String(data: store.data(for: "binding-secret") ?? Data(), encoding: .utf8)
        expect(request.httpMethod == "POST", "entitlement refresh uses POST")
        expect(request.url?.path == "/v1/entitlement", "installation ID is absent from entitlement URL")
        expect(request.value(forHTTPHeaderField: "X-DiskOUT-Install-ID") == installationID,
               "entitlement refresh sends installation ID in a header")
        expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(bindingSecret ?? "")",
               "entitlement refresh authenticates with the persisted binding secret")
        expect(request.httpBody == nil, "entitlement refresh sends no raw credential body")
        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testConcurrentRefreshIsSingleFlight() throws {
        let key = Curve25519.Signing.PrivateKey()
        let envelope = try signedEnvelope(status: .active, key: key)
        StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(delay: 0.04, data: envelope) }
        let session = makeSession()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: makeStore(),
            session: session
        )
        var results: [Bool] = []

        controller.refresh { results.append($0) }
        controller.refresh { results.append($0) }

        expect(waitUntil { results.count == 2 }, "both coalesced refresh callbacks complete")
        expect(results == [true, true], "both coalesced refresh callbacks receive success")
        expect(StubURLProtocol.requestCount == 1, "concurrent refresh uses one network request")
        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testTamperedRefreshPreservesCachedLease() throws {
        let key = Curve25519.Signing.PrivateKey()
        let cached = try signedEnvelope(status: .active, key: key)
        let tampered = try tamperingSignature(in: cached)
        StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(data: tampered) }
        let session = makeSession()
        let store = makeStore(cachedEntitlement: cached)
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: store,
            session: session
        )
        var joinedRefreshResult: Bool?

        controller.start()
        expect(controller.hasPremiumAccess, "valid cached lease grants synchronously at start")
        controller.refresh { joinedRefreshResult = $0 }

        expect(waitUntil { joinedRefreshResult != nil }, "tampered refresh completes")
        expect(joinedRefreshResult == false, "tampered response reports refresh failure")
        expect(controller.hasPremiumAccess, "tampered response preserves unexpired cached access")
        expect(controller.entitlementStatus == .active, "tampered response preserves cached status")
        expect(store.data(for: "entitlement-envelope") == cached, "tampered response is not cached")
        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testSignedWrongBindingPreservesCachedLease() throws {
        let key = Curve25519.Signing.PrivateKey()
        let cached = try signedEnvelope(status: .active, key: key)
        let wrongInstall = try signedEnvelope(
            status: .active,
            key: key,
            installID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        )
        StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(data: wrongInstall) }
        let session = makeSession()
        let store = makeStore(cachedEntitlement: cached)
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: store,
            session: session
        )
        var result: Bool?

        controller.start()
        expect(controller.hasPremiumAccess, "cached bound lease starts granted")
        controller.refresh { result = $0 }

        expect(waitUntil { result != nil }, "wrong-binding refresh completes")
        expect(result == false, "signed response for another install is rejected")
        expect(controller.hasPremiumAccess, "wrong-binding response preserves cached access")
        expect(store.data(for: "entitlement-envelope") == cached,
               "wrong-binding response cannot replace the cached lease")
        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testSignedInvalidV2PayloadsFailClosed() throws {
        let key = Curve25519.Signing.PrivateKey()
        let now = Date()
        let invalidPayloads: [(String, Data)] = [
            ("schema", try signedEnvelope(status: .active, key: key, schemaVersion: 1)),
            ("price", try signedEnvelope(status: .active, key: key, priceID: "pri_wrong_one_time")),
            ("entitlement", try signedEnvelope(status: .active, key: key, entitlement: "subscription")),
            ("issued_at", try signedEnvelope(
                status: .active,
                key: key,
                issuedAt: now.addingTimeInterval(5 * 60 + 1),
                expiresAt: now.addingTimeInterval(10 * 60)
            )),
            ("duration", try signedEnvelope(
                status: .active,
                key: key,
                issuedAt: now,
                expiresAt: now.addingTimeInterval(30 * 24 * 60 * 60 + 1)
            )),
        ]

        for (label, envelope) in invalidPayloads {
            StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(data: envelope) }
            let session = makeSession()
            let store = makeStore()
            let controller = PaddleBillingController(
                configuration: makeConfiguration(publicKey: key.publicKey),
                secureStore: store,
                session: session
            )
            var result: Bool?

            controller.refresh { result = $0 }
            expect(waitUntil { result != nil }, "signed invalid \(label) refresh completes")
            expect(result == false, "signed invalid \(label) payload is rejected")
            expect(!controller.hasPremiumAccess, "signed invalid \(label) payload cannot grant")
            expect(store.data(for: "entitlement-envelope") == nil,
                   "signed invalid \(label) payload is not cached")
            controller.stop()
            session.invalidateAndCancel()
        }
    }

    private static func testSignedRefundedLeaseRevokes() throws {
        let key = Curve25519.Signing.PrivateKey()
        let cached = try signedEnvelope(status: .active, key: key)
        let refunded = try signedEnvelope(status: .refunded, key: key)
        StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(data: refunded) }
        let session = makeSession()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: makeStore(cachedEntitlement: cached),
            session: session
        )
        var result: Bool?

        controller.start()
        expect(controller.hasPremiumAccess, "cached active lease starts granted")
        controller.refresh { result = $0 }

        expect(waitUntil { result != nil }, "signed refunded refresh completes")
        expect(result == true, "valid signed refunded response is a successful refresh")
        expect(!controller.hasPremiumAccess, "signed refunded response revokes Premium")
        expect(controller.entitlementStatus == .refunded, "refunded status is retained")
        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testSignedChargebackLeaseRevokes() throws {
        let key = Curve25519.Signing.PrivateKey()
        let cached = try signedEnvelope(status: .active, key: key)
        let chargeback = try signedEnvelope(status: .chargeback, key: key)
        StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(data: chargeback) }
        let session = makeSession()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: makeStore(cachedEntitlement: cached),
            session: session
        )
        var result: Bool?

        controller.start()
        expect(controller.hasPremiumAccess, "cached active lease starts granted before chargeback refresh")
        controller.refresh { result = $0 }

        expect(waitUntil { result != nil }, "signed chargeback refresh completes")
        expect(result == true, "valid signed chargeback is a successful denial refresh")
        expect(!controller.hasPremiumAccess, "signed chargeback revokes Premium")
        expect(controller.entitlementStatus == .chargeback, "chargeback status is retained")
        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testDenialPersistenceFailureRemovesStaleGrant() throws {
        let key = Curve25519.Signing.PrivateKey()
        let cached = try signedEnvelope(status: .active, key: key)
        let refunded = try signedEnvelope(status: .refunded, key: key)
        StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(data: refunded) }
        let session = makeSession()
        let store = MemoryBillingSecureStore(
            values: [
                "installation-id": Data(installationID.utf8),
                "entitlement-envelope": cached,
            ],
            failingAccounts: ["entitlement-envelope"]
        )
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: store,
            session: session
        )

        controller.start()
        expect(controller.hasPremiumAccess, "cached active grant is applied before denial refresh")
        expect(waitUntil { !controller.hasPremiumAccess }, "signed refund revokes the current session")
        expect(store.removedAccounts.contains("entitlement-envelope"),
               "a failed denial write removes the stale active envelope")
        expect(store.data(for: "entitlement-envelope") == nil,
               "failed denial write cannot leave the old active envelope behind")
        controller.stop()
        session.invalidateAndCancel()

        StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(statusCode: 503, data: Data()) }
        let relaunchSession = makeSession()
        let relaunched = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: store,
            session: relaunchSession
        )
        relaunched.start()
        expect(!relaunched.hasPremiumAccess,
               "relaunch cannot reactivate a stale cached grant after denial persistence failure")
        relaunched.stop()
        relaunchSession.invalidateAndCancel()
    }

    private static func testUnwritableRevocationCannotReviveOldGrant() throws {
        let key = Curve25519.Signing.PrivateKey()
        let cached = try signedEnvelope(status: .active, key: key)
        let denial = try signedEnvelope(status: .refunded, key: key)
        let domain = "DiskOUT.BillingTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let store = MemoryBillingSecureStore(values: [
            "installation-id": Data(installationID.utf8), "entitlement-envelope": cached
        ], failingAccounts: ["entitlement-envelope"], failingRemovalAccounts: ["entitlement-envelope"])
        let config = makeConfiguration(publicKey: key.publicKey)
        StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(data: denial) }
        let session = makeSession()
        let controller = PaddleBillingController(configuration: config, secureStore: store,
                                                 defaults: defaults, session: session)
        controller.start()
        expect(controller.hasPremiumAccess, "verified cache loaded before refund")
        expect(waitUntil { controller.entitlementStatus == .refunded }, "verified refund applied in memory")
        expect(store.data(for: "entitlement-envelope") == cached, "both secure store operations failed")
        controller.stop()
        session.invalidateAndCancel()

        StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(statusCode: 503, data: Data()) }
        let offline = makeSession()
        let second = PaddleBillingController(configuration: config, secureStore: store,
                                             defaults: defaults, session: offline)
        second.start()
        expect(!second.hasPremiumAccess, "an unwritable revocation suppresses the stale grant at launch")
        second.stop()
        offline.invalidateAndCancel()
    }

    private static func testOfflineLegacyPurchaseRequiresVerifiedLocalRecord() throws {
        let key = Curve25519.Signing.PrivateKey()
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let issued = now.addingTimeInterval(-400 * 86_400)
        let expiry = issued.addingTimeInterval(30 * 86_400)
        let valid = try signedEnvelope(status: .active, key: key, issuedAt: issued, expiresAt: expiry)
        let invalid: [Data?] = [
            nil, try tamperingSignature(in: valid),
            try signedEnvelope(status: .active, key: key, installID: "other", issuedAt: issued, expiresAt: expiry),
            try signedEnvelope(status: .active, key: key, priceID: "other", issuedAt: issued, expiresAt: expiry),
            try signedEnvelope(status: .active, key: key, issuedAt: issued, expiresAt: expiry.addingTimeInterval(1)),
            try signedEnvelope(status: .refunded, key: key, issuedAt: issued, expiresAt: issued.addingTimeInterval(900)),
        ]
        for candidate in invalid + [valid] {
            StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(data: valid) }
            let session = makeSession()
            let clock = TestBillingScheduler(now: now)
            let controller = PaddleBillingController(configuration: makeConfiguration(publicKey: key.publicKey),
                secureStore: makeStore(cachedEntitlement: candidate), session: session, scheduler: clock)
            let expected = candidate == valid
            controller.start()
            expect(controller.hasPremiumAccess == expected, "only a bound perpetual purchase survives offline")
            var result: Bool?
            controller.refresh { result = $0 }
            expect(waitUntil { result != nil } && result == false, "expired network envelope never accepted")
            expect(controller.hasPremiumAccess == expected && controller.ownedCharacterPacks.isEmpty,
                   "legacy cache does not grant any seasonal product")
            controller.stop()
            session.invalidateAndCancel()
        }
    }

    private static func testAutomaticRenewalExtendsActiveLease() throws {
        let key = Curve25519.Signing.PrivateKey()
        let base = Date(timeIntervalSince1970: 2_000_000_000)
        let scheduler = TestBillingScheduler(now: base)
        let initial = try signedEnvelope(
            status: .active,
            key: key,
            issuedAt: base,
            expiresAt: base.addingTimeInterval(100)
        )
        let renewed = try signedEnvelope(
            status: .active,
            key: key,
            issuedAt: base.addingTimeInterval(50),
            expiresAt: base.addingTimeInterval(200)
        )
        StubURLProtocol.reset { index, _ in
            StubURLProtocol.Plan(data: index == 0 ? initial : renewed)
        }
        let session = makeSession()
        let store = makeStore()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: store,
            session: session,
            scheduler: scheduler,
            refreshSchedule: PaddleBillingRefreshSchedule(
                renewalLeadFraction: 0.5,
                maximumRenewalLeadTime: 100,
                minimumRenewalDelay: 0.1,
                renewalRetryDelays: [1]
            )
        )
        var initialResult: Bool?

        controller.refresh { initialResult = $0 }
        expect(waitUntil { initialResult != nil }, "initial lease refresh completes")
        expect(controller.hasPremiumAccess, "initial lease grants before renewal")
        scheduler.advance(by: 49.9)
        expect(StubURLProtocol.requestCount == 1, "renewal does not run before its deadline")

        scheduler.advance(by: 0.1)
        expect(waitUntil { StubURLProtocol.requestCount == 2 }, "renewal runs before lease expiry")
        expect(waitUntil { store.data(for: "entitlement-envelope") == renewed },
               "renewal stores the extended signed lease")
        expect(controller.hasPremiumAccess, "successful renewal keeps Premium continuously granted")

        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testPerpetualLeaseRefreshesEveryTwentyFourHours() throws {
        let key = Curve25519.Signing.PrivateKey()
        let base = Date(timeIntervalSince1970: 2_000_100_000)
        let scheduler = TestBillingScheduler(now: base)
        let initial = try signedEnvelope(
            status: .active,
            key: key,
            issuedAt: base,
            expiresAt: base.addingTimeInterval(30 * 24 * 60 * 60)
        )
        let renewed = try signedEnvelope(
            status: .active,
            key: key,
            issuedAt: base.addingTimeInterval(24 * 60 * 60),
            expiresAt: base.addingTimeInterval(31 * 24 * 60 * 60)
        )
        StubURLProtocol.reset { index, _ in
            StubURLProtocol.Plan(data: index == 0 ? initial : renewed)
        }
        let session = makeSession()
        let store = makeStore()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: store,
            session: session,
            scheduler: scheduler
        )
        var initialResult: Bool?

        controller.refresh { initialResult = $0 }
        expect(waitUntil { initialResult != nil }, "30-day perpetual lease refresh completes")
        scheduler.advance(by: 24 * 60 * 60 - 0.001)
        expect(StubURLProtocol.requestCount == 1, "daily refresh does not run before 24 hours")
        scheduler.advance(by: 0.002)
        expect(waitUntil { StubURLProtocol.requestCount == 2 }, "daily refund check runs at 24 hours")
        expect(waitUntil { store.data(for: "entitlement-envelope") == renewed },
               "daily refresh persists the renewed perpetual lease")
        expect(controller.hasPremiumAccess, "daily renewal keeps access continuous")
        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testLeaseReconciliationAfterSleepingThroughDeadlines() throws {
        let key = Curve25519.Signing.PrivateKey()
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let clock = TestBillingScheduler(now: start)
        let day: TimeInterval = 86_400
        let expiry = start.addingTimeInterval(30 * day)
        let lease = try signedEnvelope(status: .active, key: key, issuedAt: start, expiresAt: expiry)
        let offline = StubURLProtocol.Plan(statusCode: 503, data: Data())
        StubURLProtocol.reset { index, _ in index == 0 ? StubURLProtocol.Plan(data: lease) : offline }
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let controller = PaddleBillingController(configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: makeStore(), session: session, scheduler: clock)
        var grants: [Bool] = []
        controller.onAccessChanged = { grants.append($0) }
        controller.start()
        expect(waitUntil { controller.hasPremiumAccess }, "valid lease applies")
        expect(clock.wallDeadlines == [start.addingTimeInterval(day)], "only the daily check uses wall time")
        clock.sleepWithoutRunningTimers(for: day - 1)
        controller.reconcileLease()
        expect(StubURLProtocol.requestCount == 1, "ordinary activation does not add billing traffic")
        clock.sleepWithoutRunningTimers(for: 2)
        controller.reconcileLease()
        controller.reconcileLease()
        expect(waitUntil { clock.pendingActionCount == 1 && StubURLProtocol.requestCount == 2 },
               "one overdue check despite duplicate wake signals, retry scheduled after failure")
        expect(controller.hasPremiumAccess && grants == [true], "offline renewal preserves unexpired access")
        clock.sleepWithoutRunningTimers(for: 16)
        controller.reconcileLease()
        expect(waitUntil { clock.pendingActionCount == 1 && StubURLProtocol.requestCount == 3 },
               "sleeping through the retry still allows one due retry")
        expect(clock.wallDeadlines.last == clock.now.addingTimeInterval(30), "wake preserves retry backoff")
        clock.sleepWithoutRunningTimers(for: expiry.timeIntervalSince(clock.now))
        controller.reconcileLease()
        controller.reconcileLease()
        expect(waitUntil { clock.pendingActionCount == 1 && StubURLProtocol.requestCount == 4 },
               "one check at the original expiry boundary")
        let retry = clock.now.addingTimeInterval(60)
        clock.deliverPendingTimerEarly()
        expect(clock.pendingActionCount == 1 && clock.wallDeadlines.last == retry &&
               StubURLProtocol.requestCount == 4, "early timer cannot bypass backoff")
        for delay in [120, 300, 600, 1800, 3600, 10800, 21600, 21600] {
            clock.sleepWithoutRunningTimers(for: 31 * day)
            let before = StubURLProtocol.requestCount
            controller.reconcileLease()
            controller.reconcileLease()
            expect(waitUntil { clock.pendingActionCount == 1 && StubURLProtocol.requestCount == before + 1 },
                   "one check per late wake even months after expiry")
            expect(clock.wallDeadlines.last == clock.now.addingTimeInterval(Double(delay)),
                   "retry delay grows to a bounded background interval")
        }
        expect(controller.hasPremiumAccess && controller.entitlementStatus == .active && grants == [true],
               "no expiry, selection reset or access flicker while offline")
        controller.stop()
        controller.reconcileLease()
        expect(clock.pendingActionCount == 0, "stopped controllers do not restart at wake")
    }

    private static func testDelayedRenewalAfterOriginalWindow() throws {
        let key = Curve25519.Signing.PrivateKey()
        let base = Date(timeIntervalSince1970: 2_000_000_000)
        let clock = TestBillingScheduler(now: base)
        let initial = try signedEnvelope(status: .active, key: key, issuedAt: base, expiresAt: base.addingTimeInterval(4))
        let renewed = try signedEnvelope(status: .active, key: key, issuedAt: base.addingTimeInterval(5),
                                         expiresAt: base.addingTimeInterval(105))
        StubURLProtocol.reset { index, _ in
            if index == 1 { return StubURLProtocol.Plan(statusCode: 503, data: Data()) }
            return StubURLProtocol.Plan(data: index == 0 ? initial : renewed)
        }
        let session = makeSession()
        let store = makeStore()
        let controller = PaddleBillingController(configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: store, session: session, scheduler: clock,
            refreshSchedule: PaddleBillingRefreshSchedule(renewalLeadFraction: 0.5, renewalRetryDelays: [3]))
        var changes: [Bool] = []
        controller.onAccessChanged = { changes.append($0) }
        controller.start()
        expect(waitUntil { controller.hasPremiumAccess }, "initial signed purchase")
        clock.advance(by: 2)
        expect(waitUntil { clock.pendingActionCount == 1 && StubURLProtocol.requestCount == 2 },
               "failed renewal schedules one retry")
        clock.advance(by: 2)
        expect(controller.hasPremiumAccess && changes == [true], "no gap at expires_at")
        clock.advance(by: 1)
        expect(waitUntil { store.data(for: "entitlement-envelope") == renewed },
               "retry beyond signed window accepts fresh proof")
        expect(changes == [true] && clock.pendingActionCount == 1, "no redundant transitions or timers")
        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testPurchasePollAndRenewalShareSingleFlight() throws {
        let key = Curve25519.Signing.PrivateKey()
        let base = Date(timeIntervalSince1970: 2_000_300_000)
        let scheduler = TestBillingScheduler(now: base)
        let initial = try signedEnvelope(
            status: .active,
            key: key,
            issuedAt: base,
            expiresAt: base.addingTimeInterval(10)
        )
        let renewed = try signedEnvelope(
            status: .active,
            key: key,
            issuedAt: base.addingTimeInterval(5),
            expiresAt: base.addingTimeInterval(105)
        )
        StubURLProtocol.reset { index, _ in
            StubURLProtocol.Plan(delay: index == 0 ? 0 : 0.04, data: index == 0 ? initial : renewed)
        }
        let session = makeSession()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: makeStore(),
            session: session,
            scheduler: scheduler,
            refreshSchedule: PaddleBillingRefreshSchedule(
                renewalLeadFraction: 0.5,
                maximumRenewalLeadTime: 10,
                minimumRenewalDelay: 0.1,
                renewalRetryDelays: [1]
            ),
            purchasePollDelays: [5]
        )
        var initialResult: Bool?

        controller.refresh { initialResult = $0 }
        expect(waitUntil { initialResult != nil }, "overlap test initial lease refresh completes")
        controller.startPurchasePolling()
        scheduler.advance(by: 5)

        expect(waitUntil { StubURLProtocol.requestCount == 2 },
               "purchase poll and renewal trigger one shared network request")
        expect(waitUntil { controller.hasPremiumAccess && scheduler.pendingActionCount == 1 },
               "shared renewal installs one new lease lifecycle")
        pumpMainRunLoop(for: 0.08)
        expect(StubURLProtocol.requestCount == 2, "overlapping triggers do not create a trailing request")

        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testStopCancelsAllScheduledBillingWork() throws {
        let key = Curve25519.Signing.PrivateKey()
        let base = Date(timeIntervalSince1970: 2_000_400_000)
        let scheduler = TestBillingScheduler(now: base)
        let active = try signedEnvelope(
            status: .active,
            key: key,
            issuedAt: base,
            expiresAt: base.addingTimeInterval(10)
        )
        StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(data: active) }
        let session = makeSession()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: makeStore(),
            session: session,
            scheduler: scheduler,
            refreshSchedule: PaddleBillingRefreshSchedule(
                renewalLeadFraction: 0.5,
                maximumRenewalLeadTime: 10,
                minimumRenewalDelay: 0.1,
                renewalRetryDelays: [1]
            ),
            purchasePollDelays: [3]
        )
        var initialResult: Bool?
        var pollingChanges: [Bool] = []
        controller.onPurchasePollingChanged = { pollingChanges.append($0) }

        controller.refresh { initialResult = $0 }
        expect(waitUntil { initialResult != nil }, "stop test initial lease refresh completes")
        controller.startPurchasePolling()
        expect(controller.isPurchasePolling && pollingChanges == [true],
               "purchase polling publishes one start transition")
        expect(scheduler.pendingActionCount == 2, "renewal and purchase timers are scheduled")

        controller.stop()
        expect(!controller.isPurchasePolling && pollingChanges == [true, false],
               "stop publishes one polling end transition")
        expect(scheduler.pendingActionCount == 0, "stop cancels every scheduled billing timer")
        scheduler.advance(by: 100)
        pumpMainRunLoop(for: 0.05)
        expect(StubURLProtocol.requestCount == 1, "late canceled timers cannot start network work")
        expect(controller.hasPremiumAccess, "stop does not invent a billing revocation")

        session.invalidateAndCancel()
    }

    private static func testDefaultPurchasePollingCoversDelayedWebhooksButIsBounded() {
        let delays = PaddleBillingController.defaultPurchasePollDelays
        expect(delays.reduce(0, +) >= 12 * 60,
               "default purchase polling covers at least twelve minutes")
        expect(delays.count <= 12, "default purchase polling remains request-count bounded")
    }

    private static func testPremiumRefreshCallbackURLIsExactAndParameterFree() {
        let accepted = [
            "diskout://premium/refresh",
            "DISKOUT://PREMIUM/refresh",
        ]
        for rawURL in accepted {
            expect(PremiumRefreshCallbackPolicy.accepts(URL(string: rawURL)!),
                   "exact parameter-free Premium callback is accepted: \(rawURL)")
        }

        let rejected = [
            "diskout://premium",
            "diskout://premium/refresh/",
            "diskout://premium/other",
            "diskout://other/refresh",
            "diskout:premium/refresh",
            "diskout://user@premium/refresh",
            "diskout://premium:443/refresh",
            "diskout://premium/refresh?transaction_id=txn_fake",
            "diskout://premium/refresh#credential",
            "https://premium/refresh",
        ]
        for rawURL in rejected {
            expect(!PremiumRefreshCallbackPolicy.accepts(URL(string: rawURL)!),
                   "malformed or parameterized Premium callback is rejected: \(rawURL)")
        }
    }

    private static func testPurchaseReturnAndCallbackRefreshAreImmediateSingleFlight() throws {
        let key = Curve25519.Signing.PrivateKey()
        let base = Date(timeIntervalSince1970: 2_000_450_000)
        let active = try signedEnvelope(
            status: .active,
            key: key,
            issuedAt: base,
            expiresAt: base.addingTimeInterval(60)
        )
        let deliveryGate = DispatchSemaphore(value: 0)
        StubURLProtocol.reset { _, _ in
            StubURLProtocol.Plan(data: active, deliveryGate: deliveryGate)
        }
        let scheduler = TestBillingScheduler(now: base)
        let session = makeSession()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: makeStore(),
            session: session,
            scheduler: scheduler,
            purchasePollDelays: [300]
        )
        var pollingChanges: [Bool] = []
        controller.onPurchasePollingChanged = { pollingChanges.append($0) }

        controller.refreshAfterReturningFromCheckout()
        expect(StubURLProtocol.requestCount == 0,
               "ordinary app activation outside purchase polling performs no billing request")

        controller.startPurchasePolling()
        controller.refreshAfterReturningFromCheckout()
        expect(waitUntil { StubURLProtocol.requestCount == 1 },
               "returning from checkout refreshes immediately without waiting for the poll timer")
        controller.refreshAfterPurchaseCallback()
        controller.refreshAfterReturningFromCheckout()
        expect(StubURLProtocol.requestCount == 1,
               "callback and activation races join the in-flight entitlement request")
        for deliveryMask in 0..<8 {
            for bit in 0..<3 {
                if deliveryMask & (1 << bit) == 0 {
                    controller.refreshAfterPurchaseCallback()
                } else {
                    controller.refreshAfterReturningFromCheckout()
                }
            }
            expect(StubURLProtocol.requestCount == 1,
                   "repeated checkout hints share one request, deliveryMask=\(deliveryMask)")
        }

        deliveryGate.signal()
        expect(waitUntil { controller.hasPremiumAccess },
               "the immediate path still requires and applies a valid signed entitlement")
        expect(!controller.isPurchasePolling && pollingChanges == [true, false],
               "a signed grant cancels the long fallback timer exactly once")
        expect(scheduler.pendingActionCount == 1,
               "only the ownership check remains after purchase grant")

        controller.stop()
        controller.refreshAfterPurchaseCallback()
        expect(StubURLProtocol.requestCount == 1,
               "a callback after stop cannot start late network work")
        session.invalidateAndCancel()
    }

    private static func testColdLaunchCallbackRefreshesWithoutPollingState() throws {
        let key = Curve25519.Signing.PrivateKey()
        let active = try signedEnvelope(status: .active, key: key)
        StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(data: active) }
        let session = makeSession()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: makeStore(),
            session: session,
            purchasePollDelays: [300]
        )

        controller.refreshAfterPurchaseCallback()
        expect(waitUntil { controller.hasPremiumAccess },
               "a custom URL cold-launch hint refreshes even without in-memory polling state")
        expect(StubURLProtocol.requestCount == 1,
               "the cold-launch callback performs one authenticated entitlement request")
        expect(!controller.isPurchasePolling,
               "the callback does not invent or extend a purchase polling lifecycle")

        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testCancelPurchasePollingIsImmediateIdempotentAndRestartable() {
        StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(data: Data()) }
        let key = Curve25519.Signing.PrivateKey()
        let scheduler = TestBillingScheduler(now: Date(timeIntervalSince1970: 2_000_500_000))
        let session = makeSession()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: makeStore(),
            session: session,
            scheduler: scheduler,
            purchasePollDelays: [5]
        )
        var pollingChanges: [Bool] = []
        controller.onPurchasePollingChanged = { pollingChanges.append($0) }

        controller.startPurchasePolling()
        expect(controller.isPurchasePolling && scheduler.pendingActionCount == 1,
               "purchase polling starts with one bounded timer")
        controller.cancelPurchasePolling()
        controller.cancelPurchasePolling()
        expect(!controller.isPurchasePolling && pollingChanges == [true, false],
               "explicit polling cancellation is immediate and idempotent")
        expect(scheduler.pendingActionCount == 0, "explicit cancellation removes the pending timer")
        scheduler.advance(by: 100)
        expect(StubURLProtocol.requestCount == 0, "canceled purchase timer cannot start a request")

        controller.startPurchasePolling()
        expect(controller.isPurchasePolling && pollingChanges == [true, false, true],
               "purchase polling can restart after explicit cancellation")
        controller.stop()
        expect(!controller.isPurchasePolling && pollingChanges == [true, false, true, false],
               "stop ends a restarted poll without duplicate state transitions")
        expect(scheduler.pendingActionCount == 0, "stop cancels the restarted purchase timer")
        session.invalidateAndCancel()
    }

    private static func testCancelPurchasePollingWinsReentrancyAndLateRefreshRace() throws {
        let key = Curve25519.Signing.PrivateKey()
        let free = try signedEnvelope(status: .free, key: key)
        let deliveryGate = DispatchSemaphore(value: 0)
        StubURLProtocol.reset { _, _ in
            StubURLProtocol.Plan(data: free, deliveryGate: deliveryGate)
        }
        let scheduler = TestBillingScheduler(now: Date(timeIntervalSince1970: 2_000_600_000))
        let session = makeSession()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: makeStore(),
            session: session,
            scheduler: scheduler,
            purchasePollDelays: [1, 1]
        )
        var pollingChanges: [Bool] = []
        controller.onPurchasePollingChanged = { pollingChanges.append($0) }

        controller.startPurchasePolling()
        scheduler.advance(by: 1)
        expect(waitUntil { StubURLProtocol.requestCount == 1 }, "purchase poll refresh starts")
        controller.cancelPurchasePolling()
        expect(!controller.isPurchasePolling && pollingChanges == [true, false],
               "explicit cancellation wins while a poll refresh is in flight")
        deliveryGate.signal()
        expect(waitUntil { StubURLProtocol.deliveryAttemptCount == 1 }, "late poll response is delivered")
        pumpMainRunLoop(for: 0.05)
        scheduler.advance(by: 10)
        expect(StubURLProtocol.requestCount == 1,
               "late refresh completion cannot schedule another poll after cancellation")
        expect(!controller.isPurchasePolling && pollingChanges == [true, false],
               "late refresh completion cannot reactivate or duplicate polling state")

        var canceledReentrantly = false
        controller.onPurchasePollingChanged = { polling in
            pollingChanges.append(polling)
            if polling && !canceledReentrantly {
                canceledReentrantly = true
                controller.cancelPurchasePolling()
            }
        }
        controller.startPurchasePolling()
        expect(!controller.isPurchasePolling,
               "cancellation from the start-state callback wins before a timer is scheduled")
        expect(scheduler.pendingActionCount == 0,
               "reentrant cancellation leaves no hidden purchase timer")
        expect(pollingChanges == [true, false, true, false],
               "reentrant cancellation emits one balanced transition pair")

        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testPurchasePollingStopsAfterBoundedFreeResponses() throws {
        let key = Curve25519.Signing.PrivateKey()
        let free = try signedEnvelope(status: .free, key: key)
        StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(data: free) }
        let session = makeSession()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: makeStore(),
            session: session,
            purchasePollDelays: [0.01, 0.01, 0.01]
        )
        var pollingChanges: [Bool] = []
        controller.onPurchasePollingChanged = { pollingChanges.append($0) }

        controller.startPurchasePolling()
        expect(controller.isPurchasePolling && pollingChanges == [true],
               "bounded polling publishes one start transition")
        expect(waitUntil { StubURLProtocol.requestCount == 3 }, "purchase polling reaches configured bound")
        pumpMainRunLoop(for: 0.08)
        expect(StubURLProtocol.requestCount == 3, "free purchase polling performs no request beyond its bound")
        expect(!controller.hasPremiumAccess, "bounded free polling does not unlock Premium")
        expect(!controller.isPurchasePolling && pollingChanges == [true, false],
               "bounded polling exhaustion publishes one end transition")
        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testPurchasePollingStopsWhenWebhookBecomesActive() throws {
        let key = Curve25519.Signing.PrivateKey()
        let free = try signedEnvelope(status: .free, key: key)
        let active = try signedEnvelope(status: .active, key: key)
        StubURLProtocol.reset { index, _ in
            StubURLProtocol.Plan(data: index == 0 ? free : active)
        }
        let session = makeSession()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: makeStore(),
            session: session,
            purchasePollDelays: [0.01, 0.01, 0.01, 0.01]
        )
        var pollingChanges: [Bool] = []
        controller.onPurchasePollingChanged = { pollingChanges.append($0) }

        controller.startPurchasePolling()
        controller.startPurchasePolling()
        expect(controller.isPurchasePolling && pollingChanges == [true],
               "polling restart does not duplicate the active transition")
        expect(waitUntil { controller.hasPremiumAccess }, "delayed webhook transitions free to active")
        pumpMainRunLoop(for: 0.08)
        expect(StubURLProtocol.requestCount == 2, "active webhook stops further purchase polling")
        expect(controller.entitlementStatus == .active, "active webhook status is retained")
        expect(!controller.isPurchasePolling && pollingChanges == [true, false],
               "signed grant publishes one polling end transition")
        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testRestoreMatchesSourceReceiptsToSignedPacks() throws {
        let key = Curve25519.Signing.PrivateKey()
        let configuration = PaddleBillingConfiguration(infoDictionary: [
            "DiskOUTBillingBaseURL": "https://billing.test",
            "DiskOUTPaddleOneTimePriceID": oneTimePriceID,
            "DiskOUTEntitlementPublicKey": key.publicKey.rawRepresentation.base64EncodedString(),
            "DiskOUTCharacterPacksEnabled": true,
        ])
        let january = CharacterPack.newYear2027, february = CharacterPack.valentine2027
        let clock = TestBillingScheduler(now: Date(timeIntervalSince1970: 2_000_000_000))
        func envelope(_ active: Set<CharacterPack>, revision: Int64) throws -> Data {
            let payload = CharacterEntitlementPayload(schemaVersion: 5, installID: installationID,
                revision: revision, issuedAt: clock.now, expiresAt: clock.now.addingTimeInterval(600),
                entitlements: CharacterPack.allCases.map {
                    .init(id: $0.rawValue, status: active.contains($0) ? .active : .free)
                }, monthlySaleIDs: [])
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let bytes = try encoder.encode(payload)
            return try JSONEncoder().encode(SignedEnvelope(payload: bytes.base64EncodedString(),
                signature: key.signature(for: bytes).base64EncodedString()))
        }
        let before = try envelope([february], revision: 1)
        let unchanged = try envelope([february], revision: 2)
        let both = try envelope([february, january], revision: 2)
        // A partially locked Keychain may expose credentials while hiding a newer signed lease.
        do {
            let store = FaultingBillingStore(values: [
                "installation-id": Data(installationID.utf8),
                "binding-secret": Data(String(repeating: "B", count: 43).utf8),
                "entitlement-envelope": both,
            ])
            store.readFailure = ("entitlement-envelope", errSecInteractionNotAllowed)
            StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(data: before) }
            let session = makeSession()
            let controller = PaddleBillingController(configuration: configuration, secureStore: store,
                session: session, scheduler: clock)
            controller.start()
            var success: Bool?
            controller.refresh { success = $0 }
            expect(success == false && StubURLProtocol.requestCount == 0 && store.storage.writtenAccounts.isEmpty,
                   "an unreadable revision blocks refresh and cache replacement")
            store.readFailure = nil
            controller.reconcileLease()
            success = nil
            controller.refresh { success = $0 }
            expect(waitUntil { success == false } && controller.ownedCharacterPacks == [january, february],
                   "unlock loads the signed watermark before rejecting an older response")
            expect(store.storage.data(for: "entitlement-envelope") == both &&
                   store.storage.removedAccounts.isEmpty, "the newer cached envelope remains intact")
            store.readFailure = ("entitlement-envelope", errSecAuthFailed)
            controller.start()
            controller.reconcileLease()
            expect(controller.hasPremiumAccess && StubURLProtocol.requestCount == 1,
                   "a subsequent ACL denial keeps existing verified access without automatic retries")
            controller.stop()
            session.invalidateAndCancel()
        }
        let cases: [([CharacterPack]?, Data, PurchaseRestoreResult, String)] = [
            ([], unchanged, .unconfirmed, "refunded purchase with an unrelated active pack"),
            ([], both, .unconfirmed, "unrelated new purchase cannot prove the refund was undone"),
            ([january], unchanged, .unconfirmed, "unsigned receipt does not override signed ownership"),
            ([february], unchanged, .restored, "same pack already held via a separate valid purchase"),
            ([january], both, .restored, "valid transferred purchase"),
            ([january], try tamperingSignature(in: both), .failed, "invalid signed refresh"),
            (nil, unchanged, .unconfirmed, "older Worker cannot confirm an unchanged pack"),
            (nil, both, .refreshed, "older Worker proves new access but not the source of the purchase"),
        ]
        for (ids, lease, expected, label) in cases {
            var details: [String: Any] = ["ok": true, "result": "already_restored"]
            if let ids { details["restored_active_pack_ids"] = ids.map(\.rawValue) }
            let acknowledgement = try JSONSerialization.data(withJSONObject: details)
            StubURLProtocol.reset { index, request in
                switch index {
                case 0: return StubURLProtocol.Plan(data: before)
                case 1:
                    expect(request.value(forHTTPHeaderField: "X-DiskOUT-Restore-Schema") == "2",
                           "request transfer-specific receipts")
                    return StubURLProtocol.Plan(data: acknowledgement)
                default: return StubURLProtocol.Plan(data: lease)
                }
            }
            let session = makeSession()
            let store = makeStore()
            let controller = PaddleBillingController(configuration: configuration, secureStore: store,
                session: session, scheduler: clock)
            controller.start()
            expect(waitUntil { controller.ownedCharacterPacks == [february] }, "preexisting pack loaded")
            var result: PurchaseRestoreResult?
            controller.restorePurchase(using: "DOUT1.\(String(repeating: "A", count: 43))") { result = $0 }
            expect(waitUntil { result != nil } && result == expected, label)
            expect((store.data(for: "restore-attempt") == nil) == (expected == .restored),
                   "unconfirmed results preserve the retry ID")
            expect(controller.ownedCharacterPacks == (lease == both ? [january, february] : [february]),
                   "only the new signed lease sets ownership")
            if expected == .unconfirmed || expected == .refreshed {
                let attempt = store.data(for: "restore-attempt")
                let receipt = try JSONSerialization.data(withJSONObject: [
                    "ok": true, "result": "already_restored", "restored_active_pack_ids": [january.rawValue]
                ])
                let renewed = try envelope([january, february], revision: 3)
                StubURLProtocol.reset(preservingSession: true) { index, _ in
                    StubURLProtocol.Plan(data: index == 0 ? receipt : renewed)
                }
                result = nil
                controller.restorePurchase(using: "DOUT1.\(String(repeating: "A", count: 43))") { result = $0 }
                expect(attempt != nil && attempt == store.data(for: "restore-attempt"),
                       "a later receipt check reuses the ID of the already moved purchase")
                expect(waitUntil { result == .restored } && store.data(for: "restore-attempt") == nil,
                       "a matching receipt after a reversal or Worker upgrade retires the retry ID")
            }
            controller.stop()
            session.invalidateAndCancel()
        }
    }

    private static func testRestoreSuccessUsesHashedCurrentCredentialAndSignedRefresh() throws {
        let key = Curve25519.Signing.PrivateKey()
        let active = try signedEnvelope(status: .active, key: key)
        let restored = #"{"ok":true,"result":"restored"}"#.data(using: .utf8)!
        let restoreGate = DispatchSemaphore(value: 0)
        StubURLProtocol.reset { index, _ in
            index == 0
                ? StubURLProtocol.Plan(data: restored, deliveryGate: restoreGate)
                : StubURLProtocol.Plan(data: active)
        }
        let session = makeSession()
        let store = makeStore()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: store,
            session: session
        )
        let oldSecret = String(repeating: "A", count: 43)
        var result: PurchaseRestoreResult?

        controller.restorePurchase(using: "DOUT1.\(oldSecret)") { result = $0 }
        expect(waitUntil { StubURLProtocol.requestCount == 1 }, "restore request starts")
        let attemptData = store.data(for: "restore-attempt") ?? Data()
        let attempt = try JSONSerialization.jsonObject(with: attemptData) as? [String: Any]
        let requestID = attempt?["request_id"] as? String ?? ""
        restoreGate.signal()
        expect(waitUntil { result != nil }, "restore and signed entitlement refresh complete")
        expect(result == .restored && controller.hasPremiumAccess,
               "restore succeeds only after a signed active lease")
        expect(StubURLProtocol.requests.count == 2, "restore performs one rebind and one entitlement request")
        expect(store.data(for: "restore-attempt") == nil,
               "signed active restore removes its completed idempotency record")

        let restoreRequest = StubURLProtocol.requests[0]
        let bindingSecret = String(data: store.data(for: "binding-secret") ?? Data(), encoding: .utf8)!
        let inspectableRequest = PaddleBillingController.makeRestoreRequest(
            url: restoreRequest.url!,
            installationID: installationID,
            sourceSecret: oldSecret,
            requestID: requestID,
            currentBindingSecret: bindingSecret
        )!
        let body = inspectableRequest.httpBody ?? Data()
        let object = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        expect(restoreRequest.url?.path == "/v1/restore", "restore uses the dedicated endpoint")
        expect(restoreRequest.httpMethod == "POST", "restore uses POST")
        expect(restoreRequest.value(forHTTPHeaderField: "X-DiskOUT-Restore-Schema") == nil,
               "legacy clients keep the original response schema")
        expect(restoreRequest.value(forHTTPHeaderField: "Authorization") == "Bearer \(oldSecret)",
               "old recovery secret is carried only as bearer authorization")
        expect(restoreRequest.value(forHTTPHeaderField: "X-DiskOUT-Install-ID") == installationID,
               "restore binds the current installation in a header")
        expect(object?["new_credential_sha256"] as? String == sha256Hex(Data(bindingSecret.utf8)),
               "restore sends only the current credential hash")
        expect((object?["request_id"] as? String).flatMap(UUID.init(uuidString:)) != nil,
               "restore persists a UUID request ID")
        expect(!String(data: body, encoding: .utf8)!.contains(bindingSecret),
               "restore body never contains the current raw binding secret")
        expect(!String(data: body, encoding: .utf8)!.contains(oldSecret),
               "restore body never contains the old raw recovery secret")

        let entitlementRequest = StubURLProtocol.requests[1]
        expect(entitlementRequest.url?.path == "/v1/entitlement",
               "restore acknowledgement is followed by a separate entitlement request")
        expect(entitlementRequest.value(forHTTPHeaderField: "Authorization") == "Bearer \(bindingSecret)",
               "post-restore entitlement uses the current binding credential")

        StubURLProtocol.reset(preservingSession: true) { _, _ in
            StubURLProtocol.Plan(statusCode: 503, data: Data("{}".utf8))
        }
        var laterResult: PurchaseRestoreResult?
        controller.restorePurchase(using: "DOUT1.\(oldSecret)") { laterResult = $0 }
        expect(waitUntil { laterResult != nil }, "later transfer attempt completes")
        let laterAttempt = try JSONSerialization.jsonObject(
            with: store.data(for: "restore-attempt") ?? Data()
        ) as? [String: Any]
        expect(laterAttempt?["request_id"] as? String != requestID,
               "a later transfer receives a fresh request ID after the prior signed success")
        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testRestoreFailureAndIdempotentRetryReuseRequestID() throws {
        let key = Curve25519.Signing.PrivateKey()
        let active = try signedEnvelope(status: .active, key: key)
        let alreadyRestored = #"{"ok":true,"result":"already_restored"}"#.data(using: .utf8)!
        let retryGate = DispatchSemaphore(value: 0)
        StubURLProtocol.reset { index, _ in
            switch index {
            case 0: return StubURLProtocol.Plan(statusCode: 503, data: Data("{}".utf8))
            case 1: return StubURLProtocol.Plan(data: alreadyRestored, deliveryGate: retryGate)
            default: return StubURLProtocol.Plan(data: active)
            }
        }
        let session = makeSession()
        let store = makeStore()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: store,
            session: session
        )
        let oldSecret = String(repeating: "B", count: 43)
        var invalidResult: PurchaseRestoreResult?
        controller.restorePurchase(using: " DOUT1.\(oldSecret)") { invalidResult = $0 }
        expect(invalidResult == .failed, "restore input rejects surrounding whitespace")
        expect(StubURLProtocol.requestCount == 0, "malformed recovery code performs no network request")

        var firstResult: PurchaseRestoreResult?
        controller.restorePurchase(using: "DOUT1.\(oldSecret)") { firstResult = $0 }
        expect(waitUntil { firstResult != nil }, "failed restore attempt completes")
        expect(firstResult == .failed && !controller.hasPremiumAccess,
               "HTTP restore failure cannot unlock Premium")
        let firstAttempt = try JSONSerialization.jsonObject(
            with: store.data(for: "restore-attempt") ?? Data()
        ) as? [String: Any]

        var retryResult: PurchaseRestoreResult?
        controller.restorePurchase(using: "DOUT1.\(oldSecret)") { retryResult = $0 }
        expect(waitUntil { StubURLProtocol.requestCount == 2 }, "idempotent restore retry starts")
        let retryAttempt = try JSONSerialization.jsonObject(
            with: store.data(for: "restore-attempt") ?? Data()
        ) as? [String: Any]
        retryGate.signal()
        expect(waitUntil { retryResult != nil }, "idempotent restore retry completes")
        expect(retryResult == .restored && controller.hasPremiumAccess,
               "already-restored acknowledgement still requires and receives a signed lease")

        let restoreRequests = StubURLProtocol.requests.filter { $0.url?.path == "/v1/restore" }
        expect(restoreRequests.count == 2, "retry performs exactly two restore requests")
        expect(firstAttempt?["request_id"] as? String == retryAttempt?["request_id"] as? String,
               "same recovery code reuses its persisted idempotency request ID")
        expect(firstAttempt?["source_secret_hash"] as? String == retryAttempt?["source_secret_hash"] as? String,
               "idempotent retry remains bound to the same recovery credential")
        expect(store.data(for: "restore-attempt") == nil,
               "successful retry removes the completed idempotency record")
        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testRestoreAcknowledgementRefreshFailureRetainsRequestID() throws {
        let key = Curve25519.Signing.PrivateKey()
        let active = try signedEnvelope(status: .active, key: key)
        let restored = #"{"ok":true,"result":"restored"}"#.data(using: .utf8)!
        let alreadyRestored = #"{"ok":true,"result":"already_restored"}"#.data(using: .utf8)!
        let retryGate = DispatchSemaphore(value: 0)
        StubURLProtocol.reset { index, _ in
            switch index {
            case 0: return StubURLProtocol.Plan(data: restored)
            case 1: return StubURLProtocol.Plan(statusCode: 503, data: Data())
            case 2: return StubURLProtocol.Plan(data: alreadyRestored, deliveryGate: retryGate)
            default: return StubURLProtocol.Plan(data: active)
            }
        }
        let session = makeSession()
        let store = makeStore()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: store,
            session: session
        )
        let oldSecret = String(repeating: "R", count: 43)

        var firstResult: PurchaseRestoreResult?
        controller.restorePurchase(using: "DOUT1.\(oldSecret)") { firstResult = $0 }
        expect(waitUntil { firstResult != nil }, "acknowledged restore with failed refresh completes")
        expect(firstResult == .failed && !controller.hasPremiumAccess,
               "restore acknowledgement without a signed active lease remains locked")
        let firstAttempt = try JSONSerialization.jsonObject(
            with: store.data(for: "restore-attempt") ?? Data()
        ) as? [String: Any]

        var retryResult: PurchaseRestoreResult?
        controller.restorePurchase(using: "DOUT1.\(oldSecret)") { retryResult = $0 }
        expect(waitUntil { StubURLProtocol.requestCount == 3 }, "retry after failed entitlement refresh starts")
        let retryAttempt = try JSONSerialization.jsonObject(
            with: store.data(for: "restore-attempt") ?? Data()
        ) as? [String: Any]
        expect(firstAttempt?["request_id"] as? String == retryAttempt?["request_id"] as? String,
               "acknowledgement followed by refresh failure retains the idempotency request ID")
        retryGate.signal()
        expect(waitUntil { retryResult != nil }, "retained-ID restore retry completes")
        expect(retryResult == .restored && controller.hasPremiumAccess,
               "retry still requires a separately signed active lease")
        expect(store.data(for: "restore-attempt") == nil,
               "successful signed retry removes the retained idempotency record")

        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testRestoreAttemptCleanupFailurePreservesSignedSuccess() throws {
        let key = Curve25519.Signing.PrivateKey()
        let active = try signedEnvelope(status: .active, key: key)
        let restored = #"{"ok":true,"result":"restored"}"#.data(using: .utf8)!
        let restoreGate = DispatchSemaphore(value: 0)
        StubURLProtocol.reset { index, _ in
            index == 0
                ? StubURLProtocol.Plan(data: restored, deliveryGate: restoreGate)
                : StubURLProtocol.Plan(data: active)
        }
        let session = makeSession()
        let store = MemoryBillingSecureStore(
            values: ["installation-id": Data(installationID.utf8)],
            failingRemovalAccounts: ["restore-attempt"]
        )
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: store,
            session: session
        )
        var result: PurchaseRestoreResult?

        controller.restorePurchase(using: "DOUT1.\(String(repeating: "S", count: 43))") {
            result = $0
        }
        expect(waitUntil { StubURLProtocol.requestCount == 1 }, "cleanup-failure restore starts")
        let appliedAttempt = try JSONSerialization.jsonObject(
            with: store.data(for: "restore-attempt") ?? Data()
        ) as? [String: Any]
        restoreGate.signal()
        expect(waitUntil { result != nil }, "restore with cleanup failure completes")
        expect(result == .restored && controller.hasPremiumAccess,
               "Keychain cleanup failure cannot revoke a verified signed active lease")
        expect(store.removedAccounts.contains("restore-attempt"),
               "successful restore attempts best-effort idempotency record cleanup")
        expect(store.data(for: "restore-attempt") != nil,
               "failed cleanup leaves a fallback idempotency record")
        let replacementAttempt = try JSONSerialization.jsonObject(
            with: store.data(for: "restore-attempt") ?? Data()
        ) as? [String: Any]
        expect(replacementAttempt?["request_id"] as? String != appliedAttempt?["request_id"] as? String,
               "cleanup failure rotates away from the already-applied request ID")
        expect((replacementAttempt?["request_id"] as? String).flatMap(UUID.init(uuidString:)) != nil,
               "cleanup fallback remains a valid fresh idempotency request ID")

        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testRestoreTargetChangeRotatesRequestID() throws {
        let key = Curve25519.Signing.PrivateKey()
        let oldRecoverySecret = String(repeating: "J", count: 43)
        let firstBinding = String(repeating: "K", count: 43)
        let secondBinding = String(repeating: "M", count: 43)
        let store = MemoryBillingSecureStore(values: [
            "installation-id": Data(installationID.utf8),
            "binding-secret": Data(firstBinding.utf8),
        ])
        StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(statusCode: 503, data: Data("{}".utf8)) }
        let firstSession = makeSession()
        let firstController = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: store,
            session: firstSession
        )
        var firstResult: PurchaseRestoreResult?
        firstController.restorePurchase(using: "DOUT1.\(oldRecoverySecret)") { firstResult = $0 }
        expect(waitUntil { firstResult != nil }, "first target restore attempt completes")
        let firstAttempt = try JSONSerialization.jsonObject(
            with: store.data(for: "restore-attempt") ?? Data()
        ) as? [String: Any]
        firstController.stop()
        firstSession.invalidateAndCancel()

        expect(store.set(Data(secondBinding.utf8), for: "binding-secret"),
               "test rotates the current binding credential")
        StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(statusCode: 503, data: Data("{}".utf8)) }
        let secondSession = makeSession()
        let secondController = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: store,
            session: secondSession
        )
        var secondResult: PurchaseRestoreResult?
        secondController.restorePurchase(using: "DOUT1.\(oldRecoverySecret)") { secondResult = $0 }
        expect(waitUntil { secondResult != nil }, "changed target restore attempt completes")
        let secondAttempt = try JSONSerialization.jsonObject(
            with: store.data(for: "restore-attempt") ?? Data()
        ) as? [String: Any]

        expect(firstAttempt?["request_id"] as? String != secondAttempt?["request_id"] as? String,
               "changed restore target receives a new idempotency request ID")
        expect(firstAttempt?["target_credential_hash"] as? String !=
               secondAttempt?["target_credential_hash"] as? String,
               "persisted restore attempt binds its exact current credential hash")
        secondController.stop()
        secondSession.invalidateAndCancel()
    }

    private static func testRestoreForcesFreshEntitlementAfterStaleRefresh() throws {
        let key = Curve25519.Signing.PrivateKey()
        let staleFree = try signedEnvelope(status: .free, key: key)
        let active = try signedEnvelope(status: .active, key: key)
        let restored = #"{"ok":true,"result":"restored"}"#.data(using: .utf8)!
        let staleGate = DispatchSemaphore(value: 0)
        StubURLProtocol.reset { index, _ in
            switch index {
            case 0: return StubURLProtocol.Plan(data: staleFree, deliveryGate: staleGate)
            case 1: return StubURLProtocol.Plan(data: restored)
            default: return StubURLProtocol.Plan(data: active)
            }
        }
        let session = makeSession()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: makeStore(),
            session: session
        )
        var oldRefreshResult: Bool?
        controller.refresh { oldRefreshResult = $0 }
        expect(waitUntil { StubURLProtocol.requestCount == 1 }, "pre-restore entitlement request starts")

        var restoreResult: PurchaseRestoreResult?
        controller.restorePurchase(using: "DOUT1.\(String(repeating: "C", count: 43))") {
            restoreResult = $0
        }
        expect(waitUntil { restoreResult != nil }, "restore starts a fresh post-rebind entitlement request")
        expect(oldRefreshResult == false, "restore cancels the pre-rebind refresh completion")
        expect(restoreResult == .restored && controller.hasPremiumAccess,
               "fresh post-restore signed lease grants access")
        expect(StubURLProtocol.requests.filter { $0.url?.path == "/v1/entitlement" }.count == 2,
               "restore does not join the stale pre-rebind entitlement request")

        staleGate.signal()
        pumpMainRunLoop(for: 0.05)
        expect(controller.hasPremiumAccess, "late stale signed-free response cannot revoke restored access")
        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testNewRestoreCancelsOlderRestoreGeneration() throws {
        let key = Curve25519.Signing.PrivateKey()
        let active = try signedEnvelope(status: .active, key: key)
        let restored = #"{"ok":true,"result":"restored"}"#.data(using: .utf8)!
        let oldGate = DispatchSemaphore(value: 0)
        StubURLProtocol.reset { index, _ in
            switch index {
            case 0: return StubURLProtocol.Plan(data: restored, deliveryGate: oldGate)
            case 1: return StubURLProtocol.Plan(data: restored)
            default: return StubURLProtocol.Plan(data: active)
            }
        }
        let session = makeSession()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: makeStore(),
            session: session
        )
        var oldResults: [PurchaseRestoreResult] = []
        controller.restorePurchase(using: "DOUT1.\(String(repeating: "E", count: 43))") {
            oldResults.append($0)
        }
        expect(waitUntil { StubURLProtocol.requestCount == 1 }, "older restore request starts")

        var newResult: PurchaseRestoreResult?
        controller.restorePurchase(using: "DOUT1.\(String(repeating: "F", count: 43))") {
            newResult = $0
        }
        expect(oldResults == [.failed], "new restore completes the older lifecycle once with failure")
        expect(waitUntil { newResult != nil }, "new restore generation completes")
        expect(newResult == .restored && controller.hasPremiumAccess,
               "new restore generation owns the signed entitlement result")

        oldGate.signal()
        pumpMainRunLoop(for: 0.05)
        expect(oldResults == [.failed], "late older restore acknowledgement cannot complete again")
        expect(controller.hasPremiumAccess, "late older restore acknowledgement cannot overwrite new access")
        controller.stop()
        session.invalidateAndCancel()
    }

    private static func testStopIgnoresDelayedRestoreAcknowledgement() {
        let key = Curve25519.Signing.PrivateKey()
        let restored = #"{"ok":true,"result":"restored"}"#.data(using: .utf8)!
        let deliveryGate = DispatchSemaphore(value: 0)
        StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(data: restored, deliveryGate: deliveryGate) }
        let session = makeSession()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: makeStore(),
            session: session
        )
        var results: [PurchaseRestoreResult] = []

        controller.restorePurchase(using: "DOUT1.\(String(repeating: "D", count: 43))") {
            results.append($0)
        }
        expect(waitUntil { StubURLProtocol.requestCount == 1 }, "delayed restore request starts")
        controller.stop()
        expect(results == [.failed], "stop completes restore exactly once with failure")
        deliveryGate.signal()
        expect(waitUntil { StubURLProtocol.deliveryAttemptCount == 1 }, "delayed restore transport reaches delivery")
        pumpMainRunLoop(for: 0.05)
        expect(results == [.failed], "late restore acknowledgement cannot complete twice")
        expect(!controller.hasPremiumAccess, "late restore acknowledgement cannot grant access")
        expect(StubURLProtocol.requestCount == 1, "late restore acknowledgement cannot start entitlement refresh")
        session.invalidateAndCancel()
    }

    private static func testPurchaseDetailsUsesPostAndValidatesPaddleHost() throws {
        let key = Curve25519.Signing.PrivateKey()
        let active = try signedEnvelope(status: .active, key: key)
        StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(data: active) }
        let session = makeSession()
        let store = makeStore()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: store,
            session: session
        )
        var refreshResult: Bool?
        controller.refresh { refreshResult = $0 }
        expect(waitUntil { refreshResult != nil }, "active lease is ready before portal request")
        expect(controller.canOpenPurchaseDetails, "active lease enables one-time purchase details")
        let bindingSecret = String(data: store.data(for: "binding-secret") ?? Data(), encoding: .utf8)
        expect(bindingSecret?.count == 43, "binding credential is a persisted 256-bit base64url value")
        let checkoutURL = controller.checkoutURL
        let fragmentItems = URLComponents(string: "?\(checkoutURL?.fragment ?? "")")?.queryItems ?? []
        let fragmentValues = Dictionary(uniqueKeysWithValues: fragmentItems.map { ($0.name, $0.value ?? "") })
        expect(checkoutURL?.query == nil, "checkout binding values never use the request query")
        expect(fragmentValues["install_id"] == installationID,
               "checkout carries the installation ID only in the fragment")
        expect(fragmentValues["binding_secret"] == bindingSecret,
               "checkout carries the raw binding credential only in the fragment")
        expect(controller.recoveryCode == "DOUT1.\(bindingSecret ?? "")",
               "recovery code uses the versioned strict format")

        let validPortal = #"{"url":"https://customer-portal.paddle.com/session/test"}"#.data(using: .utf8)!
        StubURLProtocol.reset(preservingSession: true) { _, _ in
            StubURLProtocol.Plan(data: validPortal)
        }
        var portalDidComplete = false
        var portalURL: URL?
        controller.requestPurchaseDetailsURL {
            portalURL = $0
            portalDidComplete = true
        }
        var joined: [URL?] = []
        controller.requestPortalURL { joined.append($0) }

        expect(waitUntil { portalDidComplete }, "portal session request completes")
        expect(portalURL?.host == "customer-portal.paddle.com", "validated Paddle portal URL is returned")
        expect(joined == [portalURL], "concurrent portal callers receive the same validated result once")
        expect(StubURLProtocol.requests.count == 1, "portal uses one request")
        let request = StubURLProtocol.requests[0]
        expect(request.httpMethod == "POST", "portal session uses POST")
        expect(request.url?.path == "/v1/portal", "installation ID is absent from the portal URL path")
        expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(bindingSecret ?? "")",
               "separate binding credential is sent as bearer authorization")
        expect(request.value(forHTTPHeaderField: "X-DiskOUT-Install-ID") == installationID,
               "installation ID is sent separately from the binding credential")

        let invalidPortal = #"{"url":"https://portal.attacker.test/session"}"#.data(using: .utf8)!
        StubURLProtocol.reset(preservingSession: true) { _, _ in
            StubURLProtocol.Plan(data: invalidPortal)
        }
        portalDidComplete = false
        portalURL = URL(string: "https://placeholder.test")
        controller.requestPurchaseDetailsURL {
            portalURL = $0
            portalDidComplete = true
        }
        expect(waitUntil { portalDidComplete }, "invalid-host portal response completes")
        expect(portalURL == nil, "non-Paddle portal host is rejected")

        StubURLProtocol.reset(preservingSession: true) { _, _ in
            StubURLProtocol.Plan(delay: 0.08, data: validPortal)
        }
        var canceled: [URL?] = []
        controller.requestPurchaseDetailsURL { canceled.append($0) }
        controller.requestPortalURL { canceled.append($0) }
        expect(waitUntil { StubURLProtocol.requestCount == 1 }, "portal request is in flight")
        controller.stop()
        pumpMainRunLoop(for: 0.12)
        expect(canceled == [nil, nil], "stop completes each caller once and ignores a late portal link")
        session.invalidateAndCancel()
    }

    private static func testStopIgnoresDelayedRefresh() throws {
        let key = Curve25519.Signing.PrivateKey()
        let active = try signedEnvelope(status: .active, key: key)
        StubURLProtocol.reset { _, _ in StubURLProtocol.Plan(delay: 0.15, data: active) }
        let session = makeSession()
        let controller = PaddleBillingController(
            configuration: makeConfiguration(publicKey: key.publicKey),
            secureStore: makeStore(),
            session: session
        )
        var completionResults: [Bool] = []

        controller.refresh { completionResults.append($0) }
        expect(waitUntil { StubURLProtocol.requestCount == 1 }, "delayed refresh starts")
        controller.stop()

        expect(completionResults == [false], "stop completes pending refresh once with failure")
        expect(waitUntil { StubURLProtocol.deliveryAttemptCount == 1 }, "delayed transport reaches its response time")
        pumpMainRunLoop(for: 0.05)
        expect(completionResults == [false], "late canceled result cannot complete callbacks twice")
        expect(!controller.hasPremiumAccess, "late canceled result cannot grant Premium")
        session.invalidateAndCancel()
    }

    private static func testIndependentCharacterPurchasesAndRevocation() throws {
        let key = Curve25519.Signing.PrivateKey()
        let configuration = PaddleBillingConfiguration(infoDictionary: [
            "DiskOUTBillingBaseURL": "https://billing.test",
            "DiskOUTPaddleOneTimePriceID": oneTimePriceID,
            "DiskOUTEntitlementPublicKey": key.publicKey.rawRepresentation.base64EncodedString(),
            "DiskOUTCharacterPacksEnabled": true,
            "DiskOUTBaseMotionPriceID": "pri_" + String(repeating: "b", count: 26),
            "DiskOUTHalloweenPriceID": "pri_" + String(repeating: "c", count: 26),
            "DiskOUTChristmasPriceID": "pri_" + String(repeating: "d", count: 26),
        ])
        func envelope(_ packs: Set<CharacterPack>, revision: Int64, schema: Int = 4) throws -> Data {
            let available: [CharacterPack] = schema == 3 ? [.baseMotion, .halloween] : CharacterPack.schema4
            let payload = CharacterEntitlementPayload(schemaVersion: schema, installID: installationID,
                revision: revision, issuedAt: Date(), expiresAt: Date().addingTimeInterval(600),
                entitlements: available.map { .init(id: $0.rawValue, status: packs.contains($0) ? .active : .free) })
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            let bytes = try encoder.encode(payload)
            return try JSONEncoder().encode(SignedEnvelope(payload: bytes.base64EncodedString(),
                signature: key.signature(for: bytes).base64EncodedString()))
        }
        let legacyMotion = try envelope([.baseMotion, .halloween], revision: 1, schema: 3)
        let both = try envelope(Set(CharacterPack.schema4), revision: 2)
        let revoked = try envelope([.halloween], revision: 3)
        var response = legacyMotion
        StubURLProtocol.reset { _, request in
            expect(request.value(forHTTPHeaderField: "X-DiskOUT-Character-Schema") == "4", "request expanded catalog")
            expect(request.url?.path == "/v2/entitlements", "character ownership route")
            return StubURLProtocol.Plan(data: response)
        }
        let session = makeSession()
        let controller = PaddleBillingController(configuration: configuration, secureStore: makeStore(),
            session: session, purchasePollDelays: [0.02, 0.04, 0.08])
        var result: Bool?
        controller.refresh { result = $0 }
        expect(waitUntil { result != nil }, "Halloween refresh completes")
        expect(controller.ownedCharacterPacks == [.baseMotion, .halloween], "both historic purchases restored from schema 3")
        expect(!controller.canPurchase(.baseMotion) && controller.canPurchase(.christmas), "only new seasonal products can be bought")
        expect(configuration.checkoutURL(installationID: installationID, bindingSecret: "test", product: .baseMotion) == nil, "retired motion checkout blocked even before ownership")
        controller.startPurchasePolling(for: .baseMotion)
        expect(!controller.isPurchasePolling, "retired motion cannot start purchase polling")
        let checkout = controller.checkoutURL(for: .christmas)!
        expect(URLComponents(url: checkout, resolvingAgainstBaseURL: false)?.queryItems?.contains(URLQueryItem(name: "product", value: "christmas_2026_v1")) == true, "checkout targets product")
        controller.startPurchasePolling(for: .christmas)
        expect(controller.isPurchasePolling, "second purchase polls while first is owned")
        response = both
        result = nil; controller.refresh { result = $0 }
        expect(waitUntil { controller.ownedCharacterPacks == Set(CharacterPack.schema4) }, "second grant arrives")
        expect(!controller.isPurchasePolling, "target grant stops polling")
        response = revoked
        result = nil; controller.refresh { result = $0 }
        expect(waitUntil { result != nil }, "refund refresh finishes")
        expect(controller.ownedCharacterPacks == [.halloween], "refund only revokes target pack")
        response = both
        result = nil; controller.refresh { result = $0 }
        expect(waitUntil { result != nil }, "replay check finishes")
        expect(result == false && controller.ownedCharacterPacks == [.halloween], "older revision cannot resurrect refunded pack")
        controller.stop(); session.invalidateAndCancel()
    }

    private static func testPerpetualPacksAcrossOfflineRestarts() throws {
        let key = Curve25519.Signing.PrivateKey()
        let configuration = PaddleBillingConfiguration(infoDictionary: [
            "DiskOUTBillingBaseURL": "https://billing.test",
            "DiskOUTPaddleOneTimePriceID": oneTimePriceID,
            "DiskOUTEntitlementPublicKey": key.publicKey.rawRepresentation.base64EncodedString(),
            "DiskOUTCharacterPacksEnabled": true,
        ])
        let day: TimeInterval = 86_400
        let january = CharacterPack.newYear2027, february = CharacterPack.valentine2027
        let base = january.saleWindow!.saleStart
        let clock = TestBillingScheduler(now: base)
        func envelope(_ packs: Set<CharacterPack>, _ revision: Int64,
                      schema: Int = 5, install: String = installationID) throws -> Data {
            let ids: [CharacterPack] = schema == 3 ? [.baseMotion, .halloween]
                : schema == 4 ? CharacterPack.schema4 : CharacterPack.allCases
            let payload = CharacterEntitlementPayload(schemaVersion: schema, installID: install,
                revision: revision, issuedAt: clock.now,
                expiresAt: clock.now.addingTimeInterval(packs.isEmpty ? 900 : 30 * day),
                entitlements: ids.map {
                    .init(id: $0.rawValue, status: packs.contains($0) ? .active : .free)
                }, monthlySaleIDs: schema == 5 ? [february.rawValue] : nil)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let bytes = try encoder.encode(payload)
            return try JSONEncoder().encode(SignedEnvelope(payload: bytes.base64EncodedString(),
                signature: key.signature(for: bytes).base64EncodedString()))
        }
        let both: Set<CharacterPack> = [.halloween, january]
        let original = try envelope(both, 10)
        let historic = try [3, 4].map { try envelope([.halloween], 8, schema: $0) }
        let invalid = [try tamperingSignature(in: original), try envelope(both, 10, install: "other")]
        let store = makeStore()
        var reply: Data? = original
        StubURLProtocol.reset { _, _ in
            if let reply { return StubURLProtocol.Plan(data: reply) }
            return StubURLProtocol.Plan(statusCode: 503, data: Data())
        }
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        func launch(_ storage: MemoryBillingSecureStore, defaults: UserDefaults = .standard) -> PaddleBillingController {
            let controller = PaddleBillingController(configuration: configuration, secureStore: storage,
                defaults: defaults, session: session, scheduler: clock, monthlyArtwork: [january, february])
            controller.start()
            return controller
        }
        func refresh(_ controller: PaddleBillingController, success: Bool) {
            var result: Bool?
            controller.refresh { result = $0 }
            expect(waitUntil { result != nil } && result == success, "expected refresh outcome")
        }
        let first = launch(store)
        refresh(first, success: true)
        var transitions = 0
        first.onCharacterPacksChanged = { transitions += 1 }
        reply = nil
        clock.sleepWithoutRunningTimers(for: 32 * day)
        first.reconcileLease()
        refresh(first, success: false)
        expect(first.ownedCharacterPacks == both && transitions == 0,
               "passing day 30 offline cannot reset the selected character")
        expect(!first.canPurchase(february), "expired monthly offer cannot open a new checkout")
        first.stop()

        let second = launch(store)
        expect(second.ownedCharacterPacks == both && !second.canPurchase(february),
               "restore the purchases at launch without reviving stale sales data")
        refresh(second, success: false)
        reply = original
        refresh(second, success: false)
        reply = try envelope([], 9)
        refresh(second, success: false)
        expect(second.ownedCharacterPacks == both, "expired network and outdated revision have no effect")
        reply = try envelope([january], 11)
        refresh(second, success: true)
        expect(second.ownedCharacterPacks == [january], "confirmed refund removes only Halloween")
        second.stop()

        // A partial refund is still an active purchase, so checking only the aggregate
        // status would miss revocation when Keychain rejects both update and delete.
        let suite = "DiskOUT.PartialRefundTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let locked = MemoryBillingSecureStore(values: [
            "installation-id": Data(installationID.utf8), "entitlement-envelope": original
        ], failingAccounts: ["entitlement-envelope"], failingRemovalAccounts: ["entitlement-envelope"])
        let partial = PaddleBillingController(configuration: configuration, secureStore: locked,
            defaults: defaults, session: session, scheduler: clock)
        partial.start()
        expect(partial.ownedCharacterPacks == both, "partial refund test starts with both purchases")
        refresh(partial, success: true)
        expect(partial.ownedCharacterPacks == [january] && locked.data(for: "entitlement-envelope") == original,
               "partial refund takes effect even when the old record cannot be replaced")
        partial.stop()
        reply = nil
        let blocked = PaddleBillingController(configuration: configuration, secureStore: locked,
            defaults: defaults, session: session, scheduler: clock)
        blocked.start()
        refresh(blocked, success: false)
        expect(!blocked.ownedCharacterPacks.contains(.halloween), "unwritable stale cache cannot restore a refund")
        blocked.stop()
        reply = try envelope([january], 11)
        let recovered = PaddleBillingController(configuration: configuration, secureStore: store,
            defaults: defaults, session: session, scheduler: clock)
        recovered.start()
        refresh(recovered, success: true)
        expect(recovered.ownedCharacterPacks == [january], "fresh online check recovers the remaining pack")
        recovered.stop()

        clock.sleepWithoutRunningTimers(for: 400 * day)
        reply = nil
        for (index, record) in (historic + invalid).enumerated() {
            let test = launch(makeStore(cachedEntitlement: record))
            expect(test.ownedCharacterPacks == (index < historic.count ? [.halloween] : []),
                   "old schemas survive upgrades, wrong-install and damaged caches do not")
            refresh(test, success: false)
            test.stop()
        }
        let third = launch(store, defaults: defaults)
        expect(third.ownedCharacterPacks == [january], "partial refund survives over a year offline")
        refresh(third, success: false)
        reply = try envelope([], 12)
        refresh(third, success: true)
        expect(!third.hasPremiumAccess && third.ownedCharacterPacks.isEmpty, "transfer clears the old Mac")
        third.stop()
        clock.sleepWithoutRunningTimers(for: 400 * day)
        reply = try envelope(both, 11)
        let last = launch(store)
        refresh(last, success: false)
        expect(!last.hasPremiumAccess && last.ownedCharacterPacks.isEmpty,
               "even a very old signed denial prevents replay after relaunch")
        last.stop()
    }

    private static func testMonthlyPurchaseTimingAndLegacyCache() throws {
        let key = Curve25519.Signing.PrivateKey()
        let configuration = PaddleBillingConfiguration(infoDictionary: [
            "DiskOUTBillingBaseURL": "https://billing.test",
            "DiskOUTPaddleOneTimePriceID": oneTimePriceID,
            "DiskOUTEntitlementPublicKey": key.publicKey.rawRepresentation.base64EncodedString(),
            "DiskOUTCharacterPacksEnabled": true,
            "DiskOUTHalloweenPriceID": "pri_" + String(repeating: "c", count: 26),
            "DiskOUTChristmasPriceID": "pri_" + String(repeating: "d", count: 26),
        ])
        let january = CharacterPack.newYear2027, february = CharacterPack.valentine2027
        let cutoff = january.saleWindow!.saleEnd
        let clock = TestBillingScheduler(now: cutoff.addingTimeInterval(-2))
        let old: Set<CharacterPack> = [.halloween, .christmas]
        func envelope(_ owned: Set<CharacterPack>, revision: Int64, schema: Int = 5,
                      released: [CharacterPack] = [.newYear2027, .valentine2027]) throws -> Data {
            let packs = schema == 4 ? CharacterPack.schema4 : CharacterPack.allCases
            let payload = CharacterEntitlementPayload(schemaVersion: schema, installID: installationID,
                revision: revision, issuedAt: clock.now, expiresAt: clock.now.addingTimeInterval(600),
                entitlements: packs.map { .init(id: $0.rawValue, status: owned.contains($0) ? .active : .free) },
                monthlySaleIDs: schema == 5 ? released.map(\.rawValue) : nil)
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            let bytes = try encoder.encode(payload)
            return try JSONEncoder().encode(SignedEnvelope(payload: bytes.base64EncodedString(),
                signature: key.signature(for: bytes).base64EncodedString()))
        }
        let cached = try envelope(old, revision: 12, schema: 4)
        let store = makeStore(cachedEntitlement: cached)
        var response = try envelope(old, revision: 12)
        StubURLProtocol.reset { _, request in
            expect(request.value(forHTTPHeaderField: "X-DiskOUT-Character-Schema") == "4", "keep schema 4 fallback")
            expect(request.value(forHTTPHeaderField: "X-DiskOUT-Monthly-Schema") == "5", "opt in to monthly editions")
            return StubURLProtocol.Plan(data: response)
        }
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let controller = PaddleBillingController(configuration: configuration, secureStore: store, session: session,
            scheduler: clock, monthlyArtwork: [january, february], purchasePollDelays: [20, 40])
        var releaseChanges = 0
        controller.onMonthlyOffersChanged = { releaseChanges += 1 }
        func refresh(_ expected: Bool = true) {
            var result: Bool?
            controller.refresh { result = $0 }
            expect(waitUntil { result != nil } && result == expected, "signed monthly refresh result")
        }
        controller.start()
        expect(controller.ownedCharacterPacks == old, "cached 2026 purchases apply before the network")
        expect(!controller.canPurchase(january), "unverified offer stays closed")
        refresh()
        expect(releaseChanges == 1, "offer-only changes reach settings")
        expect(controller.canPurchase(january) && controller.checkoutURL(for: february) == nil,
               "January sale and February trial stay independent")
        let url = controller.checkoutURL(for: january)!
        expect(url.query == "product=newyear_2027" && url.fragment?.contains("binding_secret=") == true,
               "send only the edition ID in the URL query")
        controller.startPurchasePolling(for: january)
        clock.advance(by: 2)
        expect(!controller.canPurchase(january) && controller.canPurchase(february),
               "the current month changes even without a new lease")
        expect(controller.isPurchasePolling, "existing checkout continues across the cutoff")
        response = try envelope(old.union([january]), revision: 13)
        refresh()
        expect(!controller.isPurchasePolling && controller.ownedCharacterPacks == old.union([january]),
               "late confirmation grants the original edition")
        response = try envelope(old.union([january, february]), revision: 14, released: [])
        refresh()
        expect(!controller.canPurchase(february), "owned pack is never offered twice")
        response = try envelope(old.union([february]), revision: 15, released: [])
        refresh()
        expect(controller.ownedCharacterPacks == old.union([february]), "one refund leaves the other three packs intact")
        response = cached
        refresh(false)
        expect(controller.ownedCharacterPacks == old.union([february]), "old response cannot erase new ownership")
        controller.stop()
        let relaunched = PaddleBillingController(configuration: configuration, secureStore: store, session: session,
            scheduler: clock, monthlyArtwork: [])
        response = try envelope(old, revision: 16)
        relaunched.start()
        expect(relaunched.ownedCharacterPacks == old.union([february]), "cache survives restart without artwork")
        var completed = false
        relaunched.refresh { completed = $0 }
        expect(waitUntil { completed } && !relaunched.canPurchase(february),
               "a signed sale still requires bundled artwork")
        relaunched.stop()
    }

    static func main() throws {
        precondition(Thread.isMainThread)
        try testMonthlyPurchaseTimingAndLegacyCache()
        try testPerpetualPacksAcrossOfflineRestarts()
        try testIndependentCharacterPurchasesAndRevocation()
        testMissingConfigurationFailsClosedWithoutNetwork()
        testConfigurationRejectsMalformedPublicSettingsAndPreservesBasePath()
        testBindingCredentialPersistenceFailsClosed()
        try testReadErrorsPreserveExistingBillingCredentials()
        testInstallationIDPersistenceFailsClosed()
        testLegacyPortalCredentialCreatesFreshBindingWithoutDeletingLegacy()
        try testMissingInstallationRotatesSurvivingBindingSecret()
        try testValidSignedActiveLeaseGrants()
        try testConcurrentRefreshIsSingleFlight()
        try testTamperedRefreshPreservesCachedLease()
        try testSignedWrongBindingPreservesCachedLease()
        try testSignedInvalidV2PayloadsFailClosed()
        try testSignedRefundedLeaseRevokes()
        try testSignedChargebackLeaseRevokes()
        try testDenialPersistenceFailureRemovesStaleGrant()
        try testUnwritableRevocationCannotReviveOldGrant()
        try testOfflineLegacyPurchaseRequiresVerifiedLocalRecord()
        try testAutomaticRenewalExtendsActiveLease()
        try testPerpetualLeaseRefreshesEveryTwentyFourHours()
        try testLeaseReconciliationAfterSleepingThroughDeadlines()
        try testDelayedRenewalAfterOriginalWindow()
        try testPurchasePollAndRenewalShareSingleFlight()
        try testStopCancelsAllScheduledBillingWork()
        testDefaultPurchasePollingCoversDelayedWebhooksButIsBounded()
        testPremiumRefreshCallbackURLIsExactAndParameterFree()
        try testPurchaseReturnAndCallbackRefreshAreImmediateSingleFlight()
        try testColdLaunchCallbackRefreshesWithoutPollingState()
        testCancelPurchasePollingIsImmediateIdempotentAndRestartable()
        try testCancelPurchasePollingWinsReentrancyAndLateRefreshRace()
        try testPurchasePollingStopsAfterBoundedFreeResponses()
        try testPurchasePollingStopsWhenWebhookBecomesActive()
        try testRestoreSuccessUsesHashedCurrentCredentialAndSignedRefresh()
        try testRestoreMatchesSourceReceiptsToSignedPacks()
        try testRestoreFailureAndIdempotentRetryReuseRequestID()
        try testRestoreAcknowledgementRefreshFailureRetainsRequestID()
        try testRestoreAttemptCleanupFailurePreservesSignedSuccess()
        try testRestoreTargetChangeRotatesRequestID()
        try testRestoreForcesFreshEntitlementAfterStaleRefresh()
        try testNewRestoreCancelsOlderRestoreGeneration()
        testStopIgnoresDelayedRestoreAcknowledgement()
        try testPurchaseDetailsUsesPostAndValidatesPaddleHost()
        try testStopIgnoresDelayedRefresh()
        print("PaddleBillingControllerTests: PASS")
    }
}
