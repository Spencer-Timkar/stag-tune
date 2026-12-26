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

public enum GiftState: Equatable, Sendable {
    case ineligible, checking, available, claiming, claimed(Accessory), unavailable, signedOut

    public var choice: Accessory? {
        if case .claimed(let item) = self { return item }
        return nil
    }

    public var permitsPayment: Bool { self == .ineligible || choice != nil }

    public func confirming(_ winner: Accessory) -> Self {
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
    public static let proProductID = "stagpro"
    public static let productIDs = Set(Beetle.allCases.compactMap(\.productID) + Accessory.allCases.map(\.productID) + [proProductID])
    private let purchases: Set<String>
    private let revoked: Set<String>
    private let gift: Accessory?
    public let hasDirectPro: Bool
    public let isPro: Bool

    /// `verifiedIDs` are purchases verified now, or verified before and not known to be lost.
    /// `revokedIDs` are purchases the App Store confirmed are gone.
    public init(verifiedIDs: Set<String>, claimed: Accessory?, revokedIDs: Set<String> = []) {
        purchases = verifiedIDs.intersection(Self.productIDs)
        revoked = revokedIDs.subtracting(purchases)
        hasDirectPro = purchases.contains(Self.proProductID)
        isPro = !purchases.isEmpty
        gift = hasDirectPro ? claimed : nil
    }

    public func owns(_ beetle: Beetle) -> Bool {
        beetle.productID.map(purchases.contains) ?? true
    }

    public func owns(_ accessory: Accessory) -> Bool {
        gift == accessory || purchases.contains(accessory.productID)
    }

    /// What to draw: equipped items that are owned, otherwise the last verified look
    /// until its loss is confirmed. This only affects drawing and never grants an item.
    public func shown(
        beetle: Beetle, accessory: Accessory?,
        last: (beetle: Beetle, accessory: Accessory?), gift: GiftState
    ) -> (Beetle, Accessory?) {
        let shownBeetle = owns(beetle) ? beetle : isLost(last.beetle) ? .classic : last.beetle
        guard let accessory else { return (shownBeetle, nil) }
        if owns(accessory) { return (shownBeetle, accessory) }
        return (shownBeetle, last.accessory.flatMap { isLost($0, gift: gift) ? nil : $0 })
    }

    private func isLost(_ beetle: Beetle) -> Bool {
        beetle.productID.map(revoked.contains) ?? false
    }

    private func isLost(_ accessory: Accessory, gift: GiftState) -> Bool {
        if owns(accessory) { return false }
        // An owned hat can't be claimed, so a refunded one was never the included hat.
        if revoked.contains(accessory.productID) { return true }
        guard hasDirectPro else { return revoked.contains(Self.proProductID) }
        switch gift {
        case .available, .claimed, .signedOut: return true
        case .ineligible, .checking, .claiming, .unavailable: return false
        }
    }
}
