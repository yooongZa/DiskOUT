import CryptoKit
import Foundation
import os
import Security

private let billingLog = Logger(subsystem: "com.yongza.ejectdrives", category: "billing")

struct PaddleBillingConfiguration {
    static let oneTimePriceUSD = "4.99"

    let baseURL: URL?
    let oneTimePriceID: String
    let entitlementPublicKey: Data?
    let characterPacksEnabled: Bool
    let characterPriceIDs: [CharacterPack: String]

    init(infoDictionary: [String: Any] = Bundle.main.infoDictionary ?? [:]) {
        characterPacksEnabled = infoDictionary["DiskOUTCharacterPacksEnabled"] as? Bool ?? false
        characterPriceIDs = [
            .baseMotion: infoDictionary["DiskOUTBaseMotionPriceID"] as? String ?? "",
            .christmas: infoDictionary["DiskOUTChristmasPriceID"] as? String ?? "",
            .halloween: infoDictionary["DiskOUTHalloweenPriceID"] as? String ?? "",
        ]
        oneTimePriceID = (infoDictionary["DiskOUTPaddleOneTimePriceID"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let baseString = (infoDictionary["DiskOUTBillingBaseURL"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let candidate = URL(string: baseString), Self.isAllowedBillingURL(candidate) {
            baseURL = candidate
        } else {
            baseURL = nil
        }

        let publicKeyString = (infoDictionary["DiskOUTEntitlementPublicKey"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        entitlementPublicKey = Data(base64Encoded: publicKeyString)
    }

    var isConfigured: Bool {
        baseURL != nil && Self.isValidPaddlePriceID(oneTimePriceID) && entitlementPublicKey?.count == 32
    }

    func checkoutURL(installationID: String, bindingSecret: String, product: CharacterPack? = nil,
                     monthlyOffers: Set<CharacterPack> = []) -> URL? {
        guard let url = endpoint(path: "/checkout"),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        if let product {
            guard canPurchase(product, monthlyOffers: monthlyOffers) else { return nil }
            components.queryItems = [URLQueryItem(name: "product", value: product.rawValue)]
        } else if characterPacksEnabled {
            return nil // Updated clients never sell the retired basic-artwork product.
        }
        // URL fragments are not sent in HTTP requests or Worker request logs. Checkout JavaScript
        // removes both binding values from browser history before passing them to Paddle custom data.
        var fragment = URLComponents()
        fragment.queryItems = [
            URLQueryItem(name: "install_id", value: installationID),
            URLQueryItem(name: "binding_secret", value: bindingSecret),
        ]
        components.percentEncodedFragment = fragment.percentEncodedQuery
        return components.url
    }

    func entitlementURL() -> URL? {
        endpoint(path: characterPacksEnabled ? "/v2/entitlements" : "/v1/entitlement")
    }

    func canPurchase(_ product: CharacterPack, monthlyOffers: Set<CharacterPack> = []) -> Bool {
        guard product != .baseMotion, characterPacksEnabled, isConfigured else { return false }
        if product.saleWindow != nil { return monthlyOffers.contains(product) }
        guard let priceID = characterPriceIDs[product], Self.isValidPaddlePriceID(priceID),
              priceID != oneTimePriceID else { return false }
        return characterPriceIDs.filter { Self.isValidPaddlePriceID($0.value) && $0.value == priceID }.count == 1
    }

    func restoreURL() -> URL? {
        endpoint(path: "/v1/restore")
    }

    func portalURL() -> URL? {
        endpoint(path: "/v1/portal")
    }

    private func endpoint(path: String) -> URL? {
        guard isConfigured, let baseURL,
              var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = basePath + path
        return components.url
    }

    private static func isAllowedBillingURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              url.user == nil,
              url.password == nil,
              url.query == nil,
              url.fragment == nil else { return false }
        if scheme == "https" { return true }
        return scheme == "http" && (host == "localhost" || host == "127.0.0.1" || host == "::1")
    }

    private static func isValidPaddlePriceID(_ value: String) -> Bool {
        let prefix = "pri_"
        guard value.hasPrefix(prefix), value.utf8.count == prefix.utf8.count + 26 else { return false }
        return value.utf8.dropFirst(prefix.utf8.count).allSatisfy { byte in
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) ||
                (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
        }
    }
}

/// The browser callback is only an authenticated-refresh hint. It never carries credentials or
/// grants access; the app still requires a valid Worker-signed entitlement before showing Premium.
enum PremiumRefreshCallbackPolicy {
    static let callbackURLString = "diskout://premium/refresh"

    static func accepts(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "diskout",
              components.host?.lowercased() == "premium",
              components.path == "/refresh",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.percentEncodedQuery == nil,
              components.percentEncodedFragment == nil else {
            return false
        }
        return true
    }
}

private struct SignedPremiumEntitlement: Codable {
    let payload: String
    let signature: String
}

private enum VerifiedBillingPayload {
    case legacy(PremiumAccessPayload)
    case characters(CharacterEntitlementPayload)
    var status: PremiumEntitlementStatus {
        switch self {
        case .legacy(let value): return value.status
        case .characters(let value): return value.activePacks.isEmpty ? .free : .active
        }
    }
    var issuedAt: Date {
        switch self { case .legacy(let value): return value.issuedAt; case .characters(let value): return value.issuedAt }
    }
    var expiresAt: Date {
        switch self { case .legacy(let value): return value.expiresAt; case .characters(let value): return value.expiresAt }
    }
}

private struct PaddlePortalSessionResponse: Codable {
    let url: String
}

private struct PaddleRestoreRequest: Codable {
    let requestID: String
    let newCredentialSHA256: String

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case newCredentialSHA256 = "new_credential_sha256"
    }
}

enum PurchaseRestoreResult: Equatable {
    case restored, refreshed, unconfirmed, failed
}

private struct PaddleRestoreResponse: Decodable {
    let ok: Bool
    let result: String
    let restoredActivePackIDs: [String]?

    enum CodingKeys: String, CodingKey {
        case ok, result
        case restoredActivePackIDs = "restored_active_pack_ids"
    }

    var isSuccessful: Bool {
        ok && (result == "restored" || result == "already_restored")
    }
}

private struct PersistedRestoreAttempt: Codable {
    let sourceSecretHash: String
    let targetInstallationID: String
    let targetCredentialHash: String
    let requestID: String

    enum CodingKeys: String, CodingKey {
        case sourceSecretHash = "source_secret_hash"
        case targetInstallationID = "target_installation_id"
        case targetCredentialHash = "target_credential_hash"
        case requestID = "request_id"
    }
}

private struct BillingBindingCredentials {
    let installationID: String
    let bindingSecret: String
}

protocol BillingSecureStore {
    /// Only a confirmed missing item returns nil. Never replace credentials after a read error.
    func data(for account: String) throws -> Data?
    @discardableResult func set(_ data: Data, for account: String) -> Bool
    @discardableResult func remove(account: String) -> Bool
}

protocol BillingScheduledAction: AnyObject {
    func cancel()
}

enum BillingDeadline {
    case after(TimeInterval) // Short checkout polling intervals use uptime.
    case at(Date)            // Signed lease dates continue to advance during sleep.
}

protocol BillingScheduling: AnyObject {
    var now: Date { get }

    @discardableResult
    func schedule(_ deadline: BillingDeadline,
                  action: @escaping () -> Void) -> BillingScheduledAction
}

private final class MainQueueBillingScheduledAction: BillingScheduledAction {
    private var timer: DispatchSourceTimer?

    init(deadline: BillingDeadline, action: @escaping () -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        self.timer = timer
        switch deadline {
        case .after(let delay): timer.schedule(deadline: .now() + max(0, delay))
        case .at(let date): timer.schedule(wallDeadline: .now() + max(0, date.timeIntervalSinceNow))
        }
        timer.setEventHandler { [weak self] in
            guard let self, self.timer != nil else { return }
            self.timer?.setEventHandler {}
            self.timer?.cancel()
            self.timer = nil
            action()
        }
        timer.resume()
    }

    func cancel() {
        timer?.setEventHandler {}
        timer?.cancel()
        timer = nil
    }

    deinit {
        cancel()
    }
}

private final class MainQueueBillingScheduler: BillingScheduling {
    var now: Date { Date() }

    func schedule(_ deadline: BillingDeadline,
                  action: @escaping () -> Void) -> BillingScheduledAction {
        MainQueueBillingScheduledAction(deadline: deadline, action: action)
    }
}

struct PaddleBillingRefreshSchedule {
    /// A fresh lease is renewed no later than the active refresh interval, or earlier when its
    /// signed expiry window requires it. The one-second floor prevents a stale, non-extending
    /// response from causing a tight request loop close to expiry.
    let renewalLeadFraction: Double
    let maximumRenewalLeadTime: TimeInterval
    let minimumRenewalDelay: TimeInterval
    /// Keep checking for refunds and transfers without ever revoking a purchase on a timer.
    let maximumActiveRefreshInterval: TimeInterval
    /// Offline retries back off and then continue at the last interval.
    let renewalRetryDelays: [TimeInterval]

    init(renewalLeadFraction: Double = 0.25,
         maximumRenewalLeadTime: TimeInterval = 12 * 60 * 60,
         minimumRenewalDelay: TimeInterval = 1,
         maximumActiveRefreshInterval: TimeInterval = 24 * 60 * 60,
         renewalRetryDelays: [TimeInterval] = [15, 30, 60, 120, 300, 600, 1_800, 3_600, 10_800, 21_600]) {
        self.renewalLeadFraction = min(max(renewalLeadFraction, 0), 1)
        self.maximumRenewalLeadTime = max(0, maximumRenewalLeadTime)
        self.minimumRenewalDelay = max(0.001, minimumRenewalDelay)
        self.maximumActiveRefreshInterval = max(0.001, maximumActiveRefreshInterval)
        self.renewalRetryDelays = renewalRetryDelays.map { max(0.001, $0) }
    }
}

final class KeychainBillingSecureStore: BillingSecureStore {
    private let service = "com.yongza.ejectdrives.paddle-billing"

    func data(for account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return try Self.readResult(status: status, result: result)
    }

    static func readResult(status: OSStatus, result: CFTypeRef?) throws -> Data? {
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            let code = status == errSecSuccess ? errSecDecode : status
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(code))
        }
        return data
    }

    @discardableResult
    func set(_ data: Data, for account: String) -> Bool {
        let key: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let updateStatus = SecItemUpdate(
            key as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else { return false }

        var insert = key
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    func remove(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// Paddle client state is main-thread confined. Checkout success never unlocks the app directly:
/// only a backend lease signed with the configured Ed25519 key can grant premium access.
final class PaddleBillingController {
    private static let installationAccount = "installation-id"
    private static let entitlementAccount = "entitlement-envelope"
    private static let bindingSecretAccount = "binding-secret"
    private static let legacyPortalSecretAccount = "portal-secret"
    private static let restoreAttemptAccount = "restore-attempt"
    /// Twelve bounded minutes cover normal webhook delays without leaving a permanent poller.
    static let defaultPurchasePollDelays: [TimeInterval] = [2, 4, 8, 16, 30, 60, 120, 180, 300]

    private let configuration: PaddleBillingConfiguration
    private let secureStore: BillingSecureStore
    private let session: URLSession
    private let scheduler: BillingScheduling
    private let refreshSchedule: PaddleBillingRefreshSchedule
    private let purchasePollDelays: [TimeInterval]
    private(set) var installationID = ""
    private var bindingSecret: String?
    private var retryKeychainAfterUnlock = false
    private var entitlementCacheUnreadable = false
    private(set) var hasPremiumAccess = false
    private(set) var entitlementStatus: PremiumEntitlementStatus = .free
    private(set) var isPurchasePolling = false
    private(set) var ownedCharacterPacks = Set<CharacterPack>()
    private(set) var purchaseTarget: CharacterPack?
    private var lastCharacterPayload: CharacterEntitlementPayload?
    private let monthlyArtwork: Set<CharacterPack>
    private var releasedMonthlyPacks = Set<CharacterPack>()
    var onMonthlyOffersChanged: (() -> Void)?
    var onCharacterPacksChanged: (() -> Void)?

    var onAccessChanged: ((Bool) -> Void)?
    var onPurchasePollingChanged: ((Bool) -> Void)?

    private var refreshTask: URLSessionDataTask?
    private var portalTask: URLSessionDataTask?
    private var restoreTask: URLSessionDataTask?
    private var refreshGeneration = 0
    private var portalGeneration = 0
    private var restoreGeneration = 0
    private var refreshCompletions: [(Bool) -> Void] = []
    private var portalCompletions: [(URL?) -> Void] = []
    private var restoreCompletion: ((PurchaseRestoreResult) -> Void)?
    private var purchasePollGeneration = 0
    private var leaseGeneration = 0
    private var purchasePollTask: BillingScheduledAction?
    private var leaseRenewalTask: BillingScheduledAction?
    private var nextLeaseRenewal: (date: Date, retryIndex: Int)?
    private var isStopped = false

    // A failed Keychain replacement AND deletion must not revive a revoked purchase on restart.
    // This flag can only suppress a cache. It contains no credentials and never grants access.
    private static let staleCacheKey = "billing.discardRevokedCache"
    private let defaults: UserDefaults

    init(configuration: PaddleBillingConfiguration = PaddleBillingConfiguration(),
         secureStore: BillingSecureStore = KeychainBillingSecureStore(),
         defaults: UserDefaults = .standard,
         session: URLSession = .shared,
         scheduler: BillingScheduling = MainQueueBillingScheduler(),
         refreshSchedule: PaddleBillingRefreshSchedule = PaddleBillingRefreshSchedule(),
         monthlyArtwork: Set<CharacterPack> = [],
         purchasePollDelays: [TimeInterval] = PaddleBillingController.defaultPurchasePollDelays) {
        self.configuration = configuration
        self.secureStore = secureStore
        self.defaults = defaults
        self.session = session
        self.scheduler = scheduler
        self.refreshSchedule = refreshSchedule
        self.monthlyArtwork = monthlyArtwork
        self.purchasePollDelays = purchasePollDelays
        if configuration.isConfigured { loadCredentials() }
    }

    private func loadCredentials() {
        retryKeychainAfterUnlock = false
        do {
            guard let credentials = try Self.loadOrCreateBindingCredentials(store: secureStore) else { return }
            installationID = credentials.installationID
            bindingSecret = credentials.bindingSecret
        } catch {
            retryKeychainAfterUnlock = Self.canRetryAfterUnlock(error)
            billingLog.error("Billing credentials unavailable; existing Keychain items preserved")
        }
    }

    // Only retry a locked/unavailable Keychain automatically. Do not repeat an ACL denial.
    private static func canRetryAfterUnlock(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSOSStatusErrorDomain &&
            [Int(errSecInteractionNotAllowed), Int(errSecNotAvailable)].contains(error.code)
    }

    /// Public configuration and both persistent local binding credentials are required. This
    /// prevents an orphan purchase tied to an installation identifier that disappears on relaunch.
    var isConfigured: Bool {
        configuration.isConfigured && !installationID.isEmpty && bindingSecret != nil && !entitlementCacheUnreadable
    }

    var checkoutURL: URL? {
        guard isConfigured, let bindingSecret else { return nil }
        return configuration.checkoutURL(installationID: installationID, bindingSecret: bindingSecret)
    }

    private var monthlyOffers: Set<CharacterPack> {
        let now = scheduler.now
        // Keeping a paid pack past the check deadline must not extend a stale sales list.
        if hasPremiumAccess, let lastCharacterPayload, now >= lastCharacterPayload.expiresAt { return [] }
        return releasedMonthlyPacks.filter { $0.saleWindow?.phase(at: now) == .onSale }
    }

    func canPurchase(_ product: CharacterPack) -> Bool {
        isConfigured && !ownedCharacterPacks.contains(product) &&
            configuration.canPurchase(product, monthlyOffers: monthlyOffers)
    }

    func checkoutURL(for product: CharacterPack) -> URL? {
        guard canPurchase(product), let bindingSecret else { return nil }
        return configuration.checkoutURL(installationID: installationID, bindingSecret: bindingSecret,
                                         product: product, monthlyOffers: monthlyOffers)
    }

    private var purchaseTargetGranted: Bool {
        if let purchaseTarget { return ownedCharacterPacks.contains(purchaseTarget) }
        return hasPremiumAccess
    }

    var canOpenPurchaseDetails: Bool {
        hasPremiumAccess && isConfigured && configuration.portalURL() != nil
    }

    var recoveryCode: String? {
        guard isConfigured, let bindingSecret else { return nil }
        return "DOUT1.\(bindingSecret)"
    }

    // Compatibility shims for AppDelegate builds that still use the subscription-era names.
    var canManageSubscription: Bool { canOpenPurchaseDetails }
    var subscriptionStatus: PremiumEntitlementStatus { entitlementStatus }

    func start() {
        precondition(Thread.isMainThread)
        guard configuration.isConfigured, !installationID.isEmpty, bindingSecret != nil else { return }
        isStopped = false
        let cached: Data?
        do {
            cached = try secureStore.data(for: Self.entitlementAccount)
            entitlementCacheUnreadable = false
            retryKeychainAfterUnlock = false
        } catch {
            // Without the stored revision we cannot safely accept or persist a new envelope.
            // Keep the last verified purchases in memory.
            entitlementCacheUnreadable = true
            retryKeychainAfterUnlock = Self.canRetryAfterUnlock(error)
            billingLog.error("Cannot read the cached entitlement; refresh suspended")
            return
        }
        if let cached, let payload = verifiedPayload(from: cached, source: .keychain) {
            // Retain even a denial's revision so an older response cannot undo a transfer.
            if case .characters(let previous) = payload { lastCharacterPayload = previous }
            if !defaults.bool(forKey: Self.staleCacheKey) { apply(payload: payload) }
        }
        refresh()
    }

    func refresh(completion: ((Bool) -> Void)? = nil) {
        precondition(Thread.isMainThread)
        if let completion { refreshCompletions.append(completion) }
        guard !isStopped else {
            finishRefresh(success: false)
            return
        }
        guard refreshTask == nil else { return }
        guard isConfigured,
              let bindingSecret,
              let url = configuration.entitlementURL() else {
            finishRefresh(success: false)
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 10
        request.setValue("Bearer \(bindingSecret)", forHTTPHeaderField: "Authorization")
        request.setValue(installationID, forHTTPHeaderField: "X-DiskOUT-Install-ID")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        if configuration.characterPacksEnabled {
            request.setValue("4", forHTTPHeaderField: "X-DiskOUT-Character-Schema")
            request.setValue("5", forHTTPHeaderField: "X-DiskOUT-Monthly-Schema")
        }
        refreshGeneration += 1
        let generation = refreshGeneration
        let task = session.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self, self.refreshGeneration == generation else { return }
                self.refreshTask = nil
                guard error == nil,
                      let http = response as? HTTPURLResponse,
                      http.statusCode == 200,
                      let data,
                      data.count <= 16_384,
                      let payload = self.verifiedPayload(from: data, source: .network) else {
                    billingLog.error("Entitlement refresh failed; keeping the last verified purchases")
                    self.finishRefresh(success: false)
                    return
                }

                let removesCharacterAccess: Bool
                if case .characters(let value) = payload {
                    removesCharacterAccess = !self.ownedCharacterPacks.subtracting(value.activePacks).isEmpty
                } else { removesCharacterAccess = false }
                // Update in place so a partial refund never leaves a gap between delete and add.
                if self.secureStore.set(data, for: Self.entitlementAccount) {
                    if self.defaults.bool(forKey: Self.staleCacheKey) {
                        self.defaults.removeObject(forKey: Self.staleCacheKey)
                    }
                } else {
                    billingLog.error("Could not persist verified entitlement in Keychain")
                    if payload.status != .active || removesCharacterAccess,
                       !self.secureStore.remove(account: Self.entitlementAccount) {
                        self.defaults.set(true, forKey: Self.staleCacheKey)
                        billingLog.error("Suppressed a revoked cache that Keychain could not remove")
                    }
                }
                self.apply(payload: payload)
                self.finishRefresh(success: true)
            }
        }
        refreshTask = task
        task.resume()
    }

    /// Called after the checkout browser opens. A canceled checkout simply exhausts this bounded
    /// polling schedule and leaves the existing access state unchanged; another click starts fresh.
    func startPurchasePolling(for product: CharacterPack? = nil) {
        precondition(Thread.isMainThread)
        guard !isStopped, isConfigured else { return }
        // A checkout opened just before midnight can finish after its sales window closes.
        if let product, !configuration.canPurchase(product, monthlyOffers: releasedMonthlyPacks) { return }
        purchaseTarget = product
        purchasePollGeneration += 1
        let generation = purchasePollGeneration
        purchasePollTask?.cancel()
        purchasePollTask = nil
        setPurchasePolling(true)
        schedulePurchasePoll(index: 0, generation: generation)
    }

    /// Stops checkout polling immediately. An entitlement request that is already shared with
    /// another billing lifecycle may still finish, but its late polling completion cannot enqueue
    /// another poll or reactivate the polling UI state.
    func cancelPurchasePolling() {
        precondition(Thread.isMainThread)
        purchasePollGeneration += 1
        purchasePollTask?.cancel()
        purchasePollTask = nil
        setPurchasePolling(false)
    }

    /// Returning focus from the checkout browser is a best-effort fast path. It is intentionally
    /// active only while a bounded purchase poll is running, so ordinary app activations do not
    /// add billing traffic. `refresh()` remains single-flight if a timer fires at the same moment.
    func refreshAfterReturningFromCheckout() {
        precondition(Thread.isMainThread)
        guard isPurchasePolling else { return }
        refresh()
    }

    /// A custom-URL callback may cold-launch DiskOUT after the in-memory polling state was lost.
    /// Treat it only as a refresh hint: the binding credential and Ed25519 lease validation remain
    /// the sole authority, and overlapping callbacks coalesce through `refresh()`.
    func refreshAfterPurchaseCallback() {
        precondition(Thread.isMainThread)
        guard !isStopped, isConfigured else { return }
        refresh()
    }

    func requestPurchaseDetailsURL(completion: @escaping (URL?) -> Void) {
        precondition(Thread.isMainThread)
        guard !isStopped else {
            completion(nil)
            return
        }
        guard canOpenPurchaseDetails,
              let bindingSecret,
              let url = configuration.portalURL() else {
            completion(nil)
            return
        }
        portalCompletions.append(completion)
        guard portalTask == nil else { return }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 10
        request.setValue("Bearer \(bindingSecret)", forHTTPHeaderField: "Authorization")
        request.setValue(installationID, forHTTPHeaderField: "X-DiskOUT-Install-ID")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        portalGeneration += 1
        let generation = portalGeneration
        let task = session.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self, self.portalGeneration == generation else { return }
                self.portalTask = nil
                guard error == nil,
                      let http = response as? HTTPURLResponse,
                      http.statusCode == 200,
                      let data,
                      data.count <= 4_096,
                      let payload = try? JSONDecoder().decode(PaddlePortalSessionResponse.self, from: data),
                      let portalURL = URL(string: payload.url),
                      Self.isAllowedPaddlePortalURL(portalURL) else {
                    self.finishPortal(url: nil)
                    return
                }
                self.finishPortal(url: portalURL)
            }
        }
        portalTask = task
        task.resume()
    }

    func requestPortalURL(completion: @escaping (URL?) -> Void) {
        requestPurchaseDetailsURL(completion: completion)
    }

    func restorePurchase(using recoveryCode: String, completion: @escaping (PurchaseRestoreResult) -> Void) {
        precondition(Thread.isMainThread)
        guard !isStopped,
              isConfigured,
              let sourceSecret = Self.bindingSecret(fromRecoveryCode: recoveryCode),
              let bindingSecret,
              let url = configuration.restoreURL(),
              let requestID = persistedRestoreRequestID(for: sourceSecret) else {
            completion(.failed)
            return
        }

        guard var request = Self.makeRestoreRequest(
            url: url,
            installationID: installationID,
            sourceSecret: sourceSecret,
            requestID: requestID,
            currentBindingSecret: bindingSecret
        ) else {
            completion(.failed)
            return
        }
        if configuration.characterPacksEnabled {
            request.setValue("2", forHTTPHeaderField: "X-DiskOUT-Restore-Schema")
        }

        // A newer restore request owns the shared completion. Build its immutable request first,
        // then replace the prior lifecycle. The old completion runs only after the new task is
        // installed so callback reentrancy can cancel the correct task without state overwrite.
        restoreGeneration += 1
        let generation = restoreGeneration
        restoreTask?.cancel()
        restoreTask = nil
        let previousCompletion = restoreCompletion
        restoreCompletion = completion

        let task = session.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self,
                      !self.isStopped,
                      self.restoreGeneration == generation else { return }
                self.restoreTask = nil
                guard error == nil,
                      let http = response as? HTTPURLResponse,
                      http.statusCode == 200,
                      let data,
                      data.count <= 4_096,
                      let responsePayload = try? JSONDecoder().decode(PaddleRestoreResponse.self, from: data),
                      responsePayload.isSuccessful else {
                    self.finishRestore(generation: generation, result: .failed)
                    return
                }

                // Restore acknowledgement is not an entitlement. Only the separately fetched,
                // Ed25519-signed lease may change Premium access.
                let priorPacks = self.ownedCharacterPacks
                self.forceRefreshAfterRestore { [weak self] refreshSucceeded in
                    guard let self,
                          !self.isStopped,
                          self.restoreGeneration == generation else { return }
                    let result: PurchaseRestoreResult
                    if !refreshSucceeded {
                        result = .failed
                    } else if !self.configuration.characterPacksEnabled {
                        result = self.hasPremiumAccess ? .restored : .failed
                    } else if let ids = responsePayload.restoredActivePackIDs {
                        // A valid transferred purchase may cover an already-owned pack.
                        let confirmed = self.ownedCharacterPacks.contains { ids.contains($0.rawValue) }
                        result = confirmed ? .restored : .unconfirmed
                    } else {
                        // An unrelated purchase can appear during an older Worker's refresh.
                        result = self.ownedCharacterPacks.isSubset(of: priorPacks) ? .unconfirmed : .refreshed
                    }
                    // A new ID requires purchases still bound to the source. Preserve this
                    // ID to recheck a moved purchase after a reversal or Worker upgrade.
                    if result == .restored { self.retireCompletedRestoreAttempt() }
                    self.finishRestore(generation: generation, result: result)
                }
            }
        }
        restoreTask = task
        task.resume()
        previousCompletion?(.failed)
    }

    /// Internal request factory kept deterministic so security-sensitive body/header placement can
    /// be tested without relying on URLProtocol, which strips upload bodies on some macOS releases.
    static func makeRestoreRequest(
        url: URL,
        installationID: String,
        sourceSecret: String,
        requestID: String,
        currentBindingSecret: String
    ) -> URLRequest? {
        let payload = PaddleRestoreRequest(
            requestID: requestID,
            newCredentialSHA256: sha256Hex(Data(currentBindingSecret.utf8))
        )
        guard let body = try? JSONEncoder().encode(payload) else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 10
        request.setValue("Bearer \(sourceSecret)", forHTTPHeaderField: "Authorization")
        request.setValue(installationID, forHTTPHeaderField: "X-DiskOUT-Install-ID")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    func stop() {
        precondition(Thread.isMainThread)
        isStopped = true
        refreshGeneration += 1
        refreshTask?.cancel()
        refreshTask = nil
        portalGeneration += 1
        portalTask?.cancel()
        portalTask = nil
        let pendingPortalCompletions = portalCompletions
        portalCompletions.removeAll()
        restoreGeneration += 1
        restoreTask?.cancel()
        restoreTask = nil
        let restoreCompletion = self.restoreCompletion
        self.restoreCompletion = nil
        restoreCompletion?(.failed)
        let completions = refreshCompletions
        refreshCompletions.removeAll()
        completions.forEach { $0(false) }
        cancelPurchasePolling()
        leaseGeneration += 1
        cancelLeaseTasks()
        pendingPortalCompletions.forEach { $0(nil) }
    }

    private static func isAllowedPaddlePortalURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else { return false }
        return host.hasSuffix(".paddle.com")
    }

    private func finishPortal(url: URL?) {
        let completions = portalCompletions
        portalCompletions.removeAll()
        completions.forEach { $0(url) }
    }

    private func finishRestore(generation: Int, result: PurchaseRestoreResult) {
        guard restoreGeneration == generation else { return }
        let completion = restoreCompletion
        restoreCompletion = nil
        completion?(result)
    }

    private func schedulePurchasePoll(index: Int, generation: Int) {
        guard !isStopped, purchasePollGeneration == generation else { return }
        guard index < purchasePollDelays.count else {
            setPurchasePolling(false)
            return
        }
        purchasePollTask = scheduler.schedule(.after(purchasePollDelays[index])) { [weak self] in
            guard let self,
                  !self.isStopped,
                  self.purchasePollGeneration == generation else { return }
            self.purchasePollTask = nil
            self.refresh { [weak self] _ in
                guard let self,
                      !self.isStopped,
                      self.purchasePollGeneration == generation else { return }
                if self.purchaseTargetGranted {
                    self.purchasePollGeneration += 1
                    self.purchasePollTask?.cancel()
                    self.purchasePollTask = nil
                } else {
                    self.schedulePurchasePoll(index: index + 1, generation: generation)
                }
            }
        }
    }

    private func verifiedPayload(from envelopeData: Data, source: BillingProofSource) -> VerifiedBillingPayload? {
        guard isConfigured,
              let publicKeyData = configuration.entitlementPublicKey,
              let envelope = try? JSONDecoder().decode(SignedPremiumEntitlement.self, from: envelopeData),
              let payloadData = Data(base64Encoded: envelope.payload),
              let signatureData = Data(base64Encoded: envelope.signature),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData),
              publicKey.isValidSignature(signatureData, for: payloadData) else { return nil }
        if configuration.characterPacksEnabled,
           let payload = try? Self.payloadDecoder().decode(CharacterEntitlementPayload.self, from: payloadData),
           payload.accepts(installID: installationID, now: scheduler.now,
                           previous: lastCharacterPayload, source: source) {
            return .characters(payload)
        }
        guard lastCharacterPayload == nil,
              let payload = try? Self.payloadDecoder().decode(PremiumAccessPayload.self, from: payloadData),
              PremiumAccessPolicy.acceptsLease(payload: payload, expectedInstallID: installationID,
                  expectedPriceID: configuration.oneTimePriceID, now: scheduler.now, source: source) else { return nil }
        return .legacy(payload)
    }

    private func apply(payload: VerifiedBillingPayload) {
        entitlementStatus = payload.status
        let granted = payload.status == .active
        let packs: Set<CharacterPack>
        let previousReleases = releasedMonthlyPacks
        switch payload {
        case .legacy:
            packs = [] // Legacy envelopes never grant new product IDs on the client.
            releasedMonthlyPacks = []
        case .characters(let value):
            lastCharacterPayload = value
            packs = value.activePacks
            // A past purchase survives offline. Old checkout offers do not.
            releasedMonthlyPacks = scheduler.now < value.expiresAt ? monthlyArtwork.intersection(
                (value.monthlySaleIDs ?? []).compactMap(CharacterPack.init(rawValue:))) : []
        }
        setCharacterPacks(packs)
        setAccess(granted)
        if previousReleases != releasedMonthlyPacks { onMonthlyOffersChanged?() }

        leaseGeneration += 1
        let generation = leaseGeneration
        cancelLeaseTasks()

        guard granted else { return }
        stopPurchasePollingAfterGrant()
        scheduleLeaseRenewal(for: payload, generation: generation)
    }

    private func scheduleLeaseRenewal(for payload: VerifiedBillingPayload, generation: Int) {
        let now = scheduler.now
        // start() always checks immediately. A years-old cache still needs a future check
        // if that request fails, without spinning on its past expires_at date.
        if payload.expiresAt <= now {
            scheduleLeaseRenewalRetry(index: 0, generation: generation)
            return
        }
        let leaseDuration = payload.expiresAt.timeIntervalSince(payload.issuedAt)
        let renewalLead = min(
            refreshSchedule.maximumRenewalLeadTime,
            max(0, leaseDuration * refreshSchedule.renewalLeadFraction)
        )
        let desiredDelay = payload.expiresAt
            .addingTimeInterval(-renewalLead)
            .timeIntervalSince(now)
        let expirationDrivenDelay = max(refreshSchedule.minimumRenewalDelay, desiredDelay)
        let delay = min(refreshSchedule.maximumActiveRefreshInterval, expirationDrivenDelay)
        scheduleRenewal(at: now.addingTimeInterval(delay), retryIndex: 0, generation: generation)
    }

    private func scheduleLeaseRenewalRetry(index: Int, generation: Int) {
        guard leaseGeneration == generation, hasPremiumAccess else { return }
        let delays = refreshSchedule.renewalRetryDelays
        let delay = delays.isEmpty ? refreshSchedule.maximumActiveRefreshInterval
            : delays[min(index, delays.count - 1)]
        scheduleRenewal(at: scheduler.now.addingTimeInterval(max(refreshSchedule.minimumRenewalDelay, delay)),
                        retryIndex: min(index + 1, delays.count), generation: generation)
    }

    private func scheduleRenewal(at date: Date, retryIndex: Int, generation: Int) {
        leaseRenewalTask?.cancel()
        nextLeaseRenewal = (date, retryIndex)
        leaseRenewalTask = scheduler.schedule(.at(date)) { [weak self] in
            guard let self, !self.isStopped, self.leaseGeneration == generation,
                  self.nextLeaseRenewal?.date == date else { return }
            if self.scheduler.now < date {
                self.scheduleRenewal(at: date, retryIndex: retryIndex, generation: generation)
            } else {
                self.reconcileLease()
            }
        }
    }

    /// Wake and app activation may precede delivery of an overdue wall-clock timer.
    /// Consume the deadline before joining a refresh, so repeated signals share one request.
    func reconcileLease() {
        precondition(Thread.isMainThread)
        guard !isStopped else { return }
        if retryKeychainAfterUnlock {
            if bindingSecret == nil { loadCredentials() }
            if bindingSecret != nil { start() }
            if isConfigured { onMonthlyOffersChanged?() }
        }
        let generation = leaseGeneration
        guard let renewal = nextLeaseRenewal, renewal.date <= scheduler.now else { return }
        nextLeaseRenewal = nil
        leaseRenewalTask?.cancel()
        leaseRenewalTask = nil
        refresh { [weak self] success in
            guard let self, !self.isStopped, self.leaseGeneration == generation, !success else { return }
            self.scheduleLeaseRenewalRetry(index: renewal.retryIndex, generation: generation)
        }
    }

    private func stopPurchasePollingAfterGrant() {
        if purchaseTargetGranted { cancelPurchasePolling() }
    }

    private func setCharacterPacks(_ packs: Set<CharacterPack>) {
        guard ownedCharacterPacks != packs else { return }
        ownedCharacterPacks = packs
        onCharacterPacksChanged?()
    }

    private func cancelLeaseTasks() {
        nextLeaseRenewal = nil
        leaseRenewalTask?.cancel()
        leaseRenewalTask = nil
    }

    private func setAccess(_ granted: Bool) {
        guard hasPremiumAccess != granted else { return }
        hasPremiumAccess = granted
        onAccessChanged?(granted)
    }

    private func setPurchasePolling(_ polling: Bool) {
        guard isPurchasePolling != polling else { return }
        isPurchasePolling = polling
        onPurchasePollingChanged?(polling)
    }

    private func finishRefresh(success: Bool) {
        let completions = refreshCompletions
        refreshCompletions.removeAll()
        completions.forEach { $0(success) }
    }

    /// A restore rebind changes the authoritative credential mapping. Never join an entitlement
    /// request that started before the restore acknowledgement because its signed-free response
    /// may be a valid snapshot of the old mapping.
    private func forceRefreshAfterRestore(completion: @escaping (Bool) -> Void) {
        precondition(Thread.isMainThread)
        refreshGeneration += 1
        refreshTask?.cancel()
        refreshTask = nil
        finishRefresh(success: false)
        refresh(completion: completion)
    }

    private static func loadOrCreateBindingCredentials(
        store: BillingSecureStore
    ) throws -> BillingBindingCredentials? {
        let installation = try store.data(for: installationAccount)
        let binding = try store.data(for: bindingSecretAccount)
        if let data = installation {
            guard let string = String(data: data, encoding: .utf8),
                  isValidUUIDv4(string), let uuid = UUID(uuidString: string),
                  let secret = try loadOrCreateBindingSecretForExistingInstallation(binding, store: store)
            else { return nil }
            return BillingBindingCredentials(
                installationID: uuid.uuidString.lowercased(),
                bindingSecret: secret
            )
        }

        // If only the old secret survived, reusing it with a new install ID would make restore send
        // oldHash == newHash. Rotate and persist the new secret first; an installation write failure
        // then remains fail-closed on this and subsequent launches instead of committing that pair.
        guard let secret = generateBindingSecret(),
              store.set(Data(secret.utf8), for: bindingSecretAccount) else {
            billingLog.error("Could not persist the rotated billing binding credential in Keychain")
            return nil
        }
        let installationID = UUID().uuidString.lowercased()
        guard store.set(Data(installationID.utf8), for: installationAccount) else {
            billingLog.error("Could not persist the billing installation identifier in Keychain")
            return nil
        }
        return BillingBindingCredentials(installationID: installationID, bindingSecret: secret)
    }

    private static func loadOrCreateBindingSecretForExistingInstallation(
        _ existing: Data?,
        store: BillingSecureStore
    ) throws -> String? {
        if let data = existing {
            guard let string = String(data: data, encoding: .utf8), isValidBindingSecret(string) else { return nil }
            // Repair credentials copied by an unreleased subscription-to-v2 migration. A normal
            // v2 credential differs from the retained legacy portal secret and remains stable.
            if let legacyData = try store.data(for: legacyPortalSecretAccount),
               let legacy = String(data: legacyData, encoding: .utf8),
               isValidBindingSecret(legacy),
               legacy == string {
                guard let rotated = generateBindingSecret(),
                      store.set(Data(rotated.utf8), for: bindingSecretAccount) else {
                    billingLog.error("Could not rotate the legacy billing binding credential")
                    return nil
                }
                return rotated
            }
            return string
        }

        // A subscription-era portal credential is not a v2 recovery credential. Always generate
        // a fresh binding secret and leave the legacy Keychain item untouched for compatibility.
        guard let created = generateBindingSecret(),
              store.set(Data(created.utf8), for: bindingSecretAccount) else {
            billingLog.error("Could not persist the billing binding credential in Keychain")
            return nil
        }
        return created
    }

    private static func generateBindingSecret() -> String? {
        var bytes = [UInt8](repeating: 0, count: 32)
        let randomStatus = bytes.withUnsafeMutableBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, buffer.count, baseAddress)
        }
        guard randomStatus == errSecSuccess else {
            billingLog.error("Could not generate the billing binding credential")
            return nil
        }
        let created = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return isValidBindingSecret(created) ? created : nil
    }

    private func persistedRestoreRequestID(for sourceSecret: String) -> String? {
        guard let bindingSecret else { return nil }
        let sourceHash = Self.sha256Hex(Data(sourceSecret.utf8))
        let targetHash = Self.sha256Hex(Data(bindingSecret.utf8))
        let previous: Data?
        do { previous = try secureStore.data(for: Self.restoreAttemptAccount) }
        catch { return nil }
        if let data = previous,
           let attempt = try? JSONDecoder().decode(PersistedRestoreAttempt.self, from: data),
           attempt.sourceSecretHash == sourceHash,
           attempt.targetInstallationID == installationID,
           attempt.targetCredentialHash == targetHash,
           Self.isValidUUIDv4(attempt.requestID) {
            return attempt.requestID.lowercased()
        }

        let requestID = UUID().uuidString.lowercased()
        let attempt = PersistedRestoreAttempt(
            sourceSecretHash: sourceHash,
            targetInstallationID: installationID,
            targetCredentialHash: targetHash,
            requestID: requestID
        )
        guard let data = try? JSONEncoder().encode(attempt),
              secureStore.set(data, for: Self.restoreAttemptAccount) else {
            billingLog.error("Could not persist the idempotent purchase restore request")
            return nil
        }
        return requestID
    }

    private func retireCompletedRestoreAttempt() {
        guard !secureStore.remove(account: Self.restoreAttemptAccount) else { return }
        // The signed active lease remains authoritative, so cleanup failure cannot revoke access.
        // Rotate the persisted request ID as a fallback: if the same source and target participate
        // in a later transfer cycle, the already-applied idempotency key is never reused.
        billingLog.error("Could not remove the completed purchase restore request")
        guard let data = try? secureStore.data(for: Self.restoreAttemptAccount),
              let attempt = try? JSONDecoder().decode(PersistedRestoreAttempt.self, from: data) else {
            return
        }
        let replacement = PersistedRestoreAttempt(
            sourceSecretHash: attempt.sourceSecretHash,
            targetInstallationID: attempt.targetInstallationID,
            targetCredentialHash: attempt.targetCredentialHash,
            requestID: UUID().uuidString.lowercased()
        )
        guard let replacementData = try? JSONEncoder().encode(replacement),
              secureStore.set(replacementData, for: Self.restoreAttemptAccount) else {
            billingLog.error("Could not rotate the completed purchase restore request")
            return
        }
    }

    private static func bindingSecret(fromRecoveryCode value: String) -> String? {
        let prefix = "DOUT1."
        guard value.hasPrefix(prefix) else { return nil }
        let secret = String(value.dropFirst(prefix.count))
        return isValidBindingSecret(secret) ? secret : nil
    }

    private static func isValidBindingSecret(_ value: String) -> Bool {
        value.count == 43 && value.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")
        }
    }

    private static func isValidUUIDv4(_ value: String) -> Bool {
        guard value.count == 36,
              UUID(uuidString: value) != nil else { return false }
        let characters = Array(value.lowercased())
        return characters[14] == "4" && "89ab".contains(characters[19])
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func payloadDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: value) { return date }
            let standard = ISO8601DateFormatter()
            guard let date = standard.date(from: value) else {
                throw DecodingError.dataCorruptedError(
                    in: try decoder.singleValueContainer(),
                    debugDescription: "Invalid RFC 3339 date"
                )
            }
            return date
        }
        return decoder
    }
}
