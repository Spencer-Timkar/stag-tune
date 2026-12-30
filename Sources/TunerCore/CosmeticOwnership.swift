import Foundation

public enum Beetle: String, CaseIterable, Sendable {
    case classic, jade, ember, glacier

    public var productID: String? { self == .classic ? nil : "beetle.\(rawValue)" }
}

/// Where an accessory is worn. The Collection shows one category per slot,
/// so a new kind of cosmetic only needs a case here and its accessories.
public enum CosmeticSlot: String, CaseIterable, Sendable {
    case hat
}

public enum Accessory: String, CaseIterable, Sendable {
    case topHat, cowboy, beanie

    public var productID: String { "accessory.\(rawValue)" }

    public var slot: CosmeticSlot {
        switch self {
        case .topHat, .cowboy, .beanie: .hat
        }
    }
}

/// The one beetle included with Stag Pro when it was bought on its own.
public enum GiftState: Equatable, Sendable {
    case ineligible, checking, available, claiming, claimed(Beetle), unavailable, signedOut

    public var choice: Beetle? {
        if case .claimed(let item) = self { return item }
        return nil
    }

    /// Whether a beetle may be sold. Hats are never included, so they are always for sale.
    public var permitsBeetlePayment: Bool { self == .ineligible || choice != nil }

    public func confirming(_ winner: Beetle) -> Self {
        choice == nil ? .claimed(winner) : self
    }
}

/// Every purchase the App Store has reported, including refunded ones. An item refunded
/// and bought again has two purchases, so refunds are judged per purchase, not per product.
public struct PurchaseHistory: Sendable {
    private var seen: [String: Set<UInt64>] = [:]
    private var refunded: [String: Set<UInt64>] = [:]

    public init() {}

    public mutating func record(_ productID: String, originalID: UInt64, refunded isRefunded: Bool) {
        seen[productID, default: []].insert(originalID)
        if isRefunded { refunded[productID, default: []].insert(originalID) }
    }

    /// True only when no purchase of the product remains, including the one last verified here.
    public func confirmsLoss(of productID: String, lastVerified: UInt64?) -> Bool {
        guard let refunds = refunded[productID], seen[productID] == refunds else { return false }
        return lastVerified.map(refunds.contains) ?? true
    }
}

public struct CosmeticOwnership: Equatable, Sendable {
    /// Stag Pro on its own, sold until version 1.1. Still honoured for everyone who bought it.
    public static let proProductID = "stagpro"
    public static let forSaleIDs = Set(Beetle.allCases.compactMap(\.productID) + Accessory.allCases.map(\.productID))
    public static let productIDs = forSaleIDs.union([proProductID])
    private let purchases: Set<String>
    private let revoked: Set<String>
    private let gift: Beetle?
    public let hasDirectPro: Bool
    /// Stag Pro's tuning controls: unlocked by any beetle, any two hats, or an earlier Stag Pro purchase.
    public let isPro: Bool

    /// `verifiedIDs` are purchases verified now, or verified before and not known to be lost.
    /// `revokedIDs` are purchases the App Store confirmed are gone.
    public init(verifiedIDs: Set<String>, claimed: Beetle?, revokedIDs: Set<String> = []) {
        purchases = verifiedIDs.intersection(Self.productIDs)
        revoked = revokedIDs.subtracting(purchases)
        hasDirectPro = purchases.contains(Self.proProductID)
        isPro = Self.grantsPro(purchases)
        gift = hasDirectPro ? claimed : nil
    }

    private static func grantsPro(_ purchases: Set<String>) -> Bool {
        purchases.contains(proProductID)
            || Beetle.allCases.contains { $0.productID.map(purchases.contains) ?? false }
            || Accessory.allCases.filter { purchases.contains($0.productID) }.count >= 2
    }

    /// Whether buying this product would be what unlocks Stag Pro.
    public func unlocksPro(buying productID: String) -> Bool {
        !isPro && Self.grantsPro(purchases.union([productID]))
    }

    public func owns(_ beetle: Beetle) -> Bool {
        guard let id = beetle.productID else { return true }
        return gift == beetle || purchases.contains(id)
    }

    public func owns(_ accessory: Accessory) -> Bool {
        purchases.contains(accessory.productID)
    }

    /// What to draw: equipped items that are owned. While iCloud can't yet say which beetle
    /// came with Stag Pro, the last beetle shown stays. This never grants an item.
    public func shown(
        beetle: Beetle, accessory: Accessory?, lastBeetle: Beetle, gift: GiftState
    ) -> (Beetle, Accessory?) {
        let hat = accessory.flatMap { owns($0) ? $0 : nil }
        if owns(beetle) { return (beetle, hat) }
        return (mayBeIncluded(lastBeetle, gift: gift) ? lastBeetle : .classic, hat)
    }

    private func mayBeIncluded(_ beetle: Beetle, gift: GiftState) -> Bool {
        // An owned beetle can't be claimed, so a refunded one was never the included beetle.
        guard hasDirectPro, let id = beetle.productID, !revoked.contains(id) else { return false }
        switch gift {
        case .checking, .claiming, .unavailable: return true
        case .ineligible, .available, .claimed, .signedOut: return false
        }
    }
}
