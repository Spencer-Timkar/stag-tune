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
    case ineligible, checking, available, claiming, claimed(Accessory), unavailable

    public var choice: Accessory? {
        if case .claimed(let item) = self { return item }
        return nil
    }

    public var permitsPayment: Bool { self == .ineligible || choice != nil }

    public func confirming(_ winner: Accessory) -> Self {
        choice == nil ? .claimed(winner) : self
    }
}

public struct CosmeticOwnership: Equatable, Sendable {
    public static let proProductID = "stagpro"
    public static let productIDs = Set(Beetle.allCases.compactMap(\.productID) + Accessory.allCases.map(\.productID) + [proProductID])
    private let purchases: Set<String>
    private let gift: Accessory?
    public let hasDirectPro: Bool
    public let isPro: Bool

    public init(verifiedIDs: Set<String>, claimed: Accessory?) {
        purchases = verifiedIDs.intersection(Self.productIDs)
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

    public func effective(beetle: Beetle, accessory: Accessory?) -> (Beetle, Accessory?) {
        (owns(beetle) ? beetle : .classic, accessory.flatMap { owns($0) ? $0 : nil })
    }
}
