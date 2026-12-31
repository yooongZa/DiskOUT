//
//  PremiumAccessPolicy.swift
//  DiskOUT
//
//  서명 검증을 마치고 decode 된 Paddle one-time entitlement lease 의 접근 허용 정책.
//

import Foundation

enum CharacterPack: String, CaseIterable, Codable {
    case baseMotion = "base_motion_v1" // Retired from sale; kept for signed receipts and restore compatibility.
    case halloween = "halloween_v1"
    case christmas = "christmas_2026_v1"
    case newYear2027 = "newyear_2027"
    case valentine2027 = "valentine_2027"
    case easter2027 = "easter_2027"
    case cherry2027 = "cherry_2027"
    case carnival2027 = "carnival_2027"
    case wedding2027 = "wedding_2027"
    case beach2027 = "beach_2027"
    case summer2027 = "summer_2027"
    case harvest2027 = "harvest_2027"
    case halloween2027 = "halloween_2027"
    case autumn2027 = "autumn_2027"
    case christmas2027 = "christmas_2027"

    static let schema4: [CharacterPack] = [.baseMotion, .halloween, .christmas]
    static let monthly2027: [CharacterPack] = [
        .newYear2027, .valentine2027, .easter2027, .cherry2027, .carnival2027, .wedding2027,
        .beach2027, .summer2027, .harvest2027, .halloween2027, .autumn2027, .christmas2027,
    ]
    private static let windows = Dictionary(uniqueKeysWithValues: monthly2027.enumerated().map {
        ($0.element, CharacterSaleWindow(year: 2027, month: $0.offset + 1))
    })
    var saleWindow: CharacterSaleWindow? { Self.windows[self] }

    var priceUSD: String { self == .baseMotion ? "1.90" : "3.90" }
    var title: String {
        switch self {
        case .baseMotion: return String(localized: "Basic Character Premium Motion Pack")
        case .halloween: return String(localized: "2026 Halloween")
        case .christmas: return String(localized: "2026 Christmas")
        case .newYear2027: return String(localized: "2027 Happy newyear Character Package")
        case .valentine2027: return String(localized: "Love & Chocolate")
        case .easter2027: return String(localized: "Easter Egg Hunt")
        case .cherry2027: return String(localized: "Cherry Blossom")
        case .carnival2027: return String(localized: "Wonder Carnival")
        case .wedding2027: return String(localized: "June Bride")
        case .beach2027: return String(localized: "Beach Party")
        case .summer2027: return String(localized: "Summer Nights")
        case .harvest2027: return String(localized: "Harvest Moon")
        case .halloween2027: return String(localized: "Spooky Night")
        case .autumn2027: return String(localized: "Autumn Feast")
        case .christmas2027: return String(localized: "Christmas Magic")
        }
    }
}

/// Dates are absolute instants. Only the displayed labels use the Mac's local time zone.
struct CharacterSaleWindow {
    enum Phase { case upcoming, trial, onSale, ended }
    let trialStart: Date
    let saleStart: Date
    let saleEnd: Date

    init(year: Int, month: Int) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 9 * 3600)!
        let start = calendar.date(from: DateComponents(year: year, month: month, day: 1))!
        trialStart = calendar.date(byAdding: .day, value: -7, to: start)!
        saleStart = start
        saleEnd = calendar.date(byAdding: .month, value: 1, to: start)!
    }

    func phase(at now: Date) -> Phase {
        if now < trialStart { return .upcoming }
        if now < saleStart { return .trial }
        if now < saleEnd { return .onSale }
        return .ended
    }

    static func nextBoundary(after now: Date, packs: Set<CharacterPack>) -> Date? {
        packs.compactMap(\.saleWindow).flatMap { [$0.trialStart, $0.saleStart, $0.saleEnd] }
            .filter { $0 > now }.min()
    }
}

/// Only a previously accepted Keychain record can outlive its delivery window.
/// A network response must still be fresh, even when the same pack is already owned.
enum BillingProofSource {
    case network, keychain

    func acceptsWindow(issuedAt: Date, expiresAt: Date, now: Date, active: Bool) -> Bool {
        let duration = expiresAt.timeIntervalSince(issuedAt)
        let maximum = active ? PremiumAccessPolicy.maximumPositiveLeaseDuration
                             : PremiumAccessPolicy.maximumDeniedLeaseDuration
        return issuedAt.timeIntervalSince(now) <= PremiumAccessPolicy.maximumFutureIssuedAtSkew &&
            duration > 0 && duration <= maximum && (self == .keychain || now < expiresAt)
    }
}

struct CharacterEntitlementPayload: Codable, Equatable {
    struct Entry: Codable, Equatable {
        let id: String
        let status: PremiumEntitlementStatus
    }
    let schemaVersion: Int
    let installID: String
    let revision: Int64
    let issuedAt: Date
    let expiresAt: Date
    let entitlements: [Entry]
    // A signed release list controls checkout only. Access always comes from entitlements.
    var monthlySaleIDs: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version", installID = "install_id"
        case issuedAt = "issued_at", expiresAt = "expires_at"
        case revision, entitlements
        case monthlySaleIDs = "monthly_sale_ids"
    }

    var activePacks: Set<CharacterPack> {
        Set(entitlements.filter { $0.status == .active }.compactMap { CharacterPack(rawValue: $0.id) })
    }

    func accepts(installID: String, now: Date, previous: CharacterEntitlementPayload? = nil,
                 source: BillingProofSource = .network) -> Bool {
        let ids = entitlements.map(\.id)
        let products: [CharacterPack]
        switch schemaVersion {
        case 3: products = [.baseMotion, .halloween]
        case 4: products = CharacterPack.schema4
        case 5:
            products = CharacterPack.schema4 + CharacterPack.monthly2027
            guard let monthlySaleIDs, Set(monthlySaleIDs).count == monthlySaleIDs.count,
                  Set(monthlySaleIDs).isSubset(of: CharacterPack.monthly2027.map(\.rawValue)) else { return false }
        default: return false
        }
        guard schemaVersion == 5 || monthlySaleIDs == nil else { return false }
        let expected = Set(products.map(\.rawValue))
        guard self.installID == installID, revision >= 0,
              ids.count == expected.count, Set(ids) == expected,
              source.acceptsWindow(issuedAt: issuedAt, expiresAt: expiresAt, now: now,
                                   active: !activePacks.isEmpty) else { return false }
        if let previous, previous.installID == installID {
            guard schemaVersion >= previous.schemaVersion, revision >= previous.revision, issuedAt >= previous.issuedAt else { return false }
        }
        return true
    }
}

enum PremiumEntitlementStatus: Equatable, Codable {
    case active
    case free
    case refunded
    case chargeback
    case suspended
    case revoked
    case unknown(String)

    private var wireValue: String {
        switch self {
        case .active: return "active"
        case .free: return "free"
        case .refunded: return "refunded"
        case .chargeback: return "chargeback"
        case .suspended: return "suspended"
        case .revoked: return "revoked"
        case .unknown(let value): return value
        }
    }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        switch value {
        case "active": self = .active
        case "free": self = .free
        case "refunded": self = .refunded
        case "chargeback": self = .chargeback
        case "suspended": self = .suspended
        case "revoked": self = .revoked
        default: self = .unknown(value)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wireValue)
    }
}

struct PremiumAccessPayload: Equatable, Codable {
    let schemaVersion: Int
    let installID: String
    let status: PremiumEntitlementStatus
    let priceID: String
    let entitlement: String
    let issuedAt: Date
    let expiresAt: Date

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case installID = "install_id"
        case status
        case priceID = "price_id"
        case entitlement
        case issuedAt = "issued_at"
        case expiresAt = "expires_at"
    }
}

enum PremiumAccessPolicy {
    static let supportedSchemaVersion = 2
    static let perpetualEntitlement = "perpetual"
    static let maximumFutureIssuedAtSkew: TimeInterval = 5 * 60
    static let maximumPositiveLeaseDuration: TimeInterval = 30 * 24 * 60 * 60
    static let maximumDeniedLeaseDuration: TimeInterval = 15 * 60

    /// Validate the original signed terms even when reloading a perpetual purchase.
    static func acceptsLease(
        payload: PremiumAccessPayload,
        expectedInstallID: String,
        expectedPriceID: String,
        now: Date = Date(),
        source: BillingProofSource = .network
    ) -> Bool {
        return payload.schemaVersion == supportedSchemaVersion &&
            payload.installID == expectedInstallID &&
            payload.priceID == expectedPriceID &&
            payload.entitlement == perpetualEntitlement &&
            source.acceptsWindow(issuedAt: payload.issuedAt, expiresAt: payload.expiresAt,
                                 now: now, active: payload.status == .active)
    }

    static func grantsPremium(
        payload: PremiumAccessPayload,
        expectedInstallID: String,
        expectedPriceID: String,
        now: Date = Date()
    ) -> Bool {
        guard acceptsLease(
            payload: payload,
            expectedInstallID: expectedInstallID,
            expectedPriceID: expectedPriceID,
            now: now
        ) else {
            return false
        }

        switch payload.status {
        case .active:
            return true
        case .free, .refunded, .chargeback, .suspended, .revoked, .unknown:
            return false
        }
    }
}
